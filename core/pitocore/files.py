"""File operations anchored to resolved directories on Linux."""
import asyncio
import fnmatch
import hashlib
import mimetypes
import os
import re
import secrets
import stat
import sys
import time
from contextlib import ExitStack, asynccontextmanager, contextmanager, suppress
from pathlib import Path
from threading import Lock
from types import SimpleNamespace

from .errors import ApiError, bad, missing

SENSITIVE = ('.env', '.env.*', '.ssh', '.gnupg', '.secrets', '.aws', '.kube', '.docker', '.netrc', '.pgpass',
             '.git-credentials', '.kaggle', '*.pem', '*.key', '*.p12', '*.pfx', '*.jks', '*.keystore', '*.kdbx',
             '*.dpapi', 'id_rsa*', 'id_ed25519*', 'id_ecdsa*', 'auth.json', 'credentials', 'credentials.json', '*_history')
HARMLESS = ('.env.example', '.env.sample', '.env.template', '*.pub')
SENSITIVE_PATTERN = re.compile('|'.join(map(fnmatch.translate, SENSITIVE)))
HARMLESS_PATTERN = re.compile('|'.join(map(fnmatch.translate, HARMLESS)))
SKIP = {'node_modules', '.git', '.venv', '__pycache__', '.cache', 'snap'}
TEXT_LIMIT = 512 * 1024
LIST_LIMIT = 5000
CHUNK = 256 * 1024
LINUX = sys.platform == 'linux'
WINDOWS = sys.platform == 'win32'
COLLISION_SUFFIX = re.compile(r' \([0-9]+\)(?=\.[^.]+$|$)')
VERSION = re.compile(r'[a-f0-9]{64}')
ENDING = re.compile(r'\r\n|\n|\r')


def sensitive_name(name):
    name = name.lower()
    # A collision suffix must keep the original name's sensitivity.
    name = COLLISION_SUFFIX.sub('', name)
    return bool(SENSITIVE_PATTERN.match(name) and not HARMLESS_PATTERN.match(name))


def staging_name(name):
    return name.startswith('.pitocore-') and name.endswith('.part')


def denied():
    return ApiError(403, 'denied', 'The file or folder cannot be opened safely')


def private():
    return ApiError(403, 'outside', 'This place is outside the folders the app may use')


def home_trash():
    configured = Path(os.environ.get('XDG_DATA_HOME', ''))
    if not configured.is_absolute() or '..' in configured.parts:
        configured = Path.home().resolve() / '.local' / 'share'
    return configured / 'Trash'


@contextmanager
def directory(path, create_from=None):
    if not LINUX:
        if not path.is_dir() or path.resolve() != path:
            raise denied()
        yield None
        return
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open(path.anchor, flags)
    try:
        for index, component in enumerate(path.parts[1:], 1):
            if create_from is not None and index >= create_from:
                with suppress(FileExistsError):
                    os.mkdir(component, dir_fd=fd)
            child = os.open(component, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def child(path, fd, name):
    return name if fd is not None else path / name


async def disk_work(fn, *args):
    """Let an in-flight disk write finish before its caller closes the descriptor."""
    task = asyncio.create_task(asyncio.to_thread(fn, *args))
    try:
        return await asyncio.shield(task)
    except asyncio.CancelledError:
        await asyncio.gather(task, return_exceptions=True)
        raise


@asynccontextmanager
async def disk_context(context):
    begin = asyncio.create_task(asyncio.to_thread(context.__enter__))
    try:
        value = await asyncio.shield(begin)
    except asyncio.CancelledError:
        if not isinstance((await asyncio.gather(begin, return_exceptions=True))[0], BaseException):
            await disk_work(context.__exit__, None, None, None)
        raise
    try:
        yield value
    finally:
        await disk_work(context.__exit__, None, None, None)


class Files:
    record_trash = None

    def __init__(self, config):
        self._roots, self.private = config.roots, config.data_dir
        self.max_upload = config.max_upload_mb * 1024 * 1024
        self.changes = Lock()
        self.home_trash = home_trash() if LINUX else None
        self.mount_trash = f'.Trash-{os.getuid()}' if LINUX else None

    @property
    def roots(self):
        return self._roots

    def _hidden(self, path):
        return (path.is_relative_to(self.private) or self.mount_trash in path.parts
                or self.home_trash is not None and path.is_relative_to(self.home_trash)
                or any(staging_name(part) for part in path.parts))

    def _inside(self, path):
        if not any(path.is_relative_to(root) for root in self.roots) or self._hidden(path):
            raise private()

    @staticmethod
    def _disclose(reveal, *parts):
        if not reveal and any(sensitive_name(part) for part in parts):
            raise ApiError(403, 'sensitive', 'This may hold passwords or keys. Confirm to open it.')

    def resolve(self, raw, reveal=False):
        if not isinstance(raw, str) or not raw or '\0' in raw:
            raise bad('A path is needed')
        try:
            requested = Path(raw).expanduser()
        except RuntimeError:
            raise bad('This path cannot be used') from None
        if not requested.is_absolute() or '..' in requested.parts:
            raise bad('The path must be absolute and cannot contain ..')
        self._inside(requested)
        try:
            path = requested.resolve(strict=True)
        except (OSError, RuntimeError, ValueError):
            raise missing('This file or folder does not exist') from None
        self._inside(path)
        self._disclose(reveal, *requested.parts, *path.parts)
        return path

    def _entry(self, path, info, link=False, sensitive=None, blocked=None):
        mode = info.st_mode if info else 0
        kind = 'folder' if stat.S_ISDIR(mode) else 'file' if stat.S_ISREG(mode) else 'other'
        if sensitive is None:
            sensitive = any(sensitive_name(part) for part in path.parts)
        return {'name': path.name, 'path': str(path), 'folder': kind == 'folder', 'kind': kind, 'link': link,
                'size': info.st_size if kind == 'file' else None, 'modified': info.st_mtime if info else None,
                'type': mimetypes.guess_type(path.name)[0] if kind == 'file' else None,
                'sensitive': sensitive, 'blocked': blocked}

    def places(self):
        return [str(root) for root in self.roots
                if not self._hidden(root) and not any(sensitive_name(p) for p in root.parts)]

    def _entries(self, folder, reveal):
        parent_sensitive = any(sensitive_name(p) for p in folder.parts)
        with directory(folder) as fd, os.scandir(folder if fd is None else fd) as entries:
            for item in entries:
                path = folder / item.name
                blocked, info, link = None, None, False
                sensitive = parent_sensitive or sensitive_name(item.name)
                try:
                    info = item.stat(follow_symlinks=False)
                    link = stat.S_ISLNK(info.st_mode) or bool(getattr(info, 'st_reparse_tag', 0))
                    if path in (self.private, self.home_trash) or item.name == self.mount_trash or staging_name(item.name):
                        blocked = 'outside'
                    elif link:
                        info = None
                        resolved = self.resolve(str(path), reveal=True)
                        sensitive |= any(sensitive_name(p) for p in resolved.parts)
                        if resolved == resolved.parent:
                            info = resolved.lstat()
                        else:
                            with directory(resolved.parent) as target:
                                info = os.stat(child(resolved.parent, target, resolved.name),
                                               dir_fd=target, follow_symlinks=False)
                    if blocked is None:
                        if sensitive and not reveal:
                            blocked = 'sensitive'
                        elif not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
                            blocked = 'denied'
                except ApiError as error:
                    blocked = error.code
                except FileNotFoundError:
                    blocked = 'not_found'
                except OSError:
                    blocked = 'denied'
                yield self._entry(path, info, link, sensitive, blocked)

    def list(self, raw, reveal=False):
        folder = self.resolve(raw, reveal)
        entries, more = [], False
        try:
            with self._scan(folder, reveal) as scan:
                for index, entry in enumerate(scan):
                    if index >= LIST_LIMIT:
                        more = True
                        break
                    entries.append(entry)
        except NotADirectoryError:
            raise bad('This is not a folder') from None
        except OSError:
            raise denied() from None
        entries.sort(key=lambda e: (not e['folder'], e['name'].casefold()))
        parent = folder.parent
        if not any(parent.is_relative_to(root) for root in self.roots) or parent == folder:
            parent = None
        return {'path': str(folder), 'parent': str(parent) if parent else None, 'entries': entries, 'more': more}

    @contextmanager
    def _scan(self, folder, reveal):
        entries = self._entries(folder, reveal)
        try:
            yield entries
        finally:
            entries.close()

    def search(self, raw, text, seconds=3, limit=200):
        folder, text = self.resolve(raw), text.strip().casefold()
        if len(text) < 2:
            raise bad('Type at least two letters')
        if not self._is_folder(folder):
            raise bad('This is not a folder')
        end, found, pending = time.monotonic() + seconds, [], [folder]
        while pending:
            candidate = pending.pop()
            try:
                current = self.resolve(str(candidate))
                with self._scan(current, False) as entries:
                    for entry in entries:
                        if time.monotonic() > end or len(pending) >= LIST_LIMIT:
                            return {'entries': found, 'more': True}
                        if entry['blocked'] or entry['sensitive'] or entry['name'] in SKIP:
                            continue
                        if entry['folder'] and not entry['link']:
                            pending.append(Path(entry['path']))
                        if text in entry['name'].casefold():
                            if len(found) == limit:
                                return {'entries': found, 'more': True}
                            found.append(entry)
            except (OSError, ApiError):
                if candidate == folder:
                    raise denied() from None
            if time.monotonic() > end and pending:
                return {'entries': found, 'more': True}
        return {'entries': found, 'more': False}

    def _is_folder(self, path):
        return path.is_dir()

    def open(self, raw, reveal=False):
        path = self.resolve(raw, reveal)
        try:
            with directory(path.parent) as folder:
                handle, info = self._open(path, folder)
                return path, handle, info
        except OSError:
            raise denied() from None

    def _open(self, path, folder):
        name = child(path.parent, folder, path.name)
        if LINUX:
            pinned = os.open(name, os.O_PATH | os.O_NOFOLLOW, dir_fd=folder)
            try:
                info = os.fstat(pinned)
                self._regular(info)
                fd = os.open(f'/proc/self/fd/{pinned}', os.O_RDONLY | os.O_NONBLOCK)
            finally:
                os.close(pinned)
        else:
            info = os.stat(name, follow_symlinks=False)
            self._regular(info)
            fd = os.open(name, os.O_RDONLY | os.O_BINARY)
        try:
            opened = os.fstat(fd)
            self._regular(opened)
            if not os.path.samestat(info, opened) or (not LINUX and path.resolve() != path):
                raise denied()
            return os.fdopen(fd, 'rb'), opened
        except BaseException:
            os.close(fd)
            raise

    @staticmethod
    def _regular(info):
        if not stat.S_ISREG(info.st_mode):
            raise denied()

    @contextmanager
    def download(self, raw, reveal):
        path, handle, info = self.open(raw, reveal)
        with handle:
            yield path, handle, info

    def text(self, raw, reveal=False):
        path, handle, info = self.open(raw, reveal)
        with handle:
            data = handle.read(TEXT_LIMIT + 1)
        return self._text(path, info, data)

    def _text(self, path, info, data):
        cut = len(data) > TEXT_LIMIT
        version = None if cut else hashlib.sha256(data).hexdigest()
        data = data[:TEXT_LIMIT]
        if b'\0' in data:
            raise ApiError(415, 'not_text', 'This is not a text file')
        try:
            text = data.decode('utf-8')
        except UnicodeDecodeError as err:
            if not cut or err.reason != 'unexpected end of data':
                raise ApiError(415, 'not_text', 'This text is not UTF-8') from None
            text = data[:err.start].decode('utf-8')
        return dict(self._entry(path, info), text=text, cut=cut, version=version)

    def save(self, raw, version, text, reveal=False):
        if not VERSION.fullmatch(version):
            raise bad('A complete text version is needed')
        try:
            if '\0' in text or len(text.encode('utf-8')) > TEXT_LIMIT:
                raise bad('Expected UTF-8 text within the editing limit')
        except UnicodeError:
            raise bad('Expected valid UTF-8 text') from None
        conflict = ApiError(409, 'version_changed', 'The text changed or cannot be saved in full')
        try:
            path = self.resolve(raw, reveal)
        except ApiError as error:
            if error.status == 404:
                raise conflict from None
            raise
        try:
            with self.changes, directory(path.parent) as folder:
                name = child(path.parent, folder, path.name)
                handle, info = self._open(path, folder)
                with handle:
                    data = handle.read(TEXT_LIMIT + 1)
                if len(data) > TEXT_LIMIT or hashlib.sha256(data).hexdigest() != version:
                    raise conflict
                previous = self._text(path, info, data)['text']
                data = keep_endings(previous, text).encode('utf-8')
                if len(data) > TEXT_LIMIT:
                    raise ApiError(413, 'too_large', 'This text is larger than the editing limit')
                temp = child(path.parent, folder, f'.pitocore-{secrets.token_hex(16)}.part')
                flags = os.O_WRONLY | os.O_EXCL | os.O_CREAT | getattr(os, 'O_BINARY', 0)
                output = os.open(temp, flags, 0o600, dir_fd=folder)
                try:
                    with os.fdopen(output, 'wb') as out:
                        out.write(data)
                        out.flush()
                        mode = stat.S_IMODE(info.st_mode)
                        if LINUX:
                            os.fchmod(out.fileno(), mode)
                        else:
                            os.chmod(temp, mode)
                        os.fsync(out.fileno())
                        saved = os.fstat(out.fileno())
                    current = os.stat(name, dir_fd=folder, follow_symlinks=False)
                    if (not os.path.samestat(info, current) or LINUX and current.st_ctime_ns != info.st_ctime_ns
                            or current.st_mtime_ns != info.st_mtime_ns or current.st_size != info.st_size):
                        raise conflict
                    os.replace(temp, name, src_dir_fd=folder, dst_dir_fd=folder)
                finally:
                    with suppress(FileNotFoundError):
                        os.unlink(temp, dir_fd=folder)
                return self._text(path, saved, data)
        except FileNotFoundError:
            raise conflict from None
        except OSError:
            raise denied() from None

    @contextmanager
    def target(self, raw, name, reveal):
        create_from = None
        if raw is None:
            if not LINUX:
                raise ApiError(503, 'unavailable', 'Uploads to a pane require Linux')
            home = Path.home().resolve()
            folder = home / 'Downloads' / 'PitoCORE'
            self._inside(folder)
            self._disclose(reveal, *folder.parts)
            root_depth = min(len(root.parts) for root in self.roots if folder.is_relative_to(root))
            create_from = max(len(home.parts), root_depth - 1)
        else:
            folder = self.resolve(raw, reveal)
        self._name(name, reveal, multiline=LINUX)
        self._inside(folder / name)
        try:
            with directory(folder, create_from) as fd:
                yield folder, fd
        except NotADirectoryError:
            raise bad('This is not a folder') from None
        except OSError:
            raise denied() from None

    def _name(self, name, reveal, multiline=False):
        if (not name or name in ('.', '..') or len(name.encode()) > 240 or any(c in name for c in '/\\:\0')
                or not (name.replace('\n', ' ') if multiline else name).isprintable()
                or name.endswith(('.', ' ')) or staging_name(name)):
            raise bad('This name cannot be used')
        self._disclose(reveal, name)

    def mkdir(self, raw, name, reveal=False):
        with self.target(raw, name, reveal) as (folder, fd):
            path = child(folder, fd, name)
            try:
                os.mkdir(path, dir_fd=fd)
            except FileExistsError:
                raise ApiError(409, 'exists', 'Something with this name already exists') from None
            return self._entry(folder / name, os.stat(path, dir_fd=fd, follow_symlinks=False))

    @contextmanager
    def source(self, raw, reveal):
        resolved = self.resolve(raw, reveal)
        requested = Path(raw).expanduser()
        parent = self.resolve(str(requested.parent), reveal) if requested != resolved else resolved.parent
        path = parent / requested.name
        protected = (*self.roots, self.private, self.home_trash)
        if any(root is not None and root.is_relative_to(path) for root in protected):
            raise denied()
        try:
            with directory(parent) as fd:
                name = child(parent, fd, path.name)
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISLNK(info.st_mode):
                    if path.resolve(strict=True) != resolved:
                        raise denied()
                elif path != resolved or not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
                    raise denied()
                yield path, fd, name, info
        except OSError:
            raise denied() from None

    def move(self, raw, destination, name, reveal=False):
        from .trash import rename_new

        with self.changes, self.source(raw, reveal) as (path, src, old, info):
            folder = str(path.parent) if destination is None else destination
            name = path.name if name is None else name
            with self.target(folder, name, reveal) as (parent, dst):
                try:
                    rename_new(src, old, dst, child(parent, dst, name))
                except FileExistsError:
                    raise ApiError(409, 'exists', 'Something with this name already exists') from None
                return self._entry(parent / name, info, stat.S_ISLNK(info.st_mode))

    def trash(self, raw, reveal=False):
        from .trash import discard

        if not LINUX:
            raise ApiError(503, 'unavailable', 'Desktop trash requires Linux')
        with self.changes, self.source(raw, reveal) as (path, fd, name, original):
            def record(*args):
                if self.record_trash is not None:
                    self.record_trash(original, *args)
            discard(path, fd, name, self.home_trash, record)

    @contextmanager
    def staging(self, raw, name, reveal):
        with self.target(raw, name, reveal) as (folder, fd):
            staging = f'.pitocore-{secrets.token_hex(16)}.part'
            scratch = child(folder, fd, staging)
            os.mkdir(scratch, mode=0o700, dir_fd=fd)
            stage_fd = None
            try:
                if fd is not None:
                    stage_fd = os.open(staging, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                temp = child(folder / staging, stage_fd, 'data')
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_BINARY', 0)
                with os.fdopen(os.open(temp, flags, 0o666, dir_fd=stage_fd), 'wb') as out:
                    yield folder, fd, stage_fd, temp, out
            finally:
                if stage_fd is not None or fd is None:
                    with suppress(FileNotFoundError):
                        os.unlink(child(folder / staging, stage_fd, 'data'), dir_fd=stage_fd)
                if stage_fd is not None:
                    os.close(stage_fd)
                os.rmdir(scratch, dir_fd=fd)

    def finish_upload(self, staged, name):
        folder, fd, stage_fd, temp, out = staged
        out.flush()
        info = os.fstat(out.fileno())
        stem, suffix = os.path.splitext(name)
        for number in range(1, 1000):
            new_name = name if number == 1 else f'{stem} ({number}){suffix}'
            path = folder / new_name
            self._inside(path)
            try:
                os.link(temp, child(folder, fd, new_name), src_dir_fd=stage_fd, dst_dir_fd=fd)
            except FileExistsError:
                continue
            return self._entry(path, info)
        raise ApiError(409, 'exists', 'No free name was found')

    async def upload(self, raw, name, chunks, reveal=False):
        async with disk_context(self.staging(raw, name, reveal)) as staged:
            size = 0
            out = staged[-1]
            async for chunk in chunks:
                size += len(chunk)
                if size > self.max_upload:
                    raise ApiError(413, 'too_large', 'This file is larger than the limit')
                try:
                    await disk_work(out.write, chunk)
                except OSError:
                    raise denied() from None
            try:
                return await disk_work(self.finish_upload, staged, name)
            except OSError:
                raise denied() from None


def keep_endings(previous, text):
    old = ENDING.findall(previous)
    if text == previous:
        return text
    lines = ENDING.split(text)
    if lines[-1] == '' and len(lines) > 1:
        lines.pop()
    count = len(lines) if previous.endswith(('\r', '\n')) else len(lines) - 1
    for index in range(count):
        lines[index] += old[min(index, len(old) - 1)] if old else '\n'
    return ''.join(lines)


if WINDOWS:
    import ctypes as ct
    import msvcrt
    from ctypes import wintypes as wt

    KERNEL = ct.WinDLL('kernel32', use_last_error=True)
    NT = ct.WinDLL('ntdll')

    def windows_function(dll, name, result, *args):
        function = getattr(dll, name)
        function.restype, function.argtypes = result, args
        return function

    create_file = windows_function(KERNEL, 'CreateFileW', wt.HANDLE, wt.LPCWSTR, wt.DWORD,
                                   wt.DWORD, wt.LPVOID, wt.DWORD, wt.DWORD, wt.HANDLE)
    close_handle = windows_function(KERNEL, 'CloseHandle', wt.BOOL, wt.HANDLE)
    final_name = windows_function(KERNEL, 'GetFinalPathNameByHandleW', wt.DWORD, wt.HANDLE,
                                  wt.LPWSTR, wt.DWORD, wt.DWORD)
    file_info = windows_function(KERNEL, 'GetFileInformationByHandle', wt.BOOL, wt.HANDLE, wt.LPVOID)
    set_info = windows_function(KERNEL, 'SetFileInformationByHandle', wt.BOOL, wt.HANDLE, ct.c_int,
                                wt.LPVOID, wt.DWORD)
    drive_type = windows_function(KERNEL, 'GetDriveTypeW', wt.UINT, wt.LPCWSTR)
    logical_drives = windows_function(KERNEL, 'GetLogicalDrives', wt.DWORD)
    directory_info = windows_function(KERNEL, 'GetFileInformationByHandleEx', wt.BOOL, wt.HANDLE,
                                      ct.c_int, wt.LPVOID, wt.DWORD)
    status_to_error = windows_function(NT, 'RtlNtStatusToDosError', wt.ULONG, wt.LONG)

    class WindowsInfo(ct.Structure):
        _fields_ = [('attributes', wt.DWORD), ('times', wt.FILETIME * 3), ('volume', wt.DWORD),
                    ('size', wt.DWORD * 2), ('links', wt.DWORD), ('index', wt.DWORD * 2)]

    class RenameInfo(ct.Structure):
        _fields_ = [('replace', wt.DWORD), ('root', wt.HANDLE), ('length', wt.DWORD),
                    ('name', wt.WCHAR * 1)]

    class UnicodeString(ct.Structure):
        _fields_ = [('length', wt.USHORT), ('capacity', wt.USHORT), ('text', wt.LPWSTR)]

    class ObjectAttributes(ct.Structure):
        _fields_ = [('length', wt.ULONG), ('root', wt.HANDLE), ('name', ct.POINTER(UnicodeString)),
                    ('flags', wt.ULONG), ('security', wt.LPVOID), ('quality', wt.LPVOID)]

    class IoStatus(ct.Structure):
        _fields_ = [('status', ct.c_void_p), ('information', ct.c_size_t)]

    class DirectoryInfo(ct.Structure):
        _fields_ = [('next', wt.ULONG), ('index', wt.ULONG), ('times', ct.c_int64 * 4),
                    ('size', ct.c_int64), ('allocation', ct.c_int64), ('attributes', wt.ULONG),
                    ('name_bytes', wt.ULONG), ('ea_size', wt.ULONG), ('name', wt.WCHAR * 1)]

    relative_create = windows_function(NT, 'NtCreateFile', wt.LONG, ct.POINTER(wt.HANDLE), wt.DWORD,
                                       ct.POINTER(ObjectAttributes), ct.POINTER(IoStatus), wt.LPVOID,
                                       wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, wt.LPVOID, wt.DWORD)
    relative_rename = windows_function(NT, 'NtSetInformationFile', wt.LONG, wt.HANDLE, ct.POINTER(IoStatus),
                                       wt.LPVOID, wt.ULONG, wt.ULONG)


DEVICE_NAME = re.compile(r'(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³])', re.I)
WINDOWS_SENSITIVE = {
    'ntuser.dat', 'ntuser.dat.log1', 'ntuser.dat.log2', 'ntuser.ini', 'usrclass.dat',
    'protect', 'vault', 'credentials', 'cryptneturlcache', 'crypto', 'login data', 'local state',
    'logins.json', 'key4.db', 'cookies.sqlite', 'cookies', 'web data', 'user data', 'profiles',
}
WIN_BLOCKED_ATTRIBUTES = 0x400 | 0x1000 | 0x40000 | 0x400000  # Reparse, offline and recall.
WIN_READ = 0x80000000
WIN_WRITE = 0x40000000
WIN_DELETE = 0x10000
WIN_READ_CONTROL = 0x20000
WIN_WRITE_DAC = 0x40000
WIN_TRAVERSE = 0x20
WIN_LIST_DIRECTORY = 1
WIN_DIRECTORY_SHARE = 3  # Allow operations inside the directory while preventing it from being renamed.
DRIVE_FIXED = 3


def fixed_drives():
    mask = logical_drives()
    roots = (f'{letter}:\\' for bit, letter in enumerate('ABCDEFGHIJKLMNOPQRSTUVWXYZ') if mask & (1 << bit))
    return tuple(Path(root) for root in roots if drive_type(root) == DRIVE_FIXED)


def windows_component(name):
    if (not name or name.endswith(('.', ' ')) or DEVICE_NAME.fullmatch(name.split('.')[0].rstrip(' '))
            or any(char in '<>:"/\\|?*' or ord(char) < 32 for char in name)):
        raise bad('This Windows name cannot be used')


def windows_path(raw):
    if not isinstance(raw, str) or not re.match(r'^[a-z]:[\\/]', raw, re.I):
        raise bad('Use an absolute path on a local drive')
    for part in re.split(r'[\\/]', raw[3:]):
        if part:
            windows_component(part)
    return Path(raw)


def extended(path):
    return '\\\\?\\' + str(path)


def windows_info(handle):
    info = WindowsInfo()
    if not file_info(handle, ct.byref(info)):
        raise ct.WinError(ct.get_last_error())
    return info


def final_path(handle):
    name = ct.create_unicode_buffer(32768)
    size = final_name(handle, name, len(name), 0)
    if not 0 < size < len(name) or not name.value.startswith('\\\\?\\'):
        raise denied()
    return windows_path(name.value[4:])


def windows_open(path, access=0, share=1, create=False, folder=None, parent=None, security=None):
    if parent is None and path == path.parent:
        handle = create_file(extended(path), access | 0x80, share, None, 3,
                             0x02000000 | 0x00200000, None)
        if handle == wt.HANDLE(-1).value:
            raise ct.WinError(ct.get_last_error())
    else:
        name = path.name if parent is not None else '\\??\\' + str(path)
        windows_component(path.name)
        length = len(name.encode('utf-16-le'))
        item = UnicodeString(length, length + 2, name)
        attrs = ObjectAttributes(ct.sizeof(ObjectAttributes), parent, ct.pointer(item), 0x1040, security, None)
        result = wt.HANDLE()
        options = 0x20 | (1 if create and folder else 0x200000)  # Synchronous, directory creation or open reparse point.
        status = relative_create(ct.byref(result), access | 0x100080, ct.byref(attrs), ct.byref(IoStatus()),
                                 None, 0x80, share, 2 if create else 1, options, None, 0)
        if status < 0:
            raise ct.WinError(status_to_error(status))
        handle = result.value
    try:
        info = windows_info(handle)
        if info.attributes & WIN_BLOCKED_ATTRIBUTES:
            raise denied()
        is_folder = bool(info.attributes & 0x10)
        if folder is True and not is_folder:
            raise NotADirectoryError()
        if (folder is False and is_folder) or (not is_folder and info.links != 1):
            raise denied()
        resolved = final_path(handle)
        if resolved != path:
            raise denied()
        return handle, resolved
    except BaseException:
        close_handle(handle)
        raise


@contextmanager
def windows_directory(path, access=0, create=False, security=None):
    path = windows_path(str(path))
    if drive_type(path.anchor) != DRIVE_FIXED:
        raise denied()
    with ExitStack() as opened:
        parent, handle = Path(path.anchor), None
        for index, part in enumerate(path.parts):
            if index:
                parent /= part
            final = index == len(path.parts) - 1
            rights = WIN_TRAVERSE | (access if final else 0)
            try:
                handle, parent = windows_open(parent, rights, WIN_DIRECTORY_SHARE, folder=True, parent=handle)
            except PermissionError:
                if final or not index:
                    raise
                # Traverse privilege can reach an accessible descendant without opening this ancestor.
                # The next absolute NT open still rejects reparse traversal and checks its final path.
                handle = None
                continue
            except FileNotFoundError:
                if not create or not index:
                    raise
                try:
                    handle, parent = windows_open(parent, rights, WIN_DIRECTORY_SHARE, folder=True,
                                                  parent=handle, create=True, security=security if final else None)
                except FileExistsError:
                    handle, parent = windows_open(parent, rights, WIN_DIRECTORY_SHARE, folder=True, parent=handle)
            opened.callback(close_handle, handle)
        yield parent, handle


def windows_rename(handle, parent, name, replace=False):
    windows_component(name)
    encoded = name.encode('utf-16-le')
    buffer = ct.create_string_buffer(max(ct.sizeof(RenameInfo), RenameInfo.name.offset + len(encoded)))
    header = RenameInfo.from_buffer(buffer)
    header.replace, header.root, header.length = 3 if replace else 0, parent, len(encoded)
    ct.memmove(ct.addressof(buffer) + RenameInfo.name.offset, encoded, len(encoded))
    status = relative_rename(handle, ct.byref(IoStatus()), buffer, len(buffer), 65 if replace else 10)
    if status < 0:
        raise ct.WinError(status_to_error(status))


def windows_stat(attributes, size, timestamp):
    mode = stat.S_IFDIR if attributes & 0x10 else stat.S_IFREG
    return SimpleNamespace(st_mode=mode, st_size=size, st_mtime=timestamp / 10_000_000 - 11_644_473_600)


def windows_stat_handle(handle):
    info = windows_info(handle)
    timestamp = info.times[2]
    return windows_stat(info.attributes, (info.size[0] << 32) + info.size[1],
                        (timestamp.dwHighDateTime << 32) + timestamp.dwLowDateTime)


def windows_entries(handle):
    buffer = ct.create_string_buffer(65536)
    while directory_info(handle, 14, buffer, len(buffer)):  # FileFullDirectoryInfo
        offset = 0
        while True:
            row = DirectoryInfo.from_buffer(buffer, offset)
            name = ct.wstring_at(ct.addressof(buffer) + offset + DirectoryInfo.name.offset, row.name_bytes // 2)
            if name not in ('.', '..'):
                yield name, row.attributes, windows_stat(row.attributes, row.size, row.times[2])
            if not row.next:
                break
            offset += row.next
    error = ct.get_last_error()
    if error != 18:  # ERROR_NO_MORE_FILES
        raise ct.WinError(error)


class WindowsFiles(Files):
    def __init__(self, config, all_drives=None):
        super().__init__(config)
        self.all_drives = all_drives
        self.configured_roots = config.roots
        settings = Path(os.environ['APPDATA']) / 'PitoCORE' / 'core'
        override = os.environ.get('PITOCORE_CONFIG')
        self.private_paths = (self.private, settings)
        if local := os.environ.get('LOCALAPPDATA'):
            self.private_paths += (Path(local) / 'PitoCORE' / 'core', Path(local) / 'PitoCORE' / 'windows-setup')
        if override:
            self.private_paths += (Path(override).absolute(),)
        # A local config override can itself use a short name or a junction.
        for path in self.private_paths:
            with suppress(OSError, RuntimeError):
                self.private_paths += (path.resolve(strict=True),)
        roots = []
        for root in self.configured_roots:
            try:
                with windows_directory(root) as (canonical, _):
                    roots.append(canonical)
            except (ApiError, OSError):
                continue
        self._roots = tuple(dict.fromkeys(roots))

    @property
    def roots(self):
        if self.all_drives is not None and self.all_drives():
            return tuple(dict.fromkeys((*self._roots, *fixed_drives())))
        return self._roots

    def _hidden(self, path):
        return (any(part.casefold() == '$recycle.bin' or staging_name(part.casefold()) for part in path.parts)
                or any(path.is_relative_to(private_path) for private_path in self.private_paths))

    def _canonical(self, path, reveal):
        if self._hidden(path) or not any(path.parts[:len(root.parts)] == root.parts for root in self.roots):
            raise private()
        self._disclose(reveal, *path.parts)

    @staticmethod
    def _disclose(reveal, *parts):
        Files._disclose(reveal, *parts)
        if not reveal and any(windows_sensitive(part) for part in parts):
            raise ApiError(403, 'sensitive', 'This may hold passwords or keys. Confirm to open it.')

    def places(self):
        return [path for path in super().places() if not any(windows_sensitive(p) for p in Path(path).parts)]

    def _requested(self, raw, reveal):
        if isinstance(raw, str) and raw.startswith(('~/', '~\\')):
            raw = str(Path.home()) + raw[1:]
        path = windows_path(raw)
        self._inside(path)
        self._disclose(reveal, *path.parts)
        return path

    @contextmanager
    def _pinned(self, raw, reveal, access=0, share=1, folder=None):
        path = self._requested(raw, reveal)
        try:
            if path == path.parent:
                if folder is False:
                    raise denied()
                with windows_directory(path, access) as (parent, handle):
                    self._canonical(parent, reveal)
                    yield parent, handle
                return
            with windows_directory(path.parent) as (parent, parent_handle):
                handle, canonical = windows_open(parent / path.name, access, share, folder=folder, parent=parent_handle)
                try:
                    self._canonical(canonical, reveal)
                    yield canonical, handle
                finally:
                    close_handle(handle)
        except FileNotFoundError:
            raise missing('This file or folder does not exist') from None
        except NotADirectoryError:
            raise bad('This is not a folder') from None
        except OSError:
            raise denied() from None

    def resolve(self, raw, reveal=False):
        with self._pinned(raw, reveal) as (path, _):
            return path

    def _entry(self, path, info, link=False, sensitive=None, blocked=None):
        if sensitive is None:
            sensitive = any(windows_sensitive(p) or sensitive_name(p) for p in path.parts)
        return super()._entry(path, info, link, sensitive, blocked)

    def _entries(self, folder, reveal):
        with self._pinned(str(folder), reveal, WIN_LIST_DIRECTORY, folder=True) as (folder, handle):
            for name, attributes, info in windows_entries(handle):
                path = folder / name
                if self._hidden(path):
                    continue
                blocked, link = None, bool(attributes & 0x400)
                sensitive = any(windows_sensitive(p) or sensitive_name(p) for p in path.parts)
                try:
                    windows_component(name)
                    if attributes & WIN_BLOCKED_ATTRIBUTES:
                        blocked = 'denied'
                    elif sensitive and not reveal:
                        blocked = 'sensitive'
                except (ApiError, OSError):
                    blocked = 'denied'
                yield self._entry(path, info, link, sensitive, blocked)

    @contextmanager
    def download(self, raw, reveal):
        with self._pinned(raw, reveal, WIN_READ, folder=False) as (path, native):
            with self._stream(native, os.O_RDONLY, 'rb') as stream:
                yield path, stream, os.fstat(stream.fileno())

    def _is_folder(self, path):
        with self._pinned(str(path), False, folder=True):
            return True

    @staticmethod
    @contextmanager
    def _stream(native, flags, mode):
        # The descriptor owns a duplicate; the original stays with the path guard.
        duplicate = wt.HANDLE()
        current = KERNEL.GetCurrentProcess
        current.restype = wt.HANDLE
        process = current()
        dup = windows_function(KERNEL, 'DuplicateHandle', wt.BOOL, wt.HANDLE, wt.HANDLE,
                               wt.HANDLE, ct.POINTER(wt.HANDLE), wt.DWORD, wt.BOOL, wt.DWORD)
        if not dup(process, native, process, ct.byref(duplicate), 0, False, 2):
            raise ct.WinError(ct.get_last_error())
        try:
            fd = msvcrt.open_osfhandle(duplicate.value, flags | os.O_BINARY)
        except BaseException:
            close_handle(duplicate)
            raise
        with os.fdopen(fd, mode) as stream:
            yield stream

    def text(self, raw, reveal=False):
        with self.download(raw, reveal) as (path, stream, info):
            return self._text(path, info, stream.read(TEXT_LIMIT + 1))

    def chat_folder(self):
        folder = Path.home() / 'Downloads' / 'PitoCORE'
        self._inside(folder)
        for path in (folder.parent, folder):
            try:
                self.resolve(str(path))
            except ApiError as error:
                if error.status != 404:
                    raise
                self.mkdir(str(path.parent), path.name)
        return folder

    @contextmanager
    def target(self, raw, name, reveal):
        if raw is None:
            raise ApiError(409, 'unsupported', 'Pane uploads are unavailable on Windows')
        self._name(name, reveal)
        windows_component(name)
        with self._pinned(raw, reveal, WIN_TRAVERSE, WIN_DIRECTORY_SHARE, folder=True) as (folder, handle):
            self._inside(folder / name)
            yield folder, handle

    def mkdir(self, raw, name, reveal=False):
        with self.target(raw, name, reveal) as (folder, parent):
            path = folder / name
            try:
                handle, _ = windows_open(path, WIN_TRAVERSE, folder=True, parent=parent, create=True)
            except FileExistsError:
                raise ApiError(409, 'exists', 'Something with this name already exists') from None
            try:
                return self._entry(path, windows_stat_handle(handle))
            finally:
                close_handle(handle)

    def _protect(self, path):
        protected = (*self.roots, *self.configured_roots, *self.private_paths)
        if path == path.parent or any(root.is_relative_to(path) for root in protected):
            raise denied()

    def move(self, raw, destination, name, reveal=False):
        self._protect(self._requested(raw, reveal))
        with self.changes, self._pinned(raw, reveal, WIN_DELETE) as (path, handle):
            self._protect(path)
            info = windows_stat_handle(handle)
            with self.target(destination or str(path.parent), name or path.name, reveal) as (parent, target):
                self._canonical(path, reveal)
                result = parent / (name or path.name)
                self._inside(result)
                try:
                    windows_rename(handle, target, result.name)
                except FileExistsError:
                    raise ApiError(409, 'exists', 'Something with this name already exists') from None
                return self._entry(result, info)

    @contextmanager
    def _scratch(self, folder, parent):
        path = folder / f'.pitocore-{secrets.token_hex(16)}.part'
        handle, _ = windows_open(path, WIN_WRITE | WIN_DELETE, create=True, folder=False, parent=parent)
        published = [False]
        try:
            with self._stream(handle, os.O_WRONLY, 'wb') as stream:
                yield handle, published, stream
        finally:
            if not published[0]:
                delete = wt.BOOL(True)
                set_info(handle, 4, ct.byref(delete), ct.sizeof(delete))  # FileDispositionInfo
            close_handle(handle)

    @contextmanager
    def staging(self, raw, name, reveal):
        with self.target(raw, name, reveal) as (folder, parent), self._scratch(folder, parent) as staged:
            yield folder, parent, *staged

    def finish_upload(self, staged, name):
        folder, parent, handle, published, out = staged
        out.flush()
        info = os.fstat(out.fileno())
        stem, suffix = os.path.splitext(name)
        for number in range(1, 1000):
            candidate = name if number == 1 else f'{stem} ({number}){suffix}'
            path = folder / candidate
            self._inside(path)
            try:
                windows_rename(handle, parent, candidate)
            except FileExistsError:
                continue
            published[0] = True
            return self._entry(path, info)
        raise ApiError(409, 'exists', 'No free name was found')

    def save(self, raw, version, text, reveal=False):
        if not VERSION.fullmatch(version):
            raise bad('A complete text version is needed')
        try:
            if '\0' in text or len(text.encode('utf-8')) > TEXT_LIMIT:
                raise bad('Expected UTF-8 text within the editing limit')
        except UnicodeError:
            raise bad('Expected valid UTF-8 text') from None
        conflict = ApiError(409, 'version_changed', 'The text changed or cannot be saved in full')
        try:
            with self.changes, self._pinned(raw, reveal, WIN_READ, share=5, folder=False) as (path, handle):
                with self._stream(handle, os.O_RDONLY, 'rb') as source:
                    data = source.read(TEXT_LIMIT + 1)
                    info = os.fstat(source.fileno())
                if len(data) > TEXT_LIMIT or hashlib.sha256(data).hexdigest() != version:
                    raise conflict
                data = keep_endings(self._text(path, info, data)['text'], text).encode('utf-8')
                if len(data) > TEXT_LIMIT:
                    raise ApiError(413, 'too_large', 'This text is larger than the editing limit')
                self._protect(path)
                with self.target(str(path.parent), path.name, reveal) as (_, parent), self._scratch(
                        path.parent, parent) as (temp, published, output):
                    output.write(data)
                    output.flush()
                    os.fsync(output.fileno())
                    with self._pinned(raw, reveal, share=5, folder=False) as (_, current):
                        before, after = windows_info(handle), windows_info(current)
                        if before.volume != after.volume or list(before.index) != list(after.index):
                            raise conflict
                        windows_rename(temp, parent, path.name, replace=True)
                    published[0] = True
                    return self._text(path, os.fstat(output.fileno()), data)
        except ApiError as error:
            if error.status == 404:
                raise conflict from None
            raise

    def trash(self, raw, reveal=False):
        raise ApiError(409, 'unsupported', 'Verified recycling is unavailable on Windows')


def windows_sensitive(name):
    name = COLLISION_SUFFIX.sub('', name.lower())
    return name in WINDOWS_SENSITIVE or name.startswith(('ntuser.dat.', 'usrclass.dat.'))
