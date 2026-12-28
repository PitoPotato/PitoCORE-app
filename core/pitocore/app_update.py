"""Install a signed Windows app release under the app's single-instance mutex."""
import asyncio
import ctypes as ct
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
import zlib
from contextlib import ExitStack, contextmanager
from functools import cache
from pathlib import Path

from aiohttp import ClientError
from cryptography.exceptions import InvalidSignature

from . import updater, updates
from .errors import ApiError
from .files import disk_context, disk_work

EXE = 'pitocore.exe'
REQUIRED = (EXE, 'flutter_windows.dll', 'data/icudtl.dat', 'data/app.so')
STAGE = '.pitocore-update-'
PREVIOUS = '.pitocore-previous'
ARCHIVE_LIMIT = 512 * 1024 * 1024
ENTRY_LIMIT = 20_000
DOWNLOAD_SECONDS = 600
QUEUE_SECONDS = 30 * 60
FILE_NAME = re.compile(r'[ A-Za-z0-9_.+-]+')
DEVICE_NAME = re.compile(r'(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:[ .]|$)', re.I)
ROOT_FILE = re.compile(r'(?:pitocore\.exe|[A-Za-z0-9_.-]+\.dll)', re.I)
ERRORS = {
    'app_unsaved': 'The app did not close. Save your work on the PC and try again.',
    'app_download': 'The Windows app package could not be read or did not match the signed release.',
    'app_signature': 'The Windows app release signature is invalid.',
    'app_archive': 'The Windows app package is invalid.',
    'app_files': 'The Windows app files could not be safely replaced or restored.',
    'app_start': 'The updated Windows app did not start.',
    'app_busy': 'The Windows app is already being updated or its window could not be verified.',
    'interrupted': 'The Windows app update was interrupted.',
}


class AppError(Exception):
    def __init__(self, code):
        self.code = code
        super().__init__(ERRORS[code])


def entry_kind(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if getattr(info, 'st_file_attributes', 0) & 0x400 or stat.S_ISLNK(info.st_mode):
        raise AppError('app_files')
    if stat.S_ISDIR(info.st_mode):
        return 'directory'
    if stat.S_ISREG(info.st_mode):
        return 'file'
    raise AppError('app_files')


def safe_path(path, kind):
    if any(entry_kind(parent) != 'directory' for parent in reversed(path.parents)) or entry_kind(path) != kind:
        raise AppError('app_files')


def safe_tree(path, kind):
    safe_path(path, kind)
    if kind == 'directory':
        pending = [path]
        while pending:
            for child in pending.pop().iterdir():
                if entry_kind(child) == 'directory':
                    pending.append(child)


def bundle(path):
    for name in REQUIRED:
        safe_path(path / name, 'file')


def unzip(archive, target):
    try:
        with zipfile.ZipFile(archive) as source:
            entries = source.infolist()
            if len(entries) > ENTRY_LIMIT or sum(item.file_size for item in entries) > ARCHIVE_LIMIT:
                raise AppError('app_archive')
            seen, paths, total = set(), {}, 0
            for entry in entries:
                name = entry.orig_filename.replace('\\', '/')
                directory = name.endswith('/')
                parts = name.removesuffix('/').split('/')
                mode = stat.S_IFMT(entry.external_attr >> 16)
                if (any(not FILE_NAME.fullmatch(p) or p.endswith((' ', '.')) or DEVICE_NAME.match(p) for p in parts)
                        or entry.flag_bits & 1 or entry.external_attr & 0x400
                        or mode not in (0, stat.S_IFDIR if directory else stat.S_IFREG)
                        or (directory and entry.file_size)
                        or ((directory or len(parts) > 1) and parts[0].lower() != 'data')
                        or (not directory and len(parts) == 1 and not ROOT_FILE.fullmatch(name))):
                    raise AppError('app_archive')
                # Canonicalize the roots understood by the runner. Detect aliases first.
                keys = tuple(p.lower() for p in parts)
                if keys in seen:
                    raise AppError('app_archive')
                seen.add(keys)
                for i in range(1, len(parts) + 1):
                    shape = tuple(parts[:i]), i < len(parts) or directory
                    if paths.setdefault(keys[:i], shape) != shape:
                        raise AppError('app_archive')
                parts[0] = parts[0].lower()
                if len(parts) == 2 and keys[1] in ('app.so', 'icudtl.dat'):
                    parts[1] = keys[1]
                output = target.joinpath(*parts)
                if directory:
                    output.mkdir(parents=True, exist_ok=True)
                    continue
                output.parent.mkdir(parents=True, exist_ok=True)
                with source.open(entry) as data, output.open('xb') as file:
                    size = 0
                    while chunk := data.read(64 * 1024):
                        size += len(chunk)
                        total += len(chunk)
                        if size > entry.file_size or total > ARCHIVE_LIMIT:
                            raise AppError('app_archive')
                        file.write(chunk)
                    if size != entry.file_size:
                        raise AppError('app_archive')
        bundle(target)
    except (AppError, OSError, EOFError, RuntimeError, ValueError, zipfile.BadZipFile, zlib.error) as error:
        raise AppError('app_archive') from error


def copy_package(source, target, limit):
    safe_path(source, 'file')
    with source.open('rb') as data, target.open('xb') as file:
        count = 0
        while chunk := data.read(min(64 * 1024, limit - count + 1)):
            count += len(chunk)
            if count > limit:
                raise AppError('app_download')
            file.write(chunk)


class WindowsDesktop:
    def __init__(self, *, key=r'Software\Microsoft\Windows\CurrentVersion\Uninstall\PitoCORE',
                 mutex='PitoCORE', message='PitoCORE.Quit', title='PitoCORE'):
        self.key, self.mutex, self.message, self.title = key, mutex, message, title

    def registry(self, new=None):
        import winreg

        access = winreg.KEY_QUERY_VALUE | (winreg.KEY_SET_VALUE if new else 0)
        try:
            key = winreg.OpenKey(winreg.HKEY_CURRENT_USER, self.key, 0, access)
        except FileNotFoundError:
            if new is not None:
                raise AppError('app_files') from None
            return None
        with key:
            icon, icon_type = winreg.QueryValueEx(key, 'DisplayIcon')
            version, version_type = winreg.QueryValueEx(key, 'DisplayVersion')
            if icon_type != winreg.REG_SZ or version_type != winreg.REG_SZ:
                raise AppError('app_files')
            if new is not None:
                expected, replacement = new
                if Path(icon) != expected:
                    raise AppError('app_files')
                winreg.SetValueEx(key, 'DisplayVersion', 0, winreg.REG_SZ, replacement)
            return Path(icon), version

    @staticmethod
    @cache
    def native(dll, name, result, *args):
        fn = getattr(ct.WinDLL(dll, use_last_error=True), name)
        fn.argtypes, fn.restype = args, result
        return fn

    def local(self, path):
        from .files import drive_type

        return (re.fullmatch(r'[A-Za-z]:', path.drive) is not None and drive_type(path.anchor) in (2, 3)
                and self.session(os.getpid()) != 0)

    def running(self):
        from ctypes import wintypes as w
        from .files import close_handle

        open_mutex = self.native('kernel32', 'OpenMutexW', w.HANDLE, w.DWORD, w.BOOL, w.LPCWSTR)
        handle = open_mutex(0x100000, False, self.mutex)
        if handle:
            close_handle(handle)
            return True
        if ct.get_last_error() != 2:
            raise AppError('app_busy')
        return False

    @contextmanager
    def reserve(self):
        from ctypes import wintypes as w
        from .files import close_handle

        create = self.native('kernel32', 'CreateMutexW', w.HANDLE, w.LPVOID, w.BOOL, w.LPCWSTR)
        ct.set_last_error(0)
        handle = create(None, False, self.mutex)
        existed = ct.get_last_error() == 183
        if not handle:
            raise AppError('app_busy')
        try:
            if existed:
                raise AppError('app_busy')
            yield
        finally:
            close_handle(handle)

    def close_window(self, executable, before_post):
        from ctypes import wintypes as w
        from .files import close_handle

        find = self.native('user32', 'FindWindowW', w.HWND, w.LPCWSTR, w.LPCWSTR)
        window = find(None, self.title)
        if not window:
            return False
        owner = self.native('user32', 'GetWindowThreadProcessId', w.DWORD, w.HWND, ct.POINTER(w.DWORD))
        visible = self.native('user32', 'IsWindowVisible', w.BOOL, w.HWND)
        register = self.native('user32', 'RegisterWindowMessageW', w.UINT, w.LPCWSTR)
        post = self.native('user32', 'PostMessageW', w.BOOL, w.HWND, w.UINT, w.WPARAM, w.LPARAM)
        pid = w.DWORD()
        if not owner(window, ct.byref(pid)):
            return False
        handle = self.open_process(pid.value, 0x1000 | 0x100000)
        if not handle:
            return False
        posted = False
        try:
            if self.image(handle) != executable:
                raise AppError('app_busy')
            before_post(not visible(window))
            check = w.DWORD()
            message = register(self.message)
            if not message or not owner(window, ct.byref(check)) or check.value != pid.value:
                return False
            posted = bool(post(window, message, 0, 0))
            return handle if posted else None
        finally:
            if not posted:
                close_handle(handle)

    def open_process(self, pid, access):
        from ctypes import wintypes as w

        open_process = self.native('kernel32', 'OpenProcess', w.HANDLE, w.DWORD, w.BOOL, w.DWORD)
        handle = open_process(access, False, pid)
        if not handle and ct.get_last_error() != 87:
            raise ct.WinError(ct.get_last_error())
        return handle

    def image(self, handle):
        from ctypes import wintypes as w

        buffer, size = ct.create_unicode_buffer(32768), w.DWORD(32768)
        query = self.native('kernel32', 'QueryFullProcessImageNameW', w.BOOL,
                            w.HANDLE, w.DWORD, w.LPWSTR, ct.POINTER(w.DWORD))
        if not query(handle, 0, buffer, ct.byref(size)):
            raise ct.WinError(ct.get_last_error())
        return Path(buffer.value)

    def created(self, handle):
        from ctypes import wintypes as w

        values = (w.FILETIME * 4)()
        query = self.native('kernel32', 'GetProcessTimes', w.BOOL, w.HANDLE, *([ct.POINTER(w.FILETIME)] * 4))
        if not query(handle, *(ct.byref(value) for value in values)):
            raise ct.WinError(ct.get_last_error())
        return values[0].dwHighDateTime << 32 | values[0].dwLowDateTime

    def session(self, pid):
        from ctypes import wintypes as w

        value = w.DWORD()
        query = self.native('kernel32', 'ProcessIdToSessionId', w.BOOL, w.DWORD, ct.POINTER(w.DWORD))
        if not query(pid, ct.byref(value)):
            raise ct.WinError(ct.get_last_error())
        return value.value

    def check_process(self, process, pid):
        from ctypes import wintypes as w

        in_job = w.BOOL()
        query = self.native('kernel32', 'IsProcessInJob', w.BOOL, w.HANDLE, w.HANDLE, ct.POINTER(w.BOOL))
        if not query(process, None, ct.byref(in_job)) or in_job.value or self.session(pid) != self.session(os.getpid()):
            raise AppError('app_start')

    def direct(self, executable, command, env):
        import _winapi as win

        startup = subprocess.STARTUPINFO()
        suspended = 4  # CREATE_SUSPENDED
        try:
            handles = win.CreateProcess(str(executable), command, None, None, False,
                                        subprocess.CREATE_BREAKAWAY_FROM_JOB | suspended, env,
                                        str(executable.parent), startup)
        except PermissionError:
            # The core's launcher normally allows children to leave the job implicitly.
            handles = win.CreateProcess(str(executable), command, None, None, False,
                                        suspended, env, str(executable.parent), startup)
        process, thread, pid, _ = handles
        try:
            self.check_process(process, pid)
            return process, thread, pid
        except BaseException:
            try:
                self.kill(process)
            finally:
                win.CloseHandle(process)
                win.CloseHandle(thread)
            raise

    def wmi(self, executable, command, ready):
        from ctypes import wintypes as w

        # WMI can create the process outside a parent job. Its single suspended thread
        # remains stopped until the core has verified the image, session and provider parent.
        result = updater.powershell(f"""
$env:PITO_UPDATE_READY = {updater.ps(str(ready)) if ready else '$null'}
$vars = [string[]]@(Get-ChildItem Env: | ForEach-Object {{ $_.Name + '=' + $_.Value }})
$startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{{
    CreateFlags = [uint32]0x01000404
    EnvironmentVariables = $vars
}}
$command = {updater.ps(command)}
$result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{{
    CommandLine = $command
    CurrentDirectory = {updater.ps(str(executable.parent))}
    ProcessStartupInformation = $startup
}}
if ($result.ReturnValue -ne 0 -or -not $result.ProcessId) {{ throw 'Could not create app process' }}
$id = $result.ProcessId
$process = Get-CimInstance Win32_Process -Filter "ProcessId = $id"
if (-not $process -or $process.CommandLine -cne $command) {{ throw 'App process identity unavailable' }}
try {{
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId = $($process.ParentProcessId)"
    if (-not $parent -or $parent.Name -ine 'WmiPrvSE.exe' -or $parent.CreationDate -gt $process.CreationDate) {{
        throw 'App process was not created by the WMI provider'
    }}
    $threads = @(Get-CimInstance Win32_Thread -Filter "ProcessHandle = '$id'")
    if ($threads.Count -ne 1) {{ throw 'Expected one suspended app thread' }}
    "$id $($threads[0].Handle) $($process.CreationDate.ToFileTimeUtc())"
}} catch {{
    $null = Invoke-CimMethod -InputObject $process -MethodName Terminate -Arguments @{{Reason = [uint32]1}}
    throw
}}
""", ERRORS['app_start'])
        pid, tid, created = map(int, result.split())
        process = self.open_process(pid, 1 | 0x1000 | 0x100000)
        if not process:
            raise AppError('app_start')
        owned = False
        thread = None
        try:
            # WMI's timestamp has microsecond precision, while the native handle has 100 ns precision.
            owned = abs(self.created(process) - created) < 10 and self.image(process) == executable
            if not owned:
                raise AppError('app_start')
            # A WMI child can still belong to the provider's job. Its verified provider
            # parent is independent of the scheduled task, as with the core update worker.
            if self.session(pid) != self.session(os.getpid()):
                raise AppError('app_start')
            open_thread = self.native('kernel32', 'OpenThread', w.HANDLE, w.DWORD, w.BOOL, w.DWORD)
            thread_pid = self.native('kernel32', 'GetProcessIdOfThread', w.DWORD, w.HANDLE)
            thread = open_thread(0x802, False, tid)
            if not thread or thread_pid(thread) != pid:
                raise AppError('app_start')
            return process, thread, pid
        except BaseException:
            try:
                if owned:
                    self.kill(process)
            finally:
                self.release(process)
                if thread:
                    self.release(thread)
            raise

    @contextmanager
    def suspended(self, executable, args, env, ready=None):
        command = subprocess.list2cmdline(args)
        try:
            process, thread, pid = self.direct(executable, command, env)
        except (AppError, OSError):
            try:
                process, thread, pid = self.wmi(executable, command, ready)
            except (OSError, ValueError, RuntimeError) as error:
                raise AppError('app_start') from error
        try:
            yield process, thread, pid
        except BaseException:
            try:
                self.kill(process)
            finally:
                self.release(process)
            raise
        finally:
            self.release(thread)

    def check_detach(self):
        # Probe with the core interpreter and end the suspended process before it runs any code.
        executable = Path(sys._base_executable)
        try:
            with self.suspended(executable, [str(executable)], None) as (process, _, _):
                self.kill(process)
            self.release(process)
        except OSError as error:
            raise AppError('app_start') from error

    def launch(self, executable, hidden, ready, register):
        from ctypes import wintypes as w

        args = [str(executable), *(['--startup'] if hidden else [])]
        env = os.environ.copy()
        env.pop('PITO_UPDATE_READY', None)
        if ready is not None:
            env['PITO_UPDATE_READY'] = str(ready)
        with self.suspended(executable, args, env, ready) as (process, thread, pid):
            if register is not None:
                register([pid, self.created(process)])
            resume = self.native('kernel32', 'ResumeThread', w.DWORD, w.HANDLE)
            if resume(thread) == 0xffffffff:
                raise AppError('app_start')
            return process

    @staticmethod
    def exited(handle):
        import _winapi as win
        return win.WaitForSingleObject(handle, 0) == win.WAIT_OBJECT_0

    @staticmethod
    def release(handle):
        import _winapi as win
        win.CloseHandle(handle)

    def kill(self, handle):
        import _winapi as win
        if not self.exited(handle):
            try:
                win.TerminateProcess(handle, 1)
            except PermissionError:
                if not self.exited(handle):
                    raise
        if win.WaitForSingleObject(handle, 5000) != win.WAIT_OBJECT_0:
            raise AppError('app_start')

    def stop_candidate(self, executable, identity):
        pid, created = identity
        handle = self.open_process(pid, 1 | 0x1000 | 0x100000)
        if handle is not None:
            try:
                if not self.exited(handle) and self.created(handle) == created and self.image(handle) == executable:
                    self.kill(handle)
            finally:
                self.release(handle)


def move(source, target):
    if os.path.lexists(target):
        raise FileExistsError(target.name)
    if os.name == 'nt':
        from ctypes import wintypes as w
        rename = WindowsDesktop.native('kernel32', 'MoveFileExW', w.BOOL, w.LPCWSTR, w.LPCWSTR, w.DWORD)
        if not rename(str(source), str(target), 8):  # WRITE_THROUGH without replacement
            raise ct.WinError(ct.get_last_error())
    else:
        source.rename(target)


class AppUpdate:
    def __init__(self, releases, *, desktop=None, sleep=asyncio.sleep):
        self.releases = releases
        self.desktop = desktop if desktop is not None else WindowsDesktop()
        self.sleep = sleep
        self.path = releases.folder / 'app.json'
        self.state = {}
        self.job = None

    @property
    def active(self):
        return self.job is not None and self.job in self.releases.jobs.tasks

    @property
    def interrupted(self):
        return self.state.get('state') == 'updating' and not self.active

    @property
    def queued(self):
        return self.state.get('state') == 'queued'

    def installed(self):
        row = self.desktop.registry()
        if row is None:
            return None
        exe, version = row
        updates.version(version)
        self.check_path(exe)
        return exe, version

    def check_path(self, exe):
        if (not exe.is_absolute() or exe.name.lower() != EXE or exe.parent == Path(exe.anchor)
                or any(part in ('.', '..') or ':' in part or part.endswith((' ', '.')) for part in exe.parts[1:])
                or not self.desktop.local(exe) or self.releases.folder.is_relative_to(exe.parent)):
            raise AppError('app_files')
        safe_path(exe.parent, 'directory')

    def offer(self, current):
        local = next(((data, manifest, sig) for _, data, manifest, sig in self.releases.rows
                      if 'windows' in data['files']), None)
        public = self.releases.public_release
        choice, source = local, 'local'
        if (public and 'windows' in public[0]['files']
                and (not local or updates.version(public[0]['version']) > updates.version(local[0]['version']))):
            choice, source = public, 'public'
        if choice and updates.version(choice[0]['version']) > updates.version(current):
            return choice, source
        return None

    def busy(self, app, own=None):
        previous = app.with_name(app.name + PREVIOUS)
        if os.path.lexists(previous):
            raise AppError('app_busy')
        cutoff = self.releases.wall() - 1800
        for stage in app.parent.glob(STAGE + '*'):
            if stage != own:
                try:
                    if stage.lstat().st_mtime >= cutoff:
                        raise AppError('app_busy')
                except FileNotFoundError:
                    continue

    def _status(self):
        running, version, problem = False, None, None
        try:
            row = self.installed()
            if row is None:
                return None
            exe, version = row
            running = self.desktop.running()
            if self.active or self.interrupted or self.state.get('transaction') is not None:
                raise AppError('app_busy')
            bundle(exe.parent)
            self.busy(exe.parent)
        except AppError as error:
            problem = error.code
        except (OSError, ValueError):
            problem = 'app_files'
        offered = self.offer(version) if version is not None else None
        release = offered[0][0] if offered else None
        return dict(version=version, available=release['version'] if release else None,
                    notes=release['notes'] if release else None, size=release['files']['windows']['size'] if release else None,
                    running=running, can_update=problem is None, problem=problem,
                    **{key: self.state.get(key) for key in ('state', 'step', 'error', 'finished')})

    async def status(self):
        return await disk_work(self._status) if self.releases.windows else None

    def _write(self, state):
        self.path.parent.mkdir(mode=0o700, exist_ok=True)
        updater.write(self.path, state)

    def finish_queue(self, queue, error):
        with self.gate():
            current = self._load()
            if current == queue:
                row = dict(state='failed', step=None, error=error, finished=self.releases.wall())
                self._write(row)
                self.state = row
                self.releases.announce()
            elif self.state == queue:
                self.state = current
                self.releases.announce()

    async def record(self, state, step=None, error=None, transaction=None):
        row = dict(state=state, step=step, error=error, finished=None if state == 'updating' else self.releases.wall())
        if transaction is not None:
            row['transaction'] = transaction
        await disk_work(self._write, row)
        step_changed = step != self.state.get('step') or error != self.state.get('error')
        self.state = row
        self.releases.announce(app_change=step_changed)

    async def _package(self, choice, archive):
        (release, manifest, signature), source = choice
        try:
            updates.verify_release(manifest, signature)
            if updates.parse_manifest(manifest) != release:
                raise ValueError('Release metadata changed')
        except (InvalidSignature, ValueError) as error:
            raise AppError('app_signature') from error
        item = release['files']['windows']
        if item['size'] > ARCHIVE_LIMIT:
            raise AppError('app_download')
        try:
            if source == 'local':
                await disk_work(copy_package, self.releases.root / release['version'] / item['name'], archive,
                                item['size'])
            else:
                url = f"{self.releases.source}/download/v{release['version']}/{item['name']}"
                async with asyncio.timeout(DOWNLOAD_SECONDS), updates.source_session() as session:
                    with archive.open('xb') as file:
                        if await updates.read_source(session, url, item['size'], file.write) != item['size']:
                            raise AppError('app_download')
            if not await disk_work(updater.matches, archive, item['size'], item['sha256']):
                raise AppError('app_download')
        except (ClientError, OSError, ValueError, TimeoutError, AppError) as error:
            raise AppError('app_download') from error

    def _paths(self, tx):
        exe = Path(tx['exe'])
        self.check_path(exe)
        installed = self.desktop.registry()
        if (not installed or installed[0] != exe or installed[1] not in (tx['old_version'], tx['version'])
                or not re.fullmatch(re.escape(STAGE) + r'[A-Za-z0-9_-]+', tx['stage'])):
            raise AppError('app_files')
        app = exe.parent
        return app, app.parent / tx['stage'], app.with_name(app.name + PREVIOUS)

    def _guard_owned(self, previous, tx):
        if not os.path.lexists(previous):
            return False
        marker = previous / 'owner'
        safe_path(marker, 'file')
        if json.loads(marker.read_text('utf-8')) != tx['stage']:
            raise AppError('app_busy')
        return True

    def _install(self, tx):
        app, stage, previous = self._paths(tx)
        if self.installed() != (Path(tx['exe']), tx['old_version']):
            raise AppError('app_busy')
        self.busy(app, stage)
        bundle(app)
        incoming, backup, guard = (stage / name for name in ('incoming', 'backup', 'guard'))
        safe_path(incoming, 'directory')
        names = sorted(p.name for p in incoming.iterdir())
        targets = {name.lower() for name in names}
        old = sorted(p.name for p in app.iterdir() if p.name.lower() in targets)
        for name in old:
            safe_tree(app / name, 'directory' if name.lower() == 'data' else 'file')
        for name in names:
            safe_tree(incoming / name, 'directory' if name == 'data' else 'file')
        backup.mkdir()
        guard.mkdir()
        updater.write(guard / 'owner', tx['stage'])
        tx['moves'] = {'old': old, 'new': names}
        self._write(self.state)
        move(guard, previous)
        for name in old:
            move(app / name, backup / name)
        for name in names:
            move(incoming / name, app / name)

    def _undo(self, tx):
        app, stage, previous = self._paths(tx)
        if os.path.lexists(stage / 'guard'):
            # The guard move preceded all bundle moves. If it failed, the other updater owns its guard.
            safe_path(stage / 'guard', 'directory')
            return
        if not self._guard_owned(previous, tx):
            raise AppError('app_files')
        incoming, backup = stage / 'incoming', stage / 'backup'
        for folder in (incoming, backup):
            safe_path(folder, 'directory')
        for name in (*tx['moves']['old'], *tx['moves']['new']):
            if name.lower() != 'data' and not ROOT_FILE.fullmatch(name):
                raise AppError('app_files')
        # A missing source means the forward move happened. Move the new entry back before
        # restoring the old entry. Each recovered source makes its action a no-op on retry.
        for name in reversed(tx['moves']['new']):
            if not os.path.lexists(incoming / name):
                safe_tree(app / name, 'directory' if name == 'data' else 'file')
                move(app / name, incoming / name)
            else:
                safe_tree(incoming / name, 'directory' if name == 'data' else 'file')
        for name in reversed(tx['moves']['old']):
            if os.path.lexists(backup / name):
                safe_tree(backup / name, 'directory' if name.lower() == 'data' else 'file')
                move(backup / name, app / name)
        bundle(app)
        self.desktop.registry((Path(tx['exe']), tx['old_version']))

    def _restore(self, tx):
        app, _, _ = self._paths(tx)
        exe = app / EXE
        if not tx.get('restored'):
            if 'candidate' in tx:
                self.desktop.stop_candidate(exe, tx['candidate'])
            if 'moves' in tx:
                with self.desktop.reserve():
                    self._undo(tx)
                    tx['restored'] = True
                    self._write(self.state)
        if type(tx.get('hidden')) is bool and not self.desktop.running():
            bundle(app)
            try:
                self.desktop.release(self.desktop.launch(exe, tx['hidden'], None, None))
            except (AppError, OSError):
                # The installation has already been restored. Leave it available for manual launch.
                pass

    def _clean(self, tx):
        _, stage, previous = self._paths(tx)
        if 'moves' in tx and not os.path.lexists(stage / 'guard') and self._guard_owned(previous, tx):
            safe_tree(previous, 'directory')
            safe_path(stage, 'directory')
            move(previous, stage / 'guard')
        if os.path.lexists(stage):
            safe_tree(stage, 'directory')
            shutil.rmtree(stage)

    async def clean(self, tx):
        try:
            await disk_work(self._clean, tx)
            row = {key: value for key, value in self.state.items() if key != 'transaction'}
            await disk_work(self._write, row)
            self.state = row
        except (AppError, OSError, ValueError):
            # Keep the journal if cleanup is blocked. Never delete an unverified workspace.
            pass

    def _load(self):
        if not os.path.lexists(self.path):
            return {}
        safe_path(self.path, 'file')
        row = json.loads(self.path.read_text('utf-8'))
        if not isinstance(row, dict):
            raise ValueError('Invalid app update journal')
        return row

    def gate(self):
        return updater.gate(self.path.parent.parent / 'app-update.lock', True)

    async def recover(self):
        if not self.releases.windows:
            return
        try:
            with self.gate():
                await self._recover()
        except (AppError, OSError, ValueError, KeyError, TypeError):
            self.state = dict(state='updating', step='install', error='interrupted')

    async def _recover(self):
        self.state = await disk_work(self._load)
        tx = self.state.get('transaction')
        if self.state.get('state') == 'updating':
            if tx is not None:
                try:
                    await disk_work(self._restore, tx)
                except (AppError, OSError, ValueError):
                    await self.record('updating', 'install', 'interrupted', tx)
                    return
            await self.record('failed', error='interrupted', transaction=tx)
        if tx is not None:
            await self.clean(tx)

    async def _close(self, tx):
        handle = None

        def remember(hidden):
            tx['hidden'] = hidden
            self._write(self.state)

        def ask():
            nonlocal handle
            handle = self.desktop.close_window(Path(tx['exe']), remember)

        if await disk_work(self.desktop.running):
            await disk_work(self.desktop.check_detach)
        else:
            return
        deadline = self.releases.clock() + 20
        try:
            while await disk_work(self.desktop.running) or (handle and not self.desktop.exited(handle)):
                if self.releases.clock() >= deadline:
                    raise AppError('app_unsaved')
                if not handle:
                    await disk_work(ask)
                await self.sleep(.2)
        finally:
            if handle:
                self.desktop.release(handle)

    @contextmanager
    def _launch(self, tx, ready):
        def remember(identity):
            tx['candidate'] = identity
            self._write(self.state)

        handle = self.desktop.launch(Path(tx['exe']), tx['hidden'], ready, remember)
        try:
            yield handle
        finally:
            self.desktop.release(handle)

    async def _start(self, tx, ready):
        try:
            async with disk_context(self._launch(tx, ready)) as handle:
                deadline = self.releases.clock() + 45
                while not ready.is_file():
                    if self.desktop.exited(handle) or self.releases.clock() >= deadline:
                        raise AppError('app_start')
                    await self.sleep(.2)
                safe_path(ready, 'file')
        except (AppError, OSError) as error:
            raise AppError('app_start') from error

    def submit(self, installed, choice, device, *, queue=None):
        exe, installed_version = installed
        version = choice[0][0]['version']

        async def work(_):
            tx = None
            try:
                await self.record('updating', 'download')
                await disk_work(self.busy, exe.parent)
                stage = Path(await disk_work(lambda: tempfile.mkdtemp(prefix=STAGE, dir=exe.parent.parent)))
                tx = dict(exe=str(exe), stage=stage.name, old_version=installed_version, version=version)
                await self.record('updating', 'download', transaction=tx)
                archive = stage / 'package.zip'
                await self._package(choice, archive)
                await disk_work(unzip, archive, stage / 'incoming')
                if await disk_work(self.installed) != installed:
                    raise AppError('app_busy')
                await disk_work(self.busy, exe.parent, stage)
                await self.record('updating', 'close', transaction=tx)
                await disk_work(self.busy, exe.parent, stage)
                await self._close(tx)
                await self.record('updating', 'install', transaction=tx)
                with self.desktop.reserve():
                    await disk_work(self._install, tx)
                    if 'hidden' not in tx:
                        await disk_work(self.desktop.registry, (exe, version))
                if 'hidden' in tx:
                    await self.record('updating', 'start', transaction=tx)
                    await self._start(tx, exe.parent.with_name(exe.parent.name + PREVIOUS) / 'ready')
                    await disk_work(self.desktop.registry, (exe, version))
            except (AppError, OSError, ValueError) as error:
                code = error.code if isinstance(error, AppError) else 'app_files'
                if tx is not None:
                    try:
                        await disk_work(self._restore, tx)
                    except (AppError, OSError, ValueError):
                        await self.record('updating', 'install', code, tx)
                        raise ApiError(409, code, ERRORS[code]) from None
                await self.record('rolled_back' if tx and 'moves' in tx else 'failed',
                                  error=code, transaction=tx)
                if tx is not None:
                    await self.clean(tx)
                raise ApiError(409, code, ERRORS[code]) from None
            await self.record('done', transaction=tx)
            await self.clean(tx)
            return 0, 'The Windows app was updated'

        with ExitStack() as stack:
            try:
                stack.enter_context(self.gate())
            except BlockingIOError:
                raise ApiError(409, 'update_running', 'A Windows app update is already running') from None
            try:
                self.state = self._load()
            except (AppError, OSError, ValueError):
                raise ApiError(409, 'update_unsupported', 'The app update journal cannot be read') from None
            if self.queued and self.state != queue:
                raise ApiError(409, 'update_running', 'A Windows app update is already queued')
            if queue is not None and self.state != queue:
                return None
            if self.state.get('state') == 'updating' or self.state.get('transaction') is not None:
                raise ApiError(409, 'update_running', 'A previous Windows app update needs recovery')
            if queue is not None:
                # Consume approval before any work can start. Restart recovery will never retry it.
                row = dict(state='updating', step='download', error=None, finished=None)
                self._write(row)
                self.state = row
                self.releases.announce()
            try:
                self.job = self.releases.jobs.submit(None, 'updates.app', version, device, work,
                                                     key=('updates.app',), timeout=900)['id']
            except ApiError as error:
                if queue is not None:
                    row = dict(state='failed', step=None, error='app_busy', finished=self.releases.wall())
                    self._write(row)
                    self.state = row
                    self.releases.announce()
                if error.code == 'update_running':
                    raise ApiError(409, 'jobs_running', 'Wait for the core update to finish') from None
                raise
            permit = stack.pop_all()
            self.releases.jobs.tasks[self.job].add_done_callback(lambda _: permit.close())
        return {'state': 'updating', 'version': version}
