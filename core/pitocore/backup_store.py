"""A private restic REST v2 store, with expiring retention for deleted blobs."""
import asyncio
import base64
import binascii
import errno
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import stat
import time
from collections import Counter
from contextlib import contextmanager, suppress
from datetime import date, datetime, timezone
from pathlib import Path
from threading import RLock

from aiohttp import web

from .errors import ApiError, bad, missing
from .files import CHUNK, disk_context, disk_work

CLIENT = r'[a-f0-9]{32}'
NAME = r'[a-f0-9]{64}'
KINDS = ('data', 'keys', 'locks', 'snapshots', 'index')
KIND = '|'.join(KINDS)
V2 = 'application/vnd.x.restic.rest.v2'
BLOB_LIMIT = 128 * 1024 * 1024
CONFIG_LIMIT = 1024 * 1024
RETAIN_DAYS = 30
DAY = 86400
HELD = NAME + r'-[0-9]{1,17}-' + CLIENT
MARKER = '.pitocore-backup-store'
CHALLENGE = {'WWW-Authenticate': 'Basic realm="PitoCORE backup store"'}


def unsafe():
    return ApiError(503, 'backup_store_path', 'The backup store folder cannot be used safely')


def full():
    return ApiError(507, 'backup_store_full', 'The backup store has insufficient free space')


def check(path, test):
    info = path.lstat()
    if (not test(info.st_mode) or getattr(info, 'st_reparse_tag', 0)
            or getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
        raise unsafe()
    if stat.S_ISREG(info.st_mode) and info.st_nlink != 1:
        raise unsafe()
    return info


def directory(path, create=False):
    if create:
        with suppress(FileExistsError):
            path.mkdir(mode=0o700)
    check(path, stat.S_ISDIR)
    return path


def overlapping(a, b):
    return a.is_relative_to(b) or b.is_relative_to(a)


def basic(request):
    headers = request.headers.getall('Authorization', [])
    if len(headers) == 1:
        scheme, _, encoded = headers[0].partition(' ')
        if scheme.lower() == 'basic' and len(encoded) <= 128:
            try:
                client, sep, secret = base64.b64decode(encoded, validate=True).decode('ascii').partition(':')
                if sep and re.fullmatch(CLIENT, client) and re.fullmatch(r'[A-Za-z0-9_-]{43}', secret):
                    return client, secret
            except (ValueError, binascii.Error):
                pass
    return '', ''


class BackupStore:
    def __init__(self, config, state):
        self.folder, self.state = config.backup_store, state
        self.minimum = config.backup_store_min_free_gb * 1024 ** 3
        self.protected = (config.data_dir, *config.backup_folders)
        if os.name == 'posix':
            self.protected += (Path('/var/lib/docker'), Path('/var/lib/containers'), Path('/var/lib/postgresql'),
                               Path('/var/lib/mysql'), Path.home().resolve() / '.local/share/docker')
        self.lock = RLock()
        self.reserved = 0
        self.active = Counter()
        self.failure_budget, self.failure_at, self.delayed = 16, time.monotonic(), 0
        if self.folder is not None:
            state.run('CREATE TABLE IF NOT EXISTS backup_store_clients (id TEXT PRIMARY KEY, name TEXT NOT NULL, '
                      'secret_hash TEXT, last_contact REAL)')

    def require_enabled(self):
        if self.folder is None:
            raise missing('The backup store is disabled')

    def root(self, initialize=False):
        self.require_enabled()
        folder = self.folder
        try:
            protected = [*self.protected, *(Path(row['location']) for row in self.state.all(
                "SELECT location FROM backup_repositories WHERE kind='folder'"))]
            if (folder == folder.parent or not folder.is_absolute() or '..' in folder.parts
                    or any(overlapping(folder, p.resolve()) for p in protected)):
                raise unsafe()
            for parent in reversed(folder.parents):
                directory(parent)
            directory(folder, create=initialize)
            marker = folder / MARKER
            if initialize and not marker.exists():
                if any(folder.iterdir()):
                    raise unsafe()
                with marker.open('xb'):
                    pass
            check(marker, stat.S_ISREG)
        except (OSError, ValueError):
            raise unsafe() from None
        return folder

    def repo(self, client):
        return directory(self.root() / client)

    def create_repo(self, client):
        with self.lock:
            root = self.root()
            self.require_client(client)
            if shutil.disk_usage(root).free - self.reserved < self.minimum:
                raise full()
            repo = directory(root / client, create=True)
            for kind in KINDS:
                directory(repo / kind, create=True)

    def create_client(self, name):
        self.root()
        client, secret = secrets.token_hex(16), secrets.token_urlsafe(32)
        self.state.run('INSERT INTO backup_store_clients VALUES (?,?,?,NULL)',
                       client, name, hashlib.sha256(secret.encode()).hexdigest())
        return {'id': client, 'name': name, 'secret': secret}

    def revoke(self, client, confirm):
        self.require_enabled()
        with self.lock:
            row = self.require_client(client)
            if row['name'] != confirm:
                raise bad('Type the client name to confirm', 'confirm_name')
            self.state.run('UPDATE backup_store_clients SET secret_hash=NULL WHERE id=?', client)

    def require_client(self, client):
        row = self.state.one('SELECT name FROM backup_store_clients WHERE id=? AND secret_hash IS NOT NULL', client)
        if row is None:
            raise missing('This backup store client does not exist')
        return row

    def authenticate(self, identifier, client, secret):
        row = self.state.one('SELECT secret_hash,last_contact FROM backup_store_clients WHERE id=?', identifier)
        expected = (row and row['secret_hash']) or '0' * 64
        valid = hmac.compare_digest(expected, hashlib.sha256(secret.encode()).hexdigest())
        if client != identifier or not valid or row is None or row['secret_hash'] is None:
            return False
        now = self.state.clock()
        if row['last_contact'] is None or not 0 <= now - row['last_contact'] < 60:
            self.state.run('UPDATE backup_store_clients SET last_contact=? WHERE id=? AND secret_hash IS NOT NULL',
                           now, identifier)
        return True

    @contextmanager
    def space(self, amount):
        with self.lock:
            if shutil.disk_usage(self.root()).free - self.reserved - amount < self.minimum:
                raise full()
            self.reserved += amount
        try:
            yield
        finally:
            with self.lock:
                self.reserved -= amount

    def blob(self, client, kind, name, create=False):
        repo = self.repo(client)
        if kind is None:
            return repo / 'config'
        parent = directory(repo / kind)
        if kind == 'data':
            parent = directory(parent / name[:2], create=create)
        return parent / name

    @contextmanager
    def stage(self, client):
        with self.lock:
            work = directory(self.repo(client) / '.uploads', create=True)
            path = work / (secrets.token_hex(16) + '.part')
            stream = path.open('xb', buffering=0)
        try:
            yield path, stream, hashlib.sha256()
        finally:
            stream.close()
            with suppress(FileNotFoundError):
                # Validate again before unlinking by name.
                directory(self.repo(client) / '.uploads')
                path.unlink()

    @staticmethod
    def write(stream, hashed, chunk):
        if stream.write(chunk) != len(chunk):
            raise full()
        hashed.update(chunk)

    def publish(self, client, kind, name, path, stream, hashed):
        if name is not None and hashed.hexdigest() != name:
            raise bad('The blob hash does not match its name', 'backup_store_hash')
        os.fsync(stream.fileno())
        stream.close()
        with self.lock:
            self.require_client(client)
            directory(self.repo(client) / '.uploads')
            check(path, stat.S_ISREG)
            destination = self.blob(client, kind, name, create=True)
            try:
                if os.name == 'nt':
                    path.rename(destination)
                else:
                    os.link(path, destination, follow_symlinks=False)
                    path.unlink()
            except FileExistsError:
                check(destination, stat.S_ISREG)
                # A retry of a content-addressed upload is already complete.
                if name is not None:
                    with destination.open('rb') as existing:
                        if hashlib.file_digest(existing, 'sha256').hexdigest() == name:
                            return
                raise ApiError(409, 'exists', 'The backup store name is already taken') from None

    @contextmanager
    def open_blob(self, client, kind, name):
        with self.lock:
            self.require_client(client)
            path = self.blob(client, kind, name)
            info = check(path, stat.S_ISREG)
            stream = path.open('rb', buffering=0)
        try:
            yield info.st_size, stream
        finally:
            stream.close()

    def remove(self, client, kind, name):
        with self.lock:
            self.require_client(client)
            blob = self.blob(client, kind, name)
            check(blob, stat.S_ISREG)
            if kind == 'locks':
                blob.unlink()
                return
            holding = directory(self.repo(client) / 'holding', create=True)
            now = self.state.clock()
            day = datetime.fromtimestamp(now, timezone.utc).date().isoformat()
            folder = directory(directory(holding / day, create=True) / kind, create=True)
            blob.rename(folder / f'{name}-{int(now * 1000000)}-{secrets.token_hex(16)}')

    @staticmethod
    def entries(folder, pattern, test):
        with suppress(FileNotFoundError):
            directory(folder)
            for path in folder.iterdir():
                if re.fullmatch(pattern, path.name):
                    with suppress(FileNotFoundError):
                        yield path, check(path, test)

    def blobs(self, repo, kind):
        parent = repo / kind
        if kind != 'data':
            yield from self.entries(parent, NAME, stat.S_ISREG)
            return
        for prefix, _ in self.entries(parent, r'[a-f0-9]{2}', stat.S_ISDIR):
            yield from self.entries(prefix, prefix.name + r'[a-f0-9]{62}', stat.S_ISREG)

    def listing(self, client, kind):
        with self.lock:
            self.require_client(client)
            return [{'name': path.name, 'size': info.st_size} for path, info in self.blobs(self.repo(client), kind)]

    def held(self, repo):
        return self.entries(repo / 'holding', r'[0-9]{4}-[0-9]{2}-[0-9]{2}', stat.S_ISDIR)

    def status(self):
        with self.lock:
            root = self.root()
            clients = [dict(row) for row in self.state.all(
                'SELECT id,name,last_contact,secret_hash IS NULL AS revoked FROM backup_store_clients ORDER BY name,id')]
            size = 0
            for repo, _ in self.entries(root, CLIENT, stat.S_ISDIR):
                with suppress(FileNotFoundError):
                    size += check(repo / 'config', stat.S_ISREG).st_size
                size += sum(info.st_size for kind in KINDS for _, info in self.blobs(repo, kind))
                size += sum(info.st_size for day, _ in self.held(repo) for kind in KINDS
                            for _, info in self.entries(day / kind, HELD, stat.S_ISREG))
            for client in clients:
                client['revoked'] = bool(client['revoked'])
            return {'free': shutil.disk_usage(root).free, 'size': size, 'clients': clients}

    def expire(self, startup=False):
        with self.lock:
            root = self.root(initialize=startup)
            now = self.state.clock()
            today = datetime.fromtimestamp(now, timezone.utc).date()
            cutoff = int((now - RETAIN_DAYS * DAY) * 1000000)
            for repo, _ in self.entries(root, CLIENT, stat.S_ISDIR):
                if startup:
                    for part, _ in self.entries(repo / '.uploads', CLIENT + r'\.part', stat.S_ISREG):
                        part.unlink()
                for day, _ in self.held(repo):
                    try:
                        age = (today - date.fromisoformat(day.name)).days
                    except ValueError:
                        continue
                    if age >= RETAIN_DAYS:
                        for kind in KINDS:
                            for path, _ in self.entries(day / kind, HELD, stat.S_ISREG):
                                if int(path.name.split('-')[1]) <= cutoff:
                                    path.unlink()
                            with suppress(FileNotFoundError):
                                if not any((day / kind).iterdir()):
                                    (day / kind).rmdir()
                        if not any(day.iterdir()):
                            day.rmdir()

    async def maintain(self):
        while True:
            await asyncio.sleep(DAY)
            with suppress(OSError, ApiError):
                await disk_work(self.expire)

    async def reject(self):
        now = time.monotonic()
        self.failure_budget = min(16, self.failure_budget + (now - self.failure_at) * 8)
        self.failure_at = now
        if self.failure_budget < 1 or self.delayed >= 16:
            return web.Response(status=429, headers={'Retry-After': '1'})
        self.failure_budget -= 1
        self.delayed += 1
        try:
            await asyncio.sleep(0.15)
            return web.Response(status=401, headers=CHALLENGE)
        finally:
            self.delayed -= 1

    async def authorized(self, request, handler):
        self.require_enabled()
        identifier = request.match_info['id']
        client, secret = basic(request)
        if client != identifier or not await disk_work(self.authenticate, identifier, client, secret):
            return await self.reject()
        if self.active[client] >= 16:
            return web.Response(status=429, headers={'Retry-After': '1'})
        self.active[client] += 1
        try:
            return await handler(request)
        finally:
            self.active[client] -= 1
            if not self.active[client]:
                del self.active[client]

    async def upload(self, request, client, kind, name):
        limit = CONFIG_LIMIT if kind is None else BLOB_LIMIT
        length = request.content_length
        if length is not None and length > limit:
            raise ApiError(413, 'too_large', 'The backup store blob is too large')
        async with disk_context(self.space(limit if length is None else length)):
            async with disk_context(self.stage(client)) as (path, stream, hashed):
                size = 0
                while True:
                    try:
                        async with asyncio.timeout(60):
                            chunk = await request.content.read(CHUNK)
                    except TimeoutError:
                        raise ApiError(408, 'request_timeout', 'The upload stopped sending data') from None
                    if not chunk:
                        break
                    size += len(chunk)
                    if size > limit:
                        raise ApiError(413, 'too_large', 'The backup store blob is too large')
                    await disk_work(self.write, stream, hashed, chunk)
                if length is not None and length != size:
                    raise bad('The backup store upload ended early')
                await disk_work(self.publish, client, kind, name, path, stream, hashed)
        return web.Response()

    async def download(self, request, client, kind, name):
        async with disk_context(self.open_blob(client, kind, name)) as (size, stream):
            start, stop, status = 0, size, 200
            headers = {'Content-Type': 'application/octet-stream', 'Accept-Ranges': 'bytes'}
            if request.method != 'HEAD' and 'Range' in request.headers:
                try:
                    wanted = request.http_range
                    start, stop, _ = wanted.indices(size)
                    if start >= stop:
                        raise ValueError
                except ValueError:
                    return web.Response(status=416, headers={'Content-Range': f'bytes */{size}'})
                status = 206
                headers['Content-Range'] = f'bytes {start}-{stop - 1}/{size}'
            headers['Content-Length'] = str(stop - start)
            response = web.StreamResponse(status=status, headers=headers)
            await response.prepare(request)
            if request.method != 'HEAD':
                if start:
                    await disk_work(stream.seek, start)
                while start < stop:
                    chunk = await disk_work(stream.read, min(CHUNK, stop - start))
                    if not chunk:
                        raise ConnectionError
                    await response.write(chunk)
                    start += len(chunk)
            await response.write_eof()
            return response

    async def rest(self, request):
        client, kind, name = (request.match_info.get(key) for key in ('id', 'kind', 'name'))
        method = request.method
        target = request.path.rsplit('/', 1)[-1]
        if request.can_read_body and (method != 'POST' or kind is None and target != 'config'):
            raise bad('This route does not accept a request body')
        if kind is None and target != 'config':
            if method == 'DELETE':
                raise ApiError(403, 'backup_store_delete', 'Deleting a repository is forbidden')
            if list(request.query.items()) != [('create', 'true')]:
                raise bad('Expected create=true')
            await disk_work(self.create_repo, client)
            # One entry for the repository. A backup sends thousands of blobs.
            await disk_work(self.state.audit, None, 'backup_store.create', client, 'ok')
            response = web.Response()
        elif method == 'GET' and kind is not None and name is None:
            try:
                # Restic compares the whole Content-Type, so it must carry no charset.
                rows = await disk_work(self.listing, client, kind)
                return web.Response(body=json.dumps(rows).encode(), content_type=V2)
            except FileNotFoundError:
                raise missing('This backup repository does not exist') from None
        else:
            try:
                if method == 'POST':
                    response = await self.upload(request, client, kind, name)
                elif method == 'DELETE':
                    await disk_work(self.remove, client, kind, name)
                    response = web.Response()
                else:
                    return await self.download(request, client, kind, name)
            except FileNotFoundError:
                raise missing('This backup store blob does not exist') from None
            except OSError as error:
                if error.errno in (errno.ENOSPC, getattr(errno, 'EDQUOT', -1)) or getattr(error, 'winerror', 0) == 112:
                    raise full() from None
                if getattr(error, 'winerror', 0) in (32, 33):
                    raise ApiError(503, 'backup_store_busy', 'A backup store file is in use') from None
                raise
        return response
