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

from . import group
from .auth import digest, key_id, load_key
from .errors import ApiError
from .windows_folder import windows_private_folder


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
            CREATE TABLE IF NOT EXISTS revoked_keys (key TEXT PRIMARY KEY, device_id TEXT, name TEXT);
            CREATE TABLE IF NOT EXISTS group_statements (
                id INTEGER PRIMARY KEY, fingerprint TEXT NOT NULL UNIQUE, body TEXT NOT NULL,
                signer TEXT NOT NULL, signature TEXT NOT NULL, expires INTEGER
            );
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

    def all_drives(self):
        row = self.one("SELECT value FROM meta WHERE key='windows_all_drives'")
        return row is not None and row['value'] == '1'

    def set_all_drives(self, enabled):
        self.run("INSERT OR REPLACE INTO meta VALUES ('windows_all_drives',?)", '1' if enabled else '0')

    def one(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchone()

    def all(self, sql, *args):
        with self.lock:
            return self.db.execute(sql, args).fetchall()

    def run(self, sql, *args):
        with self.lock, self.db:
            return self.db.execute(sql, args).rowcount

    @contextmanager
    def write(self):
        with self.lock, self.db:
            self.db.execute('BEGIN IMMEDIATE')
            yield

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
        with self.write():
            self._require_unrevoked(key_id(load_key(key)) for key in (public_key, unlock_key))
            changed = self.db.execute("UPDATE pairings SET status='claimed',name=?,public_key=?,unlock_key=?,code=? "
                                      "WHERE secret_hash=? AND status='open' AND expires>?",
                                      (name, public_key, unlock_key, code, secret_hash, self.clock())).rowcount
            if changed:
                self._audit({'id': None, 'name': name}, 'device.pair', name, 'claimed')
            return bool(changed)

    def approve_pairing(self, secret_hash):
        with self.write():
            row = self.pairing(secret_hash)
            if not row or row['status'] != 'claimed':
                raise ValueError('This pairing has expired or was not claimed')
            self._require_unrevoked(key_id(load_key(row[field])) for field in ('public_key', 'unlock_key'))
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

    def revoke(self, device_id, actor=None):
        with self.write():
            if actor is not None:
                self._require_current(actor, 'terminal')
            device = self.device(device_id)
            if not device:
                return False
            self._remove_keys(self._device_keys(device), self._keyed_devices())
            self._audit(actor or device, 'device.revoke', device['name'], 'ok')
        self.access_changed()
        return True

    def allow(self, device_id, permissions):
        with self.write():
            device = self.device(device_id)
            if not device:
                return False
            self.db.execute('UPDATE devices SET permissions=? WHERE id=?', (json.dumps(permissions), device_id))
            self._audit(device, 'device.permissions', ','.join(permissions), 'ok')
        self.access_changed()
        return True

    def access_changed(self):
        notify = self.on_revoke
        if notify is not None:
            notify()

    def seen(self, device):
        return self.run('UPDATE devices SET seen=? WHERE id=? AND public_key=? AND unlock_key=?',
                        self.clock(), device['id'], device['public_key'], device['unlock_key']) == 1

    def _require_current(self, device, permission=None):
        current = self.device(device['id'])
        if not current or any(current[key] != device[key] for key in ('public_key', 'unlock_key')):
            raise ApiError(401, 'signed_out', 'Sign in again')
        if permission and permission not in current['permissions']:
            raise ApiError(403, 'not_permitted', 'This device does not have that permission')

    def rekey(self, device, public_key, unlock_key):
        with self.write():
            self._require_current(device)
            self._require_unrevoked(key_id(load_key(key)) for key in (public_key, unlock_key))
            if (public_key, unlock_key) == (device['public_key'], device['unlock_key']):
                return False
            self.db.execute('UPDATE devices SET public_key=?,unlock_key=? WHERE id=?',
                            (public_key, unlock_key, device['id']))
        self.access_changed()
        return True

    @staticmethod
    def _device_keys(device):
        return tuple(key_id(load_key(device[key])) for key in ('public_key', 'unlock_key'))

    def _keyed_devices(self):
        return [(device, self._device_keys(device)) for device in self.devices()]

    def _has_revoked_key(self, keys):
        return any(self.one('SELECT 1 FROM revoked_keys WHERE key=?', key) for key in keys)

    def _require_unrevoked(self, keys):
        if self._has_revoked_key(keys):
            raise ApiError(403, 'revoked_key', 'A device key has been revoked')

    def _remove_keys(self, keys, devices):
        marked = dict.fromkeys(keys)
        removed = set()
        # Old pairings could share keys. Follow both keys of each removed device.
        while True:
            affected = [(device, pair) for device, pair in devices
                        if device['id'] not in removed and any(key in marked for key in pair)]
            if not affected:
                break
            for device, pair in affected:
                removed.add(device['id'])
                for key in pair:
                    if marked.get(key) is None:
                        marked[key] = device
        self.db.executemany('INSERT OR IGNORE INTO revoked_keys VALUES (?,?,?)', (
            (key, device and device['id'], device and device['name']) for key, device in marked.items()))
        self.db.executemany('DELETE FROM devices WHERE id=?', ((id_,) for id_ in removed))
        return bool(removed)

    def _admit_devices(self, entries, devices, signer, now):
        known = {key for _, pair in devices for key in pair}
        ids = {device['id'] for device, _ in devices}
        additions = []
        for entry, keys in entries:
            if known.intersection(keys):
                continue
            id_ = digest(entry['public_key'])[:24]
            if id_ in ids:
                raise ApiError(409, 'device_conflict', 'The device id is already in use')
            ids.add(id_)
            additions.append((id_, entry['name'], entry['public_key'], entry['unlock_key'],
                              json.dumps(signer['permissions']), now))
        self.db.executemany('INSERT INTO devices VALUES (?,?,?,?,?,?,NULL)', additions)

    def group(self):
        with self.lock, self.db:
            self.db.execute('BEGIN')
            statements = self.all('SELECT body,signer,signature FROM group_statements '
                                  'WHERE expires IS NULL OR expires>? ORDER BY id', self.clock())
            return {'statements': [dict(row) for row in statements], 'devices': self.devices()}

    def apply_statement(self, envelope):
        signer, kind, denied, removed = None, None, None, False
        with self.write():
            try:
                public = group.key(envelope.get('signer'))
                identity = key_id(public)
                devices = self._keyed_devices()
                matching = [device for device, (_, unlock) in devices if unlock == identity]
                revoked = self.one('SELECT device_id AS id,name FROM revoked_keys WHERE key=?', identity)
                signer = next((device for device in matching if 'terminal' in device['permissions']), None)
                if revoked or signer is None:
                    signer = (revoked if revoked and revoked['id'] else None) or (matching[0] if matching else None)
                    raise ApiError(403, 'not_permitted', 'The signer must have terminal access on this core')
                now = self.clock()
                data = group.statement(envelope, public, now)
                kind = data['type']
                fingerprint = digest(identity + '\n' + envelope['body'])
                if kind == 'admit':
                    keyed = [(entry, self._device_keys(entry)) for entry in data['devices']]
                    eligible = [(entry, keys) for entry, keys in keyed if not self._has_revoked_key(keys)]
                    if not eligible:
                        raise ApiError(403, 'revoked_key', 'Every listed device has a revoked key')
                if not self.one('SELECT 1 FROM group_statements WHERE fingerprint=?', fingerprint):
                    if kind == 'admit':
                        self._admit_devices(eligible, devices, signer, now)
                    elif kind == 'revoke':
                        removed = self._remove_keys((key_id(load_key(key)) for key in data['public_keys']), devices)
                    self.db.execute('INSERT INTO group_statements(fingerprint,body,signer,signature,expires) '
                                    'VALUES (?,?,?,?,?)', (fingerprint, envelope['body'], envelope['signer'],
                                                           envelope['signature'], data.get('expires')))
                    self.db.execute('DELETE FROM group_statements WHERE id IN (SELECT id FROM group_statements '
                                    'ORDER BY (expires IS NULL OR expires>?) DESC,id DESC LIMIT -1 OFFSET ?)',
                                    (now, group.STATEMENT_LIMIT))
            except ApiError as error:
                # Validation and conflicts are checked before the first mutation.
                denied = error
            self._audit(signer, 'group.statement', kind, denied.code if denied else 'ok')
        if denied:
            raise denied
        if removed:
            self.access_changed()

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
