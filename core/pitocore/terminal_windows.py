"""ConPTY sessions owned by the core."""
import asyncio
import codecs
import ctypes as ct
import os
import shutil
import subprocess
import sys
import time
from contextlib import asynccontextmanager, suppress
from ctypes import wintypes as wt
from pathlib import Path
from threading import Lock, Thread

from .errors import ApiError, bad, missing
from .files import disk_context, disk_work
from .terminal import Terminal, name_value, window_size

MAX_SESSIONS = 16
MAX_BYTES = 2 * 1024 * 1024
MAX_LINES = 5000
FRAME = 32768
# The launcher cannot create a child until the core has assigned it to the job.
LAUNCHER = (
    'import ctypes, subprocess, sys; console = ctypes.windll.kernel32; '
    'ready = input() == "go" and console.SetConsoleCP(65001) and console.SetConsoleOutputCP(65001); '
    'sys.exit(subprocess.call(sys.argv[1:]) if ready else 1)'
)


def shells():
    system = Path(os.environ.get('SystemRoot', r'C:\Windows')) / 'System32'
    powershell = shutil.which('pwsh.exe')
    if not powershell and (program_files := os.environ.get('ProgramW6432') or os.environ.get('ProgramFiles')):
        installed = Path(program_files) / 'PowerShell/7/pwsh.exe'
        if installed.is_file():
            powershell = str(installed)
    powershell = powershell or str(system / 'WindowsPowerShell/v1.0/powershell.exe')
    return {'powershell': (powershell, '-NoLogo'), 'cmd': (str(system / 'cmd.exe'), '/d')}


def unsupported(*args, **kwargs):
    raise ApiError(409, 'unsupported', 'Windows terminals have one window and one pane')


def new_job(pid, alive):
    from .files import KERNEL, close_handle, windows_function

    def bind(name, result, *args):
        return windows_function(KERNEL, name, result, *args)

    class BasicLimits(ct.Structure):
        _fields_ = [('process_time', ct.c_int64), ('job_time', ct.c_int64), ('flags', wt.DWORD),
                    ('minimum', ct.c_size_t), ('maximum', ct.c_size_t), ('active', wt.DWORD),
                    ('affinity', ct.c_size_t), ('priority', wt.DWORD), ('scheduling', wt.DWORD)]

    class ExtendedLimits(ct.Structure):
        _fields_ = [('basic', BasicLimits), ('io', ct.c_uint64 * 6), ('memory', ct.c_size_t * 4)]

    create = bind('CreateJobObjectW', wt.HANDLE, wt.LPVOID, wt.LPCWSTR)
    configure = bind('SetInformationJobObject', wt.BOOL, wt.HANDLE, ct.c_int, wt.LPVOID, wt.DWORD)
    open_process = bind('OpenProcess', wt.HANDLE, wt.DWORD, wt.BOOL, wt.DWORD)
    assign = bind('AssignProcessToJobObject', wt.BOOL, wt.HANDLE, wt.HANDLE)
    job = create(None, None)
    if not job:
        raise ct.WinError(ct.get_last_error())
    try:
        limits = ExtendedLimits()
        limits.basic.flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, no breakaway.
        if not configure(job, 9, ct.byref(limits), ct.sizeof(limits)):
            raise ct.WinError(ct.get_last_error())
        if not pid or not alive():
            raise OSError('The Windows terminal launcher exited')
        process = open_process(0x101, False, pid)  # PROCESS_SET_QUOTA | PROCESS_TERMINATE
        if not process:
            raise ct.WinError(ct.get_last_error())
        try:
            if not alive():
                raise OSError('The Windows terminal launcher exited')
            if not assign(job, process):
                raise ct.WinError(ct.get_last_error())
        finally:
            close_handle(process)
        return job
    except BaseException:
        close_handle(job)
        raise


class Scrollback:
    def __init__(self):
        self.data = bytearray()
        self.start = 0
        self.lines = 0

    def append(self, data):
        self.data.extend(data)
        self.lines += data.count(b'\n')
        excess = max(0, len(self.data) - MAX_BYTES)
        self.lines -= self.data.count(b'\n', 0, excess)
        while self.lines > MAX_LINES or self.lines == MAX_LINES and not self.data.endswith(b'\n'):
            excess = self.data.index(b'\n', excess) + 1
            self.lines -= 1
        while excess < len(self.data) and self.data[excess] & 0xC0 == 0x80:
            excess += 1
        del self.data[:excess]
        self.start += excess


class Session:
    def __init__(self, identifier, name, shell, cwd, loop):
        from winpty import Backend, PTY, WinptyError

        self.id, self.name = identifier, name
        self.created = self.activity = int(time.time())
        self.loop, self.lock = loop, Lock()
        self.buffer, self.changed = Scrollback(), asyncio.Event()
        self.notified = self.ended = False
        self.attachment = None
        self.input_lock = asyncio.Lock()
        self.pty_error = WinptyError
        try:
            self.pty = PTY(80, 24, backend=Backend.ConPTY)
        except WinptyError:
            raise OSError('Could not create ConPTY') from None
        args = ['-I', '-X', 'utf8', '-c', LAUNCHER, *shell]
        python = Path(sys._base_executable)
        if python.name.lower() == 'pythonw.exe':
            python = python.with_name('python.exe')
        self.job = None
        self.reader = None
        try:
            if not self.pty.spawn(str(python), cwd=str(cwd), cmdline=' ' + subprocess.list2cmdline(args)):
                raise OSError('ConPTY could not start')
            self.job = new_job(self.pty.pid, self.pty.isalive)
            self.pty.write('go\r')
            self.reader = Thread(target=self._drain, daemon=True, name='pitocore-conpty')
            self.reader.start()
        except BaseException as error:
            self.close_job()
            with suppress(OSError, RuntimeError, WinptyError):
                self.pty.cancel_io()
            if isinstance(error, WinptyError):
                raise OSError('Could not start ConPTY') from None
            raise

    def _signal(self):
        if not self.notified and not self.loop.is_closed():
            self.notified = True
            self.loop.call_soon_threadsafe(self.changed.set)

    def _drain(self):
        try:
            while True:
                output = self.pty.read(blocking=True)
                if output:
                    with self.lock:
                        self.buffer.append(output.encode('utf-8', errors='replace'))
                        self.activity = int(time.time())
                        if self.attachment is not None:
                            self._signal()
                if self.pty.iseof() or not output and not self.pty.isalive():
                    break
        except (OSError, RuntimeError, EOFError, self.pty_error):
            pass
        finally:
            self.close_job()
            with self.lock:
                self.ended = True
                self._signal()

    def close_job(self):
        with self.lock:
            job, self.job = self.job, None
        if job:
            self._terminate_job(job)

    @staticmethod
    def _terminate_job(job):
        from .files import KERNEL, close_handle, windows_function

        class Accounting(ct.Structure):
            _fields_ = [('time', ct.c_int64 * 4), ('faults', wt.DWORD), ('total', wt.DWORD),
                        ('active', wt.DWORD), ('terminated', wt.DWORD)]

        terminate = windows_function(KERNEL, 'TerminateJobObject', wt.BOOL, wt.HANDLE, wt.UINT)
        query = windows_function(KERNEL, 'QueryInformationJobObject', wt.BOOL, wt.HANDLE, ct.c_int,
                                 wt.LPVOID, wt.DWORD, wt.LPVOID)
        accounting = Accounting()
        try:
            if terminate(job, 1):
                end = time.monotonic() + 3
                while (query(job, 1, ct.byref(accounting), ct.sizeof(accounting), None)
                       and accounting.active and time.monotonic() < end):
                    time.sleep(0.01)
        finally:
            close_handle(job)

    def stop(self):
        self.close_job()
        if self.pty is not None:
            with suppress(OSError, RuntimeError, self.pty_error):
                self.pty.cancel_io()
        if self.reader:
            self.reader.join(3)
        if not self.reader or not self.reader.is_alive():
            self.pty = None

    def row(self):
        return {'id': self.id, 'name': self.name, 'created': self.created, 'activity': self.activity,
                'attached': int(self.attachment is not None), 'windows': 1, 'attention': None}


class Attachment:
    def __init__(self, session):
        self.session = session
        self.offset = session.buffer.start
        self.decoder = codecs.getincrementaldecoder('utf-8')(errors='replace')
        self.replaced = asyncio.Event()

    async def read(self):
        session = self.session
        while True:
            with session.lock:
                buffer = session.buffer
                if self.replaced.is_set():
                    return b''
                offset = max(self.offset - buffer.start, 0)
                if offset < len(buffer.data):
                    data = bytes(buffer.data[offset:offset + FRAME])
                    self.offset = buffer.start + offset + len(data)
                    return data
                if session.ended:
                    return b''
                session.changed.clear()
                session.notified = False
            await session.changed.wait()

    async def write(self, data):
        text = self.decoder.decode(data)
        if text:
            async with self.session.input_lock:
                if not self.replaced.is_set() and not self.session.ended:
                    await disk_work(self.session.pty.write, text)

    async def resize(self, cols, rows):
        async with self.session.input_lock:
            if not self.replaced.is_set() and not self.session.ended:
                await disk_work(self.session.pty.set_size, cols, rows)


class TerminalWindows:
    def __init__(self, files):
        self.files = files
        self.active = {}
        self.remotes = {}
        self.serial = 0
        self.managing = asyncio.Lock()

    async def sessions(self):
        self.active = {key: value for key, value in self.active.items() if not value.ended}
        return [session.row() for session in reversed(self.active.values())]

    def _get(self, key):
        session = self.active.get(key)
        if session is None or session.ended:
            raise missing('This session does not exist any more')
        return session

    async def check(self, key):
        return self._get(key).id

    async def create(self, name, folder, shell=None, *, remote=None):
        name_value(name)
        command = shell if remote else shells().get(shell or 'powershell')
        if command is None:
            raise bad('Choose PowerShell or Command Prompt')
        async with self.managing:
            rows = await self.sessions()
            if any(row['name'] == name for row in rows):
                raise ApiError(409, 'exists', 'A session with this name already exists')
            if len(rows) >= MAX_SESSIONS:
                raise ApiError(409, 'terminal_limit', 'At most 16 Windows terminal sessions may run')
            self.serial += 1
            key = f'${self.serial}'
            loop = asyncio.get_running_loop()
            async with disk_context(self.files._pinned(folder, False, folder=True)) as (cwd, _):
                task = asyncio.create_task(asyncio.to_thread(Session, key, name, command, cwd, loop))
                try:
                    session = await asyncio.shield(task)
                except asyncio.CancelledError:
                    result, = await asyncio.gather(task, return_exceptions=True)
                    if isinstance(result, Session):
                        await asyncio.to_thread(result.stop)
                    raise
                except (ImportError, OSError, RuntimeError, ValueError):
                    raise ApiError(503, 'unavailable', 'Could not start a Windows terminal and its process job') from None
            self.active[key] = session
            if remote:
                self.remotes[remote] = session
            return session.row()

    async def remote_screen(self, marker, stop=False):
        async with self.managing:
            session = self.remotes.get(marker)
            if session is None:
                return None, ''
            with session.lock:
                screen = bytes(session.buffer.data[-32768:]).decode('utf-8', errors='replace')
            if stop or session.ended:
                if not session.ended:
                    await disk_work(session.stop)
                self.active.pop(session.id, None)
                self.remotes.pop(marker)
                return None, screen
            return session.id, screen

    async def remote_screens(self, markers):
        results = {}
        for marker in markers:
            try:
                results[marker] = await self.remote_screen(marker)
            except (ApiError, OSError) as error:
                results[marker] = error
        return results

    @asynccontextmanager
    async def client(self, key, cols, rows):
        session = self._get(key)
        size = window_size(cols, rows)
        with session.lock:
            attachment = Attachment(session)
            if session.attachment is not None:
                session.attachment.replaced.set()
            session.attachment = attachment
        try:
            await attachment.resize(*size)
            yield attachment
        finally:
            with session.lock:
                if session.attachment is attachment:
                    session.attachment = None

    async def relay(self, attachment, ws, authorize):
        return await Terminal.relay_io(None, ws, authorize, stream=attachment)

    async def rename(self, key, name):
        name_value(name)
        async with self.managing:
            session = self._get(key)
            if any(row['name'] == name and row['id'] != key for row in await self.sessions()):
                raise ApiError(409, 'exists', 'A session with this name already exists')
            session.name = name

    async def end(self, key, confirm, audit):
        async with self.managing:
            session = self._get(key)
            async with audit('terminal.end', f'{key} {session.name}'):
                if confirm != session.name:
                    raise ApiError(409, 'confirm_name', 'Type the session name to end its running programs')
                await disk_work(session.stop)
                self.active.pop(key, None)

    async def close(self):
        async with self.managing:
            sessions = tuple(self.active.values())
            self.active.clear()
            await asyncio.gather(*(asyncio.to_thread(session.stop) for session in sessions))

    async def windows(self, *args):
        unsupported()

    new_window = change_window = panes = change_pane = scrollback = upload_pane = windows
