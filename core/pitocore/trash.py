"""Descriptor-relative moves and freedesktop trash on Linux."""
import ctypes
import errno
import os
import re
from contextlib import contextmanager, suppress
from datetime import datetime
from pathlib import Path
from urllib.parse import quote_from_bytes

from .errors import ApiError
from .files import directory

_renameat2 = getattr(ctypes.CDLL(None, use_errno=True), 'renameat2', None) if os.name == 'posix' else None
if _renameat2 is not None:
    _renameat2.argtypes = ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint


def rename_new(src, old, dst, new):
    if os.name == 'nt':
        os.rename(old, new)
    elif _renameat2 is None:
        raise OSError(errno.ENOSYS, 'Non-replacing rename is unavailable')
    elif _renameat2(src, os.fsencode(old), dst, os.fsencode(new), 1):  # RENAME_NOREPLACE
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def mount_id(fd):
    with open(f'/proc/self/fdinfo/{fd}', encoding='ascii') as info:
        for line in info:
            if line.startswith('mnt_id:'):
                return int(line.split()[1])
    raise OSError('Mount ID is unavailable')


def mount_root(mount):
    with open('/proc/self/mountinfo', 'rb') as mounts:
        for line in mounts:
            fields = line.split()
            if int(fields[0]) == mount:
                raw = re.sub(rb'\\([0-7]{3})', lambda match: bytes([int(match[1], 8)]), fields[4])
                return Path(os.fsdecode(raw))
    raise OSError('Mount root is unavailable')


@contextmanager
def private_folder(fd, name):
    with suppress(FileExistsError):
        os.mkdir(name, mode=0o700, dir_fd=fd)
    child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
    try:
        info = os.fstat(child)
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise OSError('Unsafe trash directory')
        yield child
    finally:
        os.close(child)


def closest_mount(path):
    for candidate in (path, *path.parents):
        try:
            with directory(candidate) as fd:
                return mount_id(fd)
        except FileNotFoundError:
            continue
    raise OSError('Home trash mount is unavailable')


def discard(path, parent, name, home, record=None):
    mount = mount_id(parent)
    if closest_mount(home.parent) == mount:
        base, folder, original, create = home.parent, home.name, path, 1
    else:
        base = mount_root(mount)
        if not path.is_relative_to(base):
            raise OSError('Original path is outside its mount root')
        folder, original, create = f'.Trash-{os.getuid()}', path.relative_to(base), None
    trash = base / folder
    if path.is_relative_to(trash) or trash.is_relative_to(path):
        raise OSError('Cannot move the trash or its contents into itself')
    with directory(base, create) as base_fd, private_folder(base_fd, folder) as trash_fd:
        with private_folder(trash_fd, 'files') as files, private_folder(trash_fd, 'info') as info:
            if any(mount_id(fd) != mount for fd in (base_fd, trash_fd, files, info)):
                raise OSError('Trash is on another mount')
            dest, receipt = move_to_trash(parent, name, original, files, info)
            if record is not None:
                record(path, trash, dest, files, info, receipt)


def move_to_trash(parent, name, original, files, info):
    link = quote_from_bytes(os.fsencode(original), safe='/')
    date = datetime.now().strftime('%Y-%m-%dT%H:%M:%S')
    for index in range(1000):
        dest = name if index == 0 and len(os.fsencode(name)) <= 245 else f'pitocore-{os.urandom(12).hex()}'
        metadata = dest + '.trashinfo'
        try:
            out = os.open(metadata, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=info)
        except FileExistsError:
            continue
        moved = False
        try:
            with os.fdopen(out, 'w', encoding='ascii', newline='\n') as stream:
                stream.write(f'[Trash Info]\nPath={link}\nDeletionDate={date}\n')
                stream.flush()
                os.fsync(stream.fileno())
                receipt = os.fstat(stream.fileno())
            rename_new(parent, name, files, dest)
            moved = True
            return dest, receipt
        except FileExistsError:
            continue
        finally:
            if not moved:
                os.unlink(metadata, dir_fd=info)
    raise ApiError(409, 'exists', 'No free name was found in the trash')
