"""Only receipts issued here can qualify a file in the shared desktop trash."""
import logging
import os
import sqlite3
import stat
from contextlib import suppress
from pathlib import Path

from .files import directory
from .trash import mount_id, rename_new

MONTH = 30 * 86400


def identity(item):
    return item.st_dev, item.st_ino, item.st_ctime_ns


def regular(item):
    return stat.S_ISREG(item.st_mode) and item.st_nlink == 1


def entry(fd, name):
    return os.stat(name, dir_fd=fd, follow_symlinks=False)


def remove(fd, name, expected):
    # Pin the checked inode. Move first, so a concurrent restore/replacement
    # cannot redirect the unlink at the public name.
    handle = os.open(name, os.O_PATH | os.O_NOFOLLOW, dir_fd=fd)
    scratch = '.pitocore-' + os.urandom(16).hex()
    try:
        if identity(os.fstat(handle)) != identity(expected):
            raise OSError('Trash entry changed')
        os.mkdir(scratch, 0o700, dir_fd=fd)
        try:
            box = os.open(scratch, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            try:
                rename_new(fd, name, box, 'item')
                moved = entry(box, 'item')
                if not os.path.samestat(moved, expected) or not regular(moved):
                    rename_new(box, 'item', fd, name)
                    raise OSError('Trash entry replaced')
                os.unlink('item', dir_fd=box)
            finally:
                os.close(box)
        finally:
            with suppress(OSError):
                os.rmdir(scratch, dir_fd=fd)
    finally:
        os.close(handle)


class Trash:
    def __init__(self, state, files, store):
        self.state, self.files, self.store = state, files, store
        state.run('''CREATE TABLE IF NOT EXISTS remedy_trash (
            folder TEXT, name TEXT, device INTEGER, inode INTEGER, changed INTEGER,
            receipt INTEGER, written INTEGER, discarded REAL, PRIMARY KEY(folder,name))''')
        files.record_trash = self.record

    def record(self, original, path, trash, name, files, info, receipt):
        try:
            if not regular(original):
                return
            if self.store and path.is_relative_to(self.store.resolve()):
                return
            for row in self.state.all("SELECT location FROM backup_repositories WHERE kind='folder'"):
                if path.is_relative_to(Path(row[0]).resolve()):
                    return
            item = entry(files, name)
            if not regular(item) or not os.path.samestat(item, original):
                return
            if identity(entry(info, name + '.trashinfo')) != identity(receipt):
                return
            self.state.run('INSERT OR REPLACE INTO remedy_trash VALUES (?,?,?,?,?,?,?,?)',
                           str(trash), name, *identity(item), receipt.st_ino, receipt.st_ctime_ns, self.state.clock())
        except (OSError, ValueError, RuntimeError, sqlite3.Error):
            # The move already succeeded. A missing receipt simply excludes the file.
            logging.getLogger(__name__).warning('Could not record trash receipt')

    def scan(self, mount=None, clean=False):
        count = size = 0
        cutoff = self.state.clock() - MONTH
        with self.files.changes:
            for row in self.state.all('SELECT * FROM remedy_trash WHERE discarded<?', cutoff):
                folder, name, dev, ino, changed, meta, written, _ = row
                if not name or name in ('.', '..') or '/' in name or not Path(folder).is_absolute():
                    continue
                try:
                    with directory(Path(folder) / 'files') as files, directory(Path(folder) / 'info') as info:
                        if mount is not None and (mount_id(files) != mount or mount_id(info) != mount):
                            continue
                        if any(os.fstat(fd).st_uid != os.getuid() or os.fstat(fd).st_mode & 0o077
                               for fd in (files, info)):
                            continue
                        item, receipt = entry(files, name), entry(info, name + '.trashinfo')
                        if (not regular(item) or not regular(receipt) or identity(item) != (dev, ino, changed)
                                or identity(receipt) != (dev, meta, written)):
                            continue
                        if clean and mount is not None:
                            remove(files, name, item)
                            remove(info, name + '.trashinfo', receipt)
                            self.state.run('DELETE FROM remedy_trash WHERE folder=? AND name=?', folder, name)
                        size += item.st_size
                        count += 1
                except OSError:
                    continue
        return dict(count=count, bytes=size)
