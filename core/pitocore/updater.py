"""Standalone update worker. Run with the base Python, outside the venv."""
import base64
import hashlib
import json
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import tomllib
from contextlib import closing, contextmanager, suppress
from pathlib import Path
from urllib.request import HTTPRedirectHandler, Request, ProxyHandler, build_opener

SERVICE = ('systemctl', '--user')
CORE = 'pitocore.service'
STOP_WINDOW = 120
JOBS_RUNNING = 'Wait for running jobs to finish before updating the core'
DATABASES = ('pitocore.db', 'history.db')


def lock_windows(handle, exclusive):
    import ctypes as ct
    import msvcrt
    from ctypes import wintypes as wt

    class Overlapped(ct.Structure):
        _fields_ = [('internal', ct.c_size_t), ('internal_high', ct.c_size_t),
                    ('offset', wt.DWORD), ('offset_high', wt.DWORD), ('event', wt.HANDLE)]

    lock = ct.WinDLL('kernel32', use_last_error=True).LockFileEx
    lock.argtypes = [wt.HANDLE, wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, ct.POINTER(Overlapped)]
    lock.restype = wt.BOOL
    if not lock(msvcrt.get_osfhandle(handle.fileno()), 3 if exclusive else 1, 0, 1, 0, ct.byref(Overlapped())):
        error = ct.get_last_error()
        if error == 33:  # ERROR_LOCK_VIOLATION
            raise BlockingIOError('The update lock is held')
        raise ct.WinError(error)


@contextmanager
def gate(path, exclusive):
    with path.open('ab') as lock:
        if sys.platform == 'win32':
            lock_windows(lock, exclusive)
        elif sys.platform == 'linux':
            import fcntl

            mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        yield


def job_gate(folder, *, exclusive):
    return gate(folder.parent / 'update-jobs.lock', exclusive)


def matches(path, size, sha256):
    with path.open('rb') as handle:
        return os.fstat(handle.fileno()).st_size == size and hashlib.file_digest(handle, 'sha256').hexdigest() == sha256


def replace(source, target):
    if sys.platform != 'win32':
        source.replace(target)
        return
    import ctypes as ct
    from ctypes import wintypes as wt

    move = ct.WinDLL('kernel32', use_last_error=True).MoveFileExW
    move.argtypes, move.restype = [wt.LPCWSTR, wt.LPCWSTR, wt.DWORD], wt.BOOL
    deadline = time.monotonic() + 1
    while not move(str(source), str(target), 9):  # REPLACE_EXISTING | WRITE_THROUGH
        error = ct.get_last_error()
        if error not in (5, 32, 33) or time.monotonic() >= deadline:
            raise ct.WinError(error)
        time.sleep(0.025)


def write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix='.' + path.name, delete=False) as handle:
        temporary = Path(handle.name)
        try:
            handle.write(json.dumps(data).encode('utf-8'))
            handle.flush()
            os.fsync(handle.fileno())
            handle.close()
            replace(temporary, path)
            if sys.platform == 'linux':
                fd = os.open(path.parent, os.O_DIRECTORY)
                try:
                    os.fsync(fd)
                finally:
                    os.close(fd)
        finally:
            temporary.unlink(missing_ok=True)


def status(folder):
    try:
        return json.loads((folder / 'status.json').read_text('utf-8'))
    except FileNotFoundError:
        return {}


def record(folder, state, step, error=None, scratch=None, *, attempt=None):
    staging = step == 'queued' and state == 'updating'
    row = dict(state=state, step=step, error=error, scratch=scratch,
               queued=time.time() if staging else None, finished=None if state == 'updating' else time.time())
    if not staging:
        attempt = status(folder).get('attempt')
    if attempt is not None:
        row['attempt'] = attempt
    write(folder / 'status.json', row)


def execute(args, error, *, env=None, timeout=60, capture=False):
    try:
        result = subprocess.run(args, timeout=timeout, check=True, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, text=True,
                                creationflags=subprocess.CREATE_NO_WINDOW if sys.platform == 'win32' else 0)
        return result.stdout
    except (OSError, subprocess.SubprocessError):
        raise ValueError(error) from None


def process():
    value = execute((*SERVICE, 'show', CORE, '-p', 'MainPID', '-p', 'InvocationID'),
                    'The service process could not be checked', timeout=3, capture=True)
    fields = dict(line.split('=', 1) for line in value.splitlines() if '=' in line)
    return int(fields.get('MainPID', 0)), fields.get('InvocationID')


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def health(job, old_pid, *, clock=time.monotonic, sleep=time.sleep, window=45, stable=10, stop_window=STOP_WINDOW):
    def instance():
        if windows := job.get('windows'):
            identity = windows_task(windows, 'inspect')
            return bool(identity), identity
        return process()

    if old_pid:
        stop_deadline = clock() + stop_window
        while clock() <= stop_deadline:
            try:
                if instance()[0] != old_pid and clock() <= stop_deadline:
                    break
            except (OSError, ValueError):
                pass
            remaining = stop_deadline - clock()
            if remaining <= 0:
                raise ValueError('The previous core process did not stop in time')
            sleep(min(0.5, remaining))
        else:
            raise ValueError('The previous core process did not stop in time')
    settings = Path(job['config'])
    login = ''
    if settings.exists():
        login = tomllib.loads(settings.read_text('utf-8')).get('tailscale_user', '').strip().lower()
    request = Request(f"http://127.0.0.1:{job['port']}/api/v1/hello",
                      headers={'Tailscale-User-Login': login} if login else {})
    opener = build_opener(ProxyHandler({}), NoRedirect())
    deadline = clock() + window
    while clock() < deadline:
        try:
            current = instance()
            if current[0] and current[0] != old_pid:
                with opener.open(request, timeout=2) as response:
                    hello = json.loads(response.read(4096))
                    version_ok = not job.get('version') or response.headers.get('X-PitoCORE-Version') == job['version']
                if (isinstance(hello, dict) and hello.get('api') == 1 and hello.get('machine_id') == job['machine']
                        and version_ok and clock() <= deadline and instance() == current):
                    until = clock() + stable
                    while clock() < until:
                        sleep(min(0.5, until - clock()))
                        if instance() != current:
                            raise RuntimeError('The core stopped during its startup check')
                    return
        except (OSError, ValueError):
            pass
        sleep(0.5)
    raise ValueError('The core did not answer after the restart')


def restart(folder, job, old_pid):
    if windows := job.get('windows'):
        with gate(folder / 'restart.lock', True):
            windows_task(windows, 'start')
            health(job, old_pid)
    else:
        execute((*SERVICE, 'restart', '--no-block', CORE), 'The core restart failed', timeout=5)
        health(job, old_pid)


def copy_database(source, target):
    with closing(sqlite3.connect(source.as_uri() + '?mode=ro', uri=True)) as src:
        with closing(sqlite3.connect(target)) as dst:
            src.backup(dst)


def database_backup(folder):
    data = folder.parent
    with tempfile.NamedTemporaryFile(dir=data, prefix='.db-backup-', delete=False) as handle:
        path = Path(handle.name)
    try:
        copy_database(data / 'pitocore.db', path)
        path.replace(data / 'pitocore-before-update.db')
    finally:
        path.unlink(missing_ok=True)


def regular_windows_path(path):
    for component in (path, *path.parents):
        if getattr(component.lstat(), 'st_file_attributes', 0) & 0x400:  # FILE_ATTRIBUTE_REPARSE_POINT
            raise ValueError('The Windows setup path contains a reparse point')


def windows_ledger(path):
    regular_windows_path(path)
    data = json.loads(path.read_text('utf-8-sig'))
    if not isinstance(data, dict):
        raise ValueError('The Windows setup ledger is invalid')
    return data


def windows_install(env, port, base):
    local = Path(os.environ.get('LOCALAPPDATA', ''))
    install = local / 'PitoCORE' / 'windows-setup'
    if not local.is_absolute() or env != install / 'venv':
        raise FileNotFoundError
    ledger = install / 'setup.json'
    record = windows_ledger(ledger)
    regular_windows_path(env)
    task, owner = record.get('task'), record.get('owner')
    if not task:
        raise FileNotFoundError
    if (not isinstance(task, str) or not re.fullmatch(r'PitoCORE-[0-9a-f]{32}', task)
            or not isinstance(owner, str) or not owner or record.get('corePort') != port):
        raise ValueError('The Windows setup ledger does not match this core')
    pythonw = Path(base).with_name('pythonw.exe')
    regular_windows_path(pythonw)
    if not pythonw.is_file() or not (env / 'Scripts/pythonw.exe').is_file() or pythonw.is_relative_to(env):
        raise ValueError('The Windows setup Python could not be verified')
    return dict(task=task, owner=owner, port=port, pythonw=str(pythonw),
                launcher=str(install / 'update-launcher.py'))


def ps(value):
    encoded = base64.b64encode(value.encode('utf-8')).decode('ascii')
    return f"([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{encoded}')))"


def powershell(script, error, timeout=15):
    executable = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    encoded = base64.b64encode(("$ErrorActionPreference = 'Stop'\n" + script).encode('utf-16-le')).decode('ascii')
    return execute((str(executable), '-NoProfile', '-NonInteractive', '-EncodedCommand', encoded),
                   error, timeout=timeout, capture=True).strip()


def windows_task(windows, action):
    launcher = Path(windows['launcher'])
    ledger = launcher.with_name('setup.json')
    record = windows_ledger(ledger)
    if any(record.get(key) != windows[key] for key in ('owner', 'task')) or record.get('corePort') != windows['port']:
        raise ValueError('The Windows setup ledger has changed')
    name, owner = ps(windows['task']), ps(windows['owner'])
    running = ps(str(launcher.parent / 'venv/Scripts/pythonw.exe'))
    pythonw, arguments = ps(windows['pythonw']), ps(f'-I "{launcher}" serve')
    recorded_python = record.get('updaterPython')
    recorded = (isinstance(recorded_python, str) and Path(recorded_python) == Path(windows['pythonw'])
                and isinstance(record.get('updaterFolder'), str))
    ledger_matches = '$true' if recorded else '$false'
    commands = {
        'inspect': '',
        'prepare': rf"""
if ($legacy) {{
    $action = New-ScheduledTaskAction -Execute {pythonw} -Argument {arguments}
    Set-ScheduledTask -TaskPath '\' -TaskName {name} -Action $action | Out-Null
}}
""",
        'stop': """
if ($registered.GetInstances(0).Count) { $registered.Stop(0) }
$limit = [Diagnostics.Stopwatch]::StartNew()
while ($registered.GetInstances(0).Count) {
    if ($limit.Elapsed.TotalSeconds -ge 15) { throw 'The core task did not stop' }
    Start-Sleep -Milliseconds 250
}
""",
        'start': '$registered.Run($null) | Out-Null',
    }
    return powershell(rf"""
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$task = Get-ScheduledTask -TaskPath '\' -TaskName {name}
$action = $task.Actions[0]
# The task object names the account without its computer or domain. The exported task has the SID.
$account = ([xml](Export-ScheduledTask -TaskPath '\' -TaskName {name})).Task.Principals.Principal.UserId
$legacy = $action.Execute -ieq {running} -and $action.Arguments -ceq '-I -m pitocore serve'
$managed = {ledger_matches} -and $action.Execute -ieq {pythonw} -and $action.Arguments -ceq {arguments}
if ($identity.Name -cne {owner} -or $task.Actions.Count -ne 1 -or (-not $legacy -and -not $managed) -or
    $account -notin @($identity.Name, $identity.User.Value) -or
    $task.Principal.LogonType -ne 'Interactive' -or $task.Principal.RunLevel -ne 'Limited' -or
    -not $task.Settings.Enabled) {{ throw 'The scheduled core task does not match setup' }}
$scheduler = New-Object -ComObject 'Schedule.Service'
$scheduler.Connect()
$registered = $scheduler.GetFolder('\').GetTask({name})
{commands[action]}
$instances = $registered.GetInstances(0)
if ($instances.Count -gt 0) {{ $instances.Item(1).InstanceGuid }}
""", 'The scheduled core task could not be verified or changed', timeout=25 if action == 'stop' else 5)


def windows_detach(folder, mode, pythonw):
    command = subprocess.list2cmdline([pythonw, '-I', str(folder / 'updater.py'), str(folder), mode])
    # WMI creates the worker outside the scheduled task's process tree and job.
    powershell(f"""
$startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{{
    CreateFlags = [uint32]0x01000008
    ShowWindow = [uint16]0
}}
$result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{{
    CommandLine = {ps(command)}
    ProcessStartupInformation = $startup
}}
if ($result.ReturnValue -ne 0 -or -not $result.ProcessId) {{ throw 'Could not start the update worker' }}
""", 'The Windows updater could not be started')


def windows_prepare(folder, windows):
    launcher = Path(windows['launcher'])
    if launcher.exists():
        regular_windows_path(launcher)
    with tempfile.NamedTemporaryFile(dir=launcher.parent, delete=False) as handle:
        path = Path(handle.name)
        try:
            handle.write(Path(__file__).read_bytes())
            handle.flush()
            os.fsync(handle.fileno())
            handle.close()
            replace(path, launcher)
        finally:
            path.unlink(missing_ok=True)
    ledger = launcher.with_name('setup.json')
    settings = windows_ledger(ledger)
    if any(settings.get(key) != windows[key] for key in ('task', 'owner')) or settings.get('corePort') != windows['port']:
        raise ValueError('The Windows setup ledger has changed')
    write(ledger, settings | {'updaterPython': windows['pythonw'], 'updaterFolder': str(folder)})
    windows_task(windows, 'prepare')


def windows_stop(job):
    windows_task(job['windows'], 'stop')
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        try:
            # Windows tries a closed port again for two seconds before it says so.
            with socket.create_connection(('127.0.0.1', job['port']), timeout=5):
                pass
        except ConnectionRefusedError:
            return
        except TimeoutError:
            pass
        time.sleep(0.25)
    raise ValueError('The core port did not close after stopping the task')


def wait_windows_exit(pid):
    import ctypes as ct
    from ctypes import wintypes as wt

    kernel = ct.WinDLL('kernel32', use_last_error=True)
    kernel.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
    kernel.OpenProcess.restype = wt.HANDLE
    kernel.WaitForSingleObject.argtypes = [wt.HANDLE, wt.DWORD]
    kernel.WaitForSingleObject.restype = wt.DWORD
    kernel.CloseHandle.argtypes = [wt.HANDLE]
    handle = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
    if not handle:
        if ct.get_last_error() == 87:  # ERROR_INVALID_PARAMETER, the process has exited
            return
        raise ValueError('The previous core process could not be checked')
    try:
        if kernel.WaitForSingleObject(handle, 15000) != 0:
            raise ValueError('The previous core process did not stop in time')
    finally:
        kernel.CloseHandle(handle)


def windows_copy(source, target):
    shutil.copyfile(source, target)
    with open(target, 'rb+') as handle:
        os.fsync(handle.fileno())
    shutil.copystat(source, target)


def windows_database_copies(folder, scratch, *, restore=False):
    copies = folder / Path(scratch).name
    if not restore:
        copies.mkdir()
    for name in DATABASES:
        database, saved = folder.parent / name, copies / name
        source, target = (saved, database) if restore else (database, saved)
        copy_database(source, target)


MUTATING = {'install', 'dependencies', 'check', 'restart', 'rollback'}


def rollback(folder, job, error):
    current = status(folder)
    scratch = current.get('scratch')
    touched = current.get('step') in MUTATING
    windows = job.get('windows')
    stopped = windows and current.get('step') == 'stop'
    if touched or stopped:
        record(folder, 'updating', 'rollback' if touched else 'stop', error, scratch)
        env, saved = Path(job['env']), Path(scratch) / 'original'
        try:
            if windows:
                old_pid = 0
                windows_stop(job)
            else:
                old_pid = process()[0]
                execute((*SERVICE, 'stop', CORE), 'Could not stop the core for rollback', timeout=STOP_WINDOW)
            if touched:
                if saved.exists():
                    if env.exists():
                        replace(env, Path(scratch) / 'replaced')
                    replace(saved, env)
                elif not env.exists():
                    raise ValueError('The saved environment could not be found')
                if windows:
                    windows_database_copies(folder, scratch, restore=True)
            restart(folder, job | {'version': job.get('previous')}, old_pid)
        except (OSError, ValueError, RuntimeError, sqlite3.Error):
            record(folder, 'failed', 'rollback', f'{error}. Rollback failed.', scratch)
            return
    record(folder, 'rolled_back' if touched else 'failed', 'finished', error, scratch)
    cleanup(folder, job, scratch)


def cleanup(folder, job, scratch):
    if scratch:
        try:
            for directory in (Path(scratch), folder / Path(scratch).name) if job.get('windows') else (Path(scratch),):
                with suppress(FileNotFoundError):
                    shutil.rmtree(directory)
        except OSError:
            return  # Leave the path in status so a later check can retry.
    with suppress(OSError):
        (folder / job['wheel']).unlink(missing_ok=True)
    if scratch:
        write(folder / 'status.json', status(folder) | {'scratch': None})


def apply(folder, job):
    wheel, env = folder / job['wheel'], Path(job['env'])
    windows = job.get('windows')
    python = str(env / ('Scripts/python.exe' if windows else 'bin/python'))
    shell = os.environ | {'PITOCORE_CONFIG': job['config'], 'PIP_CONFIG_FILE': os.devnull,
                          'PIP_DISABLE_PIP_VERSION_CHECK': '1'}
    try:
        record(folder, 'updating', 'verify')
        if not matches(wheel, job['size'], job['sha256']):
            raise ValueError('The core wheel has changed')
        scratch = str(env.parent / ('.pitocore-update-' + os.urandom(16).hex()))
        record(folder, 'updating', 'backup', scratch=scratch)
        Path(scratch).mkdir(mode=0o700)
        if windows:
            for path, dirs, files in os.walk(env):
                for name in (*dirs, *files):
                    if getattr((Path(path) / name).lstat(), 'st_file_attributes', 0) & 0x400:
                        raise ValueError('The Windows virtual environment contains a reparse point')
            shutil.copytree(env, Path(scratch) / 'original', symlinks=True, copy_function=windows_copy)
            windows_prepare(folder, windows)
            record(folder, 'updating', 'stop', scratch=scratch)
            windows_stop(job)
            wait_windows_exit(job['pid'])
            windows_database_copies(folder, scratch)
        else:
            shutil.copytree(env, Path(scratch) / 'original', symlinks=True)
            database_backup(folder)
        record(folder, 'updating', 'install', scratch=scratch)
        execute((python, '-I', '-m', 'pip', '--isolated', 'install', '--no-deps', '--force-reinstall', '--no-index',
                 str(wheel)), 'The wheel could not be installed', env=shell, timeout=300)
        record(folder, 'updating', 'dependencies', scratch=scratch)
        execute((python, '-I', '-m', 'pip', '--isolated', 'check'),
                'A dependency is missing or incompatible. Install it offline before updating.', env=shell)
        record(folder, 'updating', 'check', scratch=scratch)
        execute((python, '-I', '-m', 'pitocore', 'check', '--update', job['version']),
                'The installed core did not pass its check', env=shell)
        record(folder, 'updating', 'restart', scratch=scratch)
        restart(folder, job, 0 if windows else job['pid'])
    except (OSError, sqlite3.Error):
        rollback(folder, job, 'The update could not read or write its files')
    except (ValueError, RuntimeError) as error:
        rollback(folder, job, str(error))
    else:
        record(folder, 'done', 'finished', scratch=scratch)
        cleanup(folder, job, scratch)


def worker_gate(folder):
    return gate(folder / 'worker.lock', True)


def main(folder, mode):
    with worker_gate(folder):
        current = status(folder)
        if current.get('state') != 'updating':
            return
        job = json.loads((folder / 'job.json').read_text('utf-8'))
        try:
            # Keep the exclusive permit through validation, restart and any rollback.
            with job_gate(folder, exclusive=True):
                if mode == 'apply' and current['step'] == 'queued':
                    apply(folder, job)
                else:
                    rollback(folder, job, current.get('error') or 'The updater was interrupted')
        except BlockingIOError:
            if current['step'] == 'queued':
                record(folder, 'failed', 'queued', JOBS_RUNNING)
                cleanup(folder, job, None)


def windows_child(args):
    import ctypes as ct
    from ctypes import wintypes as wt

    # Stopping the task ends only this launcher. Its job handle closes with it, which ends the core too.
    class Limits(ct.Structure):  # JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        _fields_ = [('times', ct.c_int64 * 2), ('flags', wt.DWORD), ('sizes', ct.c_size_t * 2), ('active', wt.DWORD),
                    ('affinity', ct.c_size_t), ('classes', wt.DWORD * 2), ('io', ct.c_uint64 * 6),
                    ('memory', ct.c_size_t * 4)]

    kernel = ct.WinDLL('kernel32', use_last_error=True)
    kernel.CreateJobObjectW.argtypes, kernel.CreateJobObjectW.restype = [wt.LPVOID, wt.LPCWSTR], wt.HANDLE
    kernel.SetInformationJobObject.argtypes = [wt.HANDLE, ct.c_int, wt.LPVOID, wt.DWORD]
    kernel.AssignProcessToJobObject.argtypes = [wt.HANDLE, wt.HANDLE]
    limits = Limits(flags=0x3000)  # KILL_ON_JOB_CLOSE | SILENT_BREAKAWAY_OK, as Python's own venv launcher does.
    job = kernel.CreateJobObjectW(None, None)
    if not job or not kernel.SetInformationJobObject(job, 9, ct.byref(limits), ct.sizeof(limits)):
        raise ct.WinError(ct.get_last_error())
    child = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if not kernel.AssignProcessToJobObject(job, int(child._handle)):
        error = ct.get_last_error()
        child.kill()
        raise ct.WinError(error)
    return child.wait()


def windows_serve(launcher, pythonw):
    install = launcher.parent
    settings = windows_ledger(install / 'setup.json')
    folder = Path(settings['updaterFolder'])
    if not folder.is_absolute() or folder.name != 'updates' or Path(settings['updaterPython']) != Path(pythonw):
        return 1
    recovery_deadline = None
    while folder.is_dir():
        try:
            with worker_gate(folder):
                current = status(folder)
                if current.get('state') != 'updating':
                    if current.get('step') == 'rollback':
                        return 1
                    break
            if recovery_deadline is None:
                windows_detach(folder, 'recover', pythonw)
                recovery_deadline = time.monotonic() + 30
            elif time.monotonic() >= recovery_deadline:
                return 1
        except BlockingIOError:
            # Only a worker that is starting the task can authorize booting from the venv.
            try:
                with gate(folder / 'restart.lock', True):
                    pass
            except BlockingIOError:
                break
        time.sleep(0.25)
    venv_pythonw = install / 'venv/Scripts/pythonw.exe'
    return windows_child([str(venv_pythonw), '-I', '-m', 'pitocore', 'serve'])


if __name__ == '__main__':
    if sys.argv[1:] == ['serve'] and sys.platform == 'win32':
        sys.exit(windows_serve(Path(__file__), sys.executable))
    with suppress(BlockingIOError):
        main(Path(sys.argv[1]), sys.argv[2])
