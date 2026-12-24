"""SQLite: paired devices, pairing requests and the audit log. Shared by the service and the command line."""
import json
import os
import secrets
import sqlite3
import stat
import sys
import threading
import time
from contextlib import contextmanager, suppress


def private_file(path, create=False):
    if create:
        try:
            fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            pass
        else:
            os.close(fd)
    # Opening and closing an existing SQLite file here can drop this process's locks.
    info = path.lstat()
    if info.st_uid != os.getuid() or not stat.S_ISREG(info.st_mode):
        raise ValueError('The database files must be regular files owned by the current user')
    if stat.S_IMODE(info.st_mode) != 0o600:
        path.chmod(0o600)


@contextmanager
def windows_private_folder(folder, names=()):
    import ctypes as ct
    from ctypes import wintypes as wt

    from .errors import ApiError
    from .files import (KERNEL, WIN_LIST_DIRECTORY, WIN_READ_CONTROL, WIN_WRITE_DAC,
                        close_handle, windows_directory, windows_entries, windows_function, windows_open)

    dll = ct.WinDLL('advapi32', use_last_error=True)

    def fn(name, result, *args):
        return windows_function(dll, name, result, *args)

    current = windows_function(KERNEL, 'GetCurrentProcess', wt.HANDLE)
    free = windows_function(KERNEL, 'LocalFree', wt.HLOCAL, wt.HLOCAL)
    ptr = ct.POINTER(ct.c_void_p)
    error = 'Could not protect the Windows core folder and its files'
    rights = WIN_READ_CONTROL | WIN_WRITE_DAC

    def sid_text(sid):
        value = wt.LPWSTR()
        convert = fn('ConvertSidToStringSidW', wt.BOOL, ct.c_void_p, ct.POINTER(wt.LPWSTR))
        if not convert(sid, ct.byref(value)):
            raise ValueError(error)
        try:
            return value.value
        finally:
            free(ct.cast(value, ct.c_void_p))

    def current_user():
        token = wt.HANDLE()
        open_token = fn('OpenProcessToken', wt.BOOL, wt.HANDLE, wt.DWORD, ct.POINTER(wt.HANDLE))
        token_info = fn('GetTokenInformation', wt.BOOL, wt.HANDLE, wt.DWORD, wt.LPVOID, wt.DWORD,
                        ct.POINTER(wt.DWORD))
        if not open_token(current(), 8, ct.byref(token)):
            raise ValueError(error)
        try:
            size = wt.DWORD()
            token_info(token, 1, None, 0, ct.byref(size))
            data = ct.create_string_buffer(size.value)
            if not token_info(token, 1, data, len(data), ct.byref(size)):
                raise ValueError(error)
            return sid_text(ct.c_void_p.from_buffer(data).value)
        finally:
            close_handle(token)

    user = current_user()
    make_sd = fn('ConvertStringSecurityDescriptorToSecurityDescriptorW', wt.BOOL, wt.LPCWSTR, wt.DWORD, ptr,
                 wt.LPVOID)
    get_dacl = fn('GetSecurityDescriptorDacl', wt.BOOL, wt.LPVOID, ct.POINTER(wt.BOOL), ptr, ct.POINTER(wt.BOOL))
    get_info = fn('GetSecurityInfo', wt.DWORD, wt.HANDLE, wt.DWORD, wt.DWORD, ptr, ptr, ptr, ptr, ptr)
    get_control = fn('GetSecurityDescriptorControl', wt.BOOL, wt.LPVOID, ct.POINTER(wt.WORD), ct.POINTER(wt.DWORD))
    set_info = fn('SetSecurityInfo', wt.DWORD, wt.HANDLE, wt.DWORD, wt.DWORD, wt.LPVOID, wt.LPVOID, wt.LPVOID, wt.LPVOID)

    @contextmanager
    def descriptor(inherit):
        text = f'O:{user}D:P' + ''.join(f'(A;{inherit};FA;;;{sid})' for sid in (user, 'SY', 'BA'))
        sd, acl = ct.c_void_p(), ct.c_void_p()
        if not make_sd(text, 1, ct.byref(sd), None):
            raise ValueError(error)
        try:
            present, defaulted = wt.BOOL(), wt.BOOL()
            if not get_dacl(sd, ct.byref(present), ct.byref(acl), ct.byref(defaulted)) or not present or not acl:
                raise ValueError(error)
            yield sd, acl
        finally:
            free(sd)

    get_ace = fn('GetAce', wt.BOOL, wt.LPVOID, wt.DWORD, ptr)

    def entries(pointer):
        count = ct.c_ushort.from_address(pointer.value + 4).value
        rows = []
        for index in range(count):
            ace = ct.c_void_p()
            if not get_ace(pointer, index, ct.byref(ace)):
                raise ValueError(error)
            data = bytearray(ct.string_at(ace, ct.c_ushort.from_address(ace.value + 2).value))
            data[1] &= ~0x10  # INHERITED_ACE does not change the rights.
            rows.append(bytes(data))
        return sorted(rows)

    def protected(handle, expected, allow_inherited=False):
        owner, acl, sd = ct.c_void_p(), ct.c_void_p(), ct.c_void_p()
        try:
            if get_info(handle, 1, 5, ct.byref(owner), None, ct.byref(acl), None, ct.byref(sd)):
                raise ValueError(error)
            if not owner or sid_text(owner) != user:
                raise ValueError('The Windows core folder and its files must belong to the signed-in user')
            flags, revision = wt.WORD(), wt.DWORD()
            if not get_control(sd, ct.byref(flags), ct.byref(revision)):
                raise ValueError(error)
            return bool(acl and (allow_inherited or flags.value & 0x1000) and entries(acl) == entries(expected))
        finally:
            if sd:
                free(sd)

    def protect(handle, acl):
        if set_info(handle, 1, 0x80000004, None, None, acl, None):
            raise ValueError(error)

    if not folder.name:
        raise ValueError('Use a dedicated Windows core folder')
    try:
        with descriptor('OICI') as (sd, directory_acl), descriptor('') as (_, file_acl):
            with windows_directory(folder, rights | WIN_LIST_DIRECTORY, create=True, security=sd) as (path, handle):
                repair_folder = not protected(handle, directory_acl)
                if repair_folder and any(name.lower() not in names for name, _, _ in windows_entries(handle)):
                    raise ValueError('Use a dedicated Windows core folder with only PitoCORE files')
                for name in names:
                    with suppress(FileNotFoundError):
                        child, _ = windows_open(path / name, rights, share=7, folder=False, parent=handle)
                        try:
                            if not protected(child, file_acl, allow_inherited=True):
                                protect(child, file_acl)
                        finally:
                            close_handle(child)
                if repair_folder:
                    protect(handle, directory_acl)
                yield path
    except (OSError, ApiError) as error:
        raise ValueError('The Windows data folder or database cannot be opened safely') from error


def windows_database(folder, name):
    names = tuple(db + suffix for db in ('pitocore.db', 'history.db', name)
                  for suffix in ('', '-journal', '-wal', '-shm'))
    with windows_private_folder(folder, tuple(dict.fromkeys(names))) as path:
        db = sqlite3.connect(path / name, check_same_thread=False, timeout=5)
        try:
            db.execute('PRAGMA journal_mode=WAL')
        except BaseException:
            db.close()
            raise
        return db


def database(folder, name):
    if sys.platform == 'win32':
        return windows_database(folder, name)
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = folder / name
    if os.name == 'posix':
        info = folder.stat()
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError('The data folder must belong to the current user and have mode 0700')
        # SQLite's Unix VFS gives new journals, WAL and SHM the database's permissions.
        private_file(path, create=True)
        for suffix in ('-journal', '-wal', '-shm'):
            with suppress(FileNotFoundError):
                private_file(path.with_name(path.name + suffix))
    db = sqlite3.connect(path, check_same_thread=False, timeout=5)
    db.execute('PRAGMA journal_mode=WAL')
    return db


class State:
    def __init__(self, folder, clock=time.time):
        self.folder, self.clock = folder, clock
        self.on_revoke = None
        self.lock = threading.RLock()
        self.db = database(folder, 'pitocore.db')
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL,
                unlock_key TEXT NOT NULL, permissions TEXT NOT NULL, created REAL NOT NULL, seen REAL);
            CREATE TABLE IF NOT EXISTS pairings (secret_hash TEXT PRIMARY KEY, expires REAL NOT NULL,
                permissions TEXT NOT NULL, status TEXT NOT NULL, name TEXT, public_key TEXT, unlock_key TEXT,
                code TEXT, device_id TEXT);
            CREATE TABLE IF NOT EXISTS audit (id INTEGER PRIMARY KEY, ts REAL NOT NULL, device_id TEXT,
                device TEXT, action TEXT NOT NULL, target TEXT, result TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS agent_sessions (
                agent TEXT NOT NULL, id TEXT NOT NULL, folder TEXT, transcript TEXT,
                state TEXT NOT NULL, since REAL NOT NULL, updated REAL NOT NULL,
                server INTEGER NOT NULL, pane TEXT NOT NULL, pid INTEGER NOT NULL,
                PRIMARY KEY (agent,id)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS agent_sessions_pane ON agent_sessions(server,pane,pid,updated DESC);
            CREATE INDEX IF NOT EXISTS agent_sessions_recent ON agent_sessions(updated DESC);
        ''')
        with self.lock, self.db:
            self.db.execute('INSERT OR IGNORE INTO meta VALUES (?,?)', ('machine_id', secrets.token_hex(16)))
        self.machine_id = self.one('SELECT value FROM meta WHERE key=?', 'machine_id')['value']

    def close(self):
        with self.lock:
            self.db.close()

    def one(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchone()

    def all(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchall()

    def run(self, sql, *args):
        with self.lock, self.db:
            return self.db.execute(sql, args).rowcount

    # Pairing: open -> claimed -> approved | rejected. A code can be claimed once.
    def open_pairing(self, secret_hash, permissions, ttl):
        with self.lock, self.db:
            now = self.clock()
            self.db.execute('DELETE FROM pairings WHERE expires <= ?', (now,))
            self.db.execute('INSERT INTO pairings(secret_hash,expires,permissions,status) VALUES (?,?,?,?)',
                            (secret_hash, now + ttl, json.dumps(permissions), 'open'))

    def pairing(self, secret_hash):
        return self.one('SELECT * FROM pairings WHERE secret_hash=? AND expires>?', secret_hash, self.clock())

    def claim_pairing(self, secret_hash, name, public_key, unlock_key, code):
        with self.lock, self.db:
            changed = self.db.execute("UPDATE pairings SET status='claimed',name=?,public_key=?,unlock_key=?,code=? "
                                      "WHERE secret_hash=? AND status='open' AND expires>?",
                                      (name, public_key, unlock_key, code, secret_hash, self.clock())).rowcount
            if changed:
                self._audit({'id': None, 'name': name}, 'device.pair', name, 'claimed')
            return bool(changed)

    def approve_pairing(self, secret_hash):
        with self.lock, self.db:
            self.db.execute('BEGIN IMMEDIATE')
            row = self.pairing(secret_hash)
            if not row or row['status'] != 'claimed':
                raise ValueError('This pairing has expired or was not claimed')
            device_id = secrets.token_hex(12)
            self.db.execute('INSERT INTO devices VALUES (?,?,?,?,?,?,NULL)', (
                device_id, row['name'], row['public_key'], row['unlock_key'], row['permissions'], self.clock()))
            self.db.execute("UPDATE pairings SET status='approved',device_id=?,public_key=NULL,unlock_key=NULL "
                            "WHERE secret_hash=?",
                            (device_id, secret_hash))
            self._audit({'id': device_id, 'name': row['name']}, 'device.pair', row['name'], 'approved')
        return device_id

    def close_pairing(self, secret_hash):
        with self.lock, self.db:
            self.db.execute('BEGIN IMMEDIATE')
            row = self.pairing(secret_hash)
            if row and row['status'] in ('open', 'claimed'):
                self.db.execute("UPDATE pairings SET status='rejected',public_key=NULL,unlock_key=NULL "
                                "WHERE secret_hash=?", (secret_hash,))
                device = {'id': None, 'name': row['name']} if row['name'] else None
                self._audit(device, 'device.pair', row['name'], 'rejected')

    def device(self, device_id):
        row = self.one('SELECT * FROM devices WHERE id=?', device_id)
        return dict(row, permissions=json.loads(row['permissions'])) if row else None

    def devices(self):
        return [dict(r, permissions=json.loads(r['permissions'])) for r in self.all('SELECT * FROM devices ORDER BY created')]

    def revoke(self, device_id):
        with self.lock, self.db:
            self.db.execute('BEGIN IMMEDIATE')
            device = self.device(device_id)
            if not device:
                return False
            self.db.execute('DELETE FROM devices WHERE id=?', (device_id,))
            self._audit(device, 'device.revoke', device['name'], 'ok')
        notify = self.on_revoke
        if notify is not None:
            notify()
        return True

    def seen(self, device_id):
        return self.run('UPDATE devices SET seen=? WHERE id=?', self.clock(), device_id) == 1

    def audit(self, device, action, target, result):
        with self.lock, self.db:
            self._audit(device, action, target, result)

    def _audit(self, device, action, target, result):
        self.db.execute('INSERT INTO audit(ts,device_id,device,action,target,result) VALUES (?,?,?,?,?,?)',
                        (self.clock(), device and device['id'], device['name'] if device else 'server',
                         action, target, result))
        self.db.execute('DELETE FROM audit WHERE id <= (SELECT max(id) FROM audit) - 5000')

    def audits(self, limit):
        return [dict(r) for r in self.all('SELECT ts,device_id,device,action,target,result FROM audit '
                                         'ORDER BY id DESC LIMIT ?', limit)]
