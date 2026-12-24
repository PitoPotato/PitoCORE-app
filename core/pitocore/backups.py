"""Restic repositories, backup plans, scheduling, and restore into new folders."""
import asyncio
import base64
import glob
import json
import os
import random
import re
import secrets
import shutil
import sqlite3
import stat
import sys
import tempfile
import time
from contextlib import contextmanager
from datetime import datetime, timedelta
from functools import partial
from pathlib import Path, PurePosixPath

from . import backup_remote
from .docker import fields
from .errors import ApiError, bad, missing
from .files import directory, disk_context, disk_work
from .image_updates import DAY, database_kind
from .services import CONTAINER_ID

LIMIT = 12 * 3600
ID = re.compile(r'[a-f0-9]{32}')
SNAPSHOT = re.compile(r'[a-f0-9]{64}')
CONTAINER = re.compile(r'docker:[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}:[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}')
SFTP = re.compile(r'sftp:(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9][A-Za-z0-9.-]*:(/[\w./-]+)', re.ASCII)
RCLONE = re.compile(r'rclone:[A-Za-z0-9][A-Za-z0-9_-]*:(/?[A-Za-z0-9_][A-Za-z0-9_./-]*)')
TIME = re.compile(r'(?:[01][0-9]|2[0-3]):[0-5][0-9]')
DEFAULT_EXCLUDES = ('.cache', '.npm', 'node_modules', '.venv', '__pycache__', '.vscode-server', 'snap')
RETRY = 15 * 60
DUMPS = {
    'postgresql': ('postgresql.sql',
                   'export PGUSER="${POSTGRES_USER:-postgres}"; '
                   'if [ -n "${POSTGRES_PASSWORD_FILE:-}" ]; then PGPASSWORD=$(cat -- "$POSTGRES_PASSWORD_FILE"); '
                   'else PGPASSWORD="${POSTGRES_PASSWORD:-}"; fi; export PGPASSWORD; exec pg_dumpall --no-password'),
    'mysql': ('mysql.sql',
              'if [ -n "${MYSQL_ROOT_PASSWORD_FILE:-}" ]; then MYSQL_PWD=$(cat -- "$MYSQL_ROOT_PASSWORD_FILE"); '
              'else MYSQL_PWD="${MYSQL_ROOT_PASSWORD:-}"; fi; export MYSQL_PWD; '
              'exec mysqldump -u root --single-transaction --all-databases --routines --events'),
    'mariadb': ('mariadb.sql',
                'if [ -n "${MARIADB_ROOT_PASSWORD_FILE:-${MYSQL_ROOT_PASSWORD_FILE:-}}" ]; then '
                'MYSQL_PWD=$(cat -- "${MARIADB_ROOT_PASSWORD_FILE:-$MYSQL_ROOT_PASSWORD_FILE}"); '
                'else MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"; fi; export MYSQL_PWD; '
                'exec mariadb-dump -u root --single-transaction --all-databases --routines --events'),
}
DUMP_TOOLS = {'postgresql': 'pg_dumpall', 'mysql': 'mysqldump', 'mariadb': 'mariadb-dump'}


def path_text(raw):
    if not isinstance(raw, str) or not raw or len(raw) > 4096 or not raw.isprintable():
        raise bad('Invalid path')
    return raw


def label(raw):
    if not isinstance(raw, str) or not 1 <= len(raw) <= 80 or not raw.isprintable() or raw.strip() != raw:
        raise bad('A short name is required')
    return raw


def overlaps(first, second):
    return first.is_relative_to(second) or second.is_relative_to(first)


def snapshot_path(raw):
    raw = path_text(raw)
    canonical = PurePosixPath(raw)
    if not raw.startswith('/') or raw.startswith('//') or str(canonical) != raw or '..' in canonical.parts or '\\' in raw:
        raise bad('Invalid snapshot path')
    return canonical


def next_slot(schedule, after):
    local = datetime.fromtimestamp(after)
    hour, minute = map(int, schedule['time'].split(':'))
    candidate = local.replace(hour=hour, minute=minute, second=0, microsecond=0, fold=0)
    step = 1
    if schedule['frequency'] == 'weekly':
        candidate += timedelta(days=(schedule['weekday'] - candidate.weekday()) % 7)
        step = 7
    if candidate.timestamp() <= after:
        candidate += timedelta(days=step)
    return int(candidate.timestamp())


def disks(device):
    node = Path(f'/sys/dev/block/{os.major(device)}:{os.minor(device)}')
    try:
        node = node.resolve(strict=True)
    except OSError:
        return set()
    if (node / 'partition').exists():
        node = node.parent
    slaves = list((node / 'slaves').glob('*'))
    return set().union(*(disks(os.makedev(*map(int, (slave / 'dev').read_text().split(':'))))
                         for slave in slaves)) if slaves else {node}


def same_disk(first, second):
    try:
        a, b = first.stat().st_dev, second.stat().st_dev
        if a == b:
            return True
        if sys.platform == 'linux':
            left, right = disks(a), disks(b)
            return not left or not right or bool(left & right)
        return False
    except (OSError, ValueError):
        return True


class Backups:
    def __init__(self, config, files, docker, jobs, state, alerts, clock=time.time):
        self.config, self.files, self.docker = config, files, docker
        self.jobs, self.state, self.alerts, self.clock = jobs, state, alerts, clock
        self.run = docker.services.run
        self.started = clock()
        self.monotonic = time.monotonic
        self.retries = {}
        self.changed = asyncio.Event()
        self.running = {}
        self.repository_lock = asyncio.Lock()
        self.tool = None
        self.tag = 'core:' + state.machine_id
        state.run('''CREATE TABLE IF NOT EXISTS backup_repositories (
            id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, kind TEXT NOT NULL, location TEXT NOT NULL,
            ready INTEGER NOT NULL DEFAULT 0, existing INTEGER NOT NULL, pruned REAL, checked REAL,
            UNIQUE(kind,location))''')
        state.run('''CREATE TABLE IF NOT EXISTS backup_plans (
            id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, repository TEXT NOT NULL, spec TEXT NOT NULL,
            next INTEGER NOT NULL, last_good REAL, size INTEGER, missed INTEGER NOT NULL DEFAULT 0, warning TEXT)''')
        state.run('''CREATE TABLE IF NOT EXISTS backup_container_copies (
            repository TEXT NOT NULL, plan TEXT NOT NULL, target TEXT NOT NULL, instance TEXT NOT NULL,
            finished REAL NOT NULL, PRIMARY KEY(repository,plan,target))''')
        state.run('CREATE TABLE IF NOT EXISTS backup_in_progress (plan TEXT PRIMARY KEY)')
        self.add_columns('backup_repositories', {'machine_id': 'TEXT'})
        self.add_columns('backup_plans', {
            'created': 'REAL', 'retry_at': 'REAL', 'pending_maintenance': 'INTEGER NOT NULL DEFAULT 0',
        })
        state.run('UPDATE backup_plans SET created=? WHERE created IS NULL', self.started)
        self.interrupted = {row['plan'] for row in state.all('SELECT plan FROM backup_in_progress')}

    def add_columns(self, table, columns):
        existing = {row['name'] for row in self.state.all(f'PRAGMA table_info({table})')}
        for name, declaration in columns.items():
            if name not in existing:
                self.state.run(f'ALTER TABLE {table} ADD COLUMN {name} {declaration}')

    def last_backup(self, target, instance):
        return self.state.one('SELECT max(finished) FROM backup_container_copies WHERE target=? AND instance=?',
                              target, instance)[0]

    async def version(self, refresh=False):
        if self.tool is None or refresh:
            try:
                code, output = await self.run('restic', 'version')
                match = re.match(r'restic (\d+)\.(\d+)\.(\d+)\b', output)
                self.tool = match[0] if not code and match and tuple(map(int, match.groups())) >= (0, 17, 0) else False
            except ApiError:
                self.tool = False
        return self.tool

    def destination(self, raw, reveal=False, repository=False):
        raw = path_text(raw)
        if not repository:
            folder = self.files.resolve(raw, reveal=reveal)
        else:
            path = Path(raw)
            if not path.is_absolute() or '..' in path.parts:
                raise bad('The repository folder must be an absolute path')
            try:
                folder = path.resolve(strict=True)
            except (OSError, RuntimeError, ValueError):
                raise bad('The repository folder must already exist') from None
            allowed = path == folder and (folder in self.config.backup_folders
                                          or any(folder.is_relative_to(root) for root in self.config.roots))
            if (not allowed or overlaps(folder, self.config.data_dir)
                    or self.config.backup_store is not None and overlaps(folder, self.config.backup_store)):
                raise ApiError(403, 'outside', 'This repository folder is not allowed')
        if not folder.is_dir():
            raise bad('A folder is required')
        return folder

    def repositories(self):
        return self.state.all('SELECT * FROM backup_repositories ORDER BY name')

    def repo(self, identifier, ready=True):
        row = self.state.one('SELECT * FROM backup_repositories WHERE id=?', identifier) if ID.fullmatch(identifier) else None
        if row is None:
            raise missing('This backup repository does not exist')
        if ready and not row['ready']:
            raise ApiError(409, 'repository_unconfirmed', 'Confirm the repository password first')
        return row

    def repo_info(self, repo):
        paths = [self.config.data_dir]
        if repo['kind'] == 'folder':
            paths += [Path(folder) for plan in self.state.all(
                'SELECT spec FROM backup_plans WHERE repository=?', repo['id'])
                      for folder in json.loads(plan['spec'])['folders']]
        return dict(id=repo['id'], name=repo['name'], kind=repo['kind'], location=repo['location'], ready=bool(repo['ready']),
                    machine_id=repo['machine_id'],
                    same_disk=repo['kind'] == 'folder' and any(same_disk(Path(repo['location']), p) for p in paths))

    def plans(self):
        return self.state.all('SELECT * FROM backup_plans ORDER BY name')

    def plan(self, identifier):
        row = self.state.one('SELECT * FROM backup_plans WHERE id=?', identifier) if ID.fullmatch(identifier) else None
        if row is None:
            raise missing('This backup plan does not exist')
        return row

    def containers_for_plan(self, data):
        entries = data.get('containers', [])
        if (not isinstance(entries, list) or len(entries) > 100
                or any(not isinstance(entry, str) or not CONTAINER.fullmatch(entry) for entry in entries)):
            raise bad('Invalid backup container list')
        return list(dict.fromkeys(entries))

    def plan_info(self, plan):
        job = self.running.get(plan['id'])
        if job and job not in self.jobs.tasks:
            self.running.pop(plan['id'])
            job = None
        spec = json.loads(plan['spec'])
        spec.setdefault('excludes', list(DEFAULT_EXCLUDES))
        spec.setdefault('overdue_days', 3)
        return dict(id=plan['id'], name=plan['name'], repository=plan['repository'], **spec,
                    next=self.next_run(plan), last_good=plan['last_good'], size=plan['size'], missed=plan['missed'], job=job,
                    warning=plan['warning'], state='running' if job else 'waiting' if plan['retry_at'] else 'idle')

    async def status(self):
        version = await self.version(refresh=self.tool is False)
        repos, plans = await disk_work(self.status_rows)
        return dict(available=bool(version), version=version or None,
                    repositories=repos, plans=[self.plan_info(row) for row in plans], places=self.files.places(),
                    default_excludes=list(DEFAULT_EXCLUDES))

    def status_rows(self):
        return [self.repo_info(row) for row in self.repositories()], self.plans()

    def password_file(self, identifier):
        return self.config.data_dir / ('restic-' + identifier + '.password')

    def credentials_file(self, identifier):
        return self.config.data_dir / ('restic-' + identifier + '.store')

    @staticmethod
    def read_private(path):
        try:
            fd = os.open(path, os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0))
            with os.fdopen(fd, 'r', encoding='utf-8') as file:
                info = os.fstat(file.fileno())
                if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                        or os.name == 'posix' and (info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600)):
                    raise OSError
                password = file.read(4097)
                if 4 <= len(password) <= 4096:
                    return password
        except (OSError, ValueError):
            pass
        raise ApiError(409, 'password_unavailable', 'The repository password is unavailable')

    def secret(self, identifier):
        return self.read_private(self.password_file(identifier))

    @staticmethod
    def write_private(path, contents):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as file:
                file.write(contents)
                file.flush()
                os.fsync(file.fileno())
        except BaseException:
            path.unlink(missing_ok=True)
            raise

    async def add_repository(self, data):
        async with self.repository_lock:
            return await disk_work(self.write_repository, data)

    def write_repository(self, data):
        name, kind = label(data.get('name')), data.get('kind')
        fields(data, 'name kind location password machine_id client_id secret' if kind == 'pitocore'
               else 'name kind location password')
        raw = path_text(data.get('location'))
        machine = credentials = None
        if kind == 'folder':
            folder = self.destination(raw, repository=True)
            self.safe_folders([folder], [Path(p) for row in self.plans() for p in json.loads(row['spec'])['folders']])
            location = str(folder)
        elif kind == 'pitocore':
            location = backup_remote.store_origin(raw)
            machine, client, secret = (data.get(key) for key in ('machine_id', 'client_id', 'secret'))
            if (not all(isinstance(value, str) and ID.fullmatch(value) for value in (machine, client))
                    or not isinstance(secret, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', secret)):
                raise bad('Invalid backup store client or machine identity')
            credentials = client + '\n' + secret
        elif kind in ('sftp', 'rclone'):
            match = (SFTP if kind == 'sftp' else RCLONE).fullmatch(raw)
            if not match or any(part in ('.', '..', '') for part in match[1].strip('/').split('/')):
                raise bad('Invalid remote repository location')
            location = raw.rstrip('/')
        else:
            raise bad('Invalid repository kind')
        existing = 'password' in data
        password = data.get('password') if existing else secrets.token_urlsafe(32)
        if (not isinstance(password, str) or not 4 <= len(password) <= 4096 or not password.isprintable()
                or password.strip() != password):
            raise bad('Invalid repository password')
        if self.state.one('SELECT 1 FROM backup_repositories WHERE name=? OR (kind=? AND location=?)',
                          name, kind, location):
            raise ApiError(409, 'exists', 'A repository already uses this name or location')
        identifier = secrets.token_hex(16)
        path, store_key = self.password_file(identifier), self.credentials_file(identifier)
        self.write_private(path, password)
        try:
            if credentials is not None:
                self.write_private(store_key, credentials)
            try:
                self.state.run('INSERT INTO backup_repositories (id,name,kind,location,existing,machine_id) '
                               'VALUES (?,?,?,?,?,?)', identifier, name, kind, location, int(existing), machine)
            except BaseException:
                if credentials is not None:
                    store_key.unlink(missing_ok=True)
                raise
        except BaseException:
            path.unlink(missing_ok=True)
            raise
        return dict(repository=self.repo_info(self.repo(identifier, ready=False)), password=None if existing else password)

    async def confirm_repository(self, identifier, data):
        fields(data, 'last4')
        async with self.repository_lock:
            repo = await disk_work(self.repo, identifier, False)
            typed = data.get('last4')
            password = await disk_work(self.secret, identifier)
            if not isinstance(typed, str) or not secrets.compare_digest(typed.encode(), password[-4:].encode()):
                raise ApiError(409, 'confirm_password', 'Enter the last four characters of the repository password')
            if not repo['ready']:
                code, _ = await self.command(repo, 'cat', 'config')
                if code == 10 and not repo['existing']:
                    if repo['kind'] == 'folder' and await disk_work(lambda: any(Path(repo['location']).iterdir())):
                        raise ApiError(409, 'repository_not_empty', 'Choose an empty folder for a new repository')
                    await self.checked(repo, 'init')
                elif code:
                    raise ApiError(409, 'repository_unavailable', 'The repository could not be opened with that password')
                await disk_work(self.state.run, 'UPDATE backup_repositories SET ready=1 WHERE id=?', identifier)
                self.changed.set()
            return await disk_work(self.repository_info, identifier)

    def repository_info(self, identifier):
        return self.repo_info(self.repo(identifier))

    def confirmation(self, repo, data):
        fields(data, 'confirm')
        if data.get('confirm') != repo['name']:
            raise ApiError(409, 'confirm_name', 'Type the exact repository name to confirm')

    def show_password(self, identifier, data):
        repo = self.repo(identifier, ready=False)
        self.confirmation(repo, data)
        return {'password': self.secret(identifier)}

    async def remove_repository(self, identifier, data):
        async with self.repository_lock:
            restoring = any(self.jobs.jobs[job_id][0]['target'] == identifier for job_id in self.jobs.long_tasks)
            await disk_work(self.delete_repository, identifier, data, restoring)

    def delete_repository(self, identifier, data, restoring):
        self.confirmation(self.repo(identifier, ready=False), data)
        if restoring or self.state.one('SELECT 1 FROM backup_plans WHERE repository=?', identifier):
            raise ApiError(409, 'in_use', 'Finish backup jobs and remove plans using this repository first')
        with self.state.lock, self.state.db as db:
            db.execute('DELETE FROM backup_repositories WHERE id=?', (identifier,))
            db.execute('DELETE FROM backup_container_copies WHERE repository=?', (identifier,))
        self.password_file(identifier).unlink(missing_ok=True)
        self.credentials_file(identifier).unlink(missing_ok=True)

    def safe_folders(self, folders, repositories):
        if any(overlaps(folder, repo) for folder in folders for repo in repositories):
            raise ApiError(409, 'repository_overlap', 'A repository must be outside every folder being saved')

    def local_repositories(self):
        return [Path(row['location']) for row in self.repositories() if row['kind'] == 'folder']

    def schedule_spec(self, value):
        if not isinstance(value, dict) or value.keys() - {'frequency', 'time', 'weekday'}:
            raise bad('Invalid backup schedule')
        frequency, at = value.get('frequency'), value.get('time')
        if frequency not in ('daily', 'weekly') or not isinstance(at, str) or not TIME.fullmatch(at):
            raise bad('Choose a daily or weekly schedule and a valid time')
        weekday = value.get('weekday', 0)
        if type(weekday) is not int or not 0 <= weekday <= 6:
            raise bad('Choose a weekday from 0 to 6')
        return dict(frequency=frequency, time=at, weekday=weekday)

    async def save_plan(self, data, identifier=None):
        fields(data, 'name repository folders containers schedule retention excludes overdue_days')
        existing = await disk_work(self.plan, identifier) if identifier else None
        if existing and self.plan_info(existing)['job']:
            raise ApiError(409, 'busy', 'This plan is running')
        plan = await disk_work(self.write_plan, data, existing)
        self.changed.set()
        return self.plan_info(plan)

    def plan_folders(self, folders):
        if not isinstance(folders, list) or len(folders) > 100:
            raise bad('Invalid backup folder list')
        return list(dict.fromkeys(self.destination(p, reveal=True) for p in folders))

    def write_plan(self, data, existing):
        name, repo = label(data.get('name')), self.repo(data.get('repository') if isinstance(data.get('repository'), str) else '')
        identifier = existing['id'] if existing else None
        if self.state.one('SELECT 1 FROM backup_plans WHERE name=? AND id<>?', name, identifier or ''):
            raise ApiError(409, 'exists', 'A backup plan already uses this name')
        folders = self.backup_folders(data.get('folders', []))
        containers = self.containers_for_plan(data)
        for target in containers:
            self.docker.container(target)
        if not folders and not containers:
            raise bad('Pick at least one folder or container')
        schedule = self.schedule_spec(data.get('schedule'))
        retention = {'daily': 7, 'weekly': 4, 'monthly': 6}
        supplied = data.get('retention', {})
        if (not isinstance(supplied, dict) or supplied.keys() - retention.keys()
                or any(type(n) is not int or not 0 <= n <= 365 for n in supplied.values())):
            raise bad('Invalid backup retention')
        retention.update(supplied)
        if not any(retention.values()):
            raise bad('Keep at least one kind of backup')
        previous = json.loads(existing['spec']) if existing else {}
        excludes = data.get('excludes', previous.get('excludes', list(DEFAULT_EXCLUDES)))
        if (not isinstance(excludes, list) or len(excludes) > 100
                or any(not isinstance(pattern, str) or not 1 <= len(pattern) <= 300 or not pattern.isprintable()
                       or pattern.startswith('!') or '\\' in pattern for pattern in excludes)):
            raise bad('Invalid backup exclusions')
        overdue = data.get('overdue_days', previous.get('overdue_days', 3))
        if type(overdue) is not int or not 1 <= overdue <= 30:
            raise bad('Backup overdue days must be between 1 and 30')
        spec = dict(folders=list(map(str, folders)), containers=containers, schedule=schedule, retention=retention,
                    excludes=list(dict.fromkeys(excludes)), overdue_days=overdue)
        due = next_slot(schedule, self.clock())
        if existing:
            if schedule == previous['schedule']:
                due = existing['next']
            same_data = (repo['id'] == existing['repository'] and folders == [Path(p) for p in previous['folders']]
                         and containers == previous['containers']
                         and spec['excludes'] == previous.get('excludes', list(DEFAULT_EXCLUDES)))
            self.state.run('''UPDATE backup_plans SET name=?, repository=?, spec=?, next=?, last_good=?, size=?,
                              warning=?, missed=?, retry_at=?, pending_maintenance=?, created=? WHERE id=?''',
                           name, repo['id'], json.dumps(spec), due,
                           existing['last_good'] if same_data else None, existing['size'] if same_data else None,
                           existing['warning'] if same_data else None,
                           existing['missed'] if same_data and schedule == previous['schedule'] else 0,
                           existing['retry_at'] if same_data else None, existing['pending_maintenance'] if same_data else 0,
                           existing['created'] if same_data else self.clock(), identifier)
        else:
            identifier = secrets.token_hex(16)
            self.state.run('INSERT INTO backup_plans (id,name,repository,spec,next,created) VALUES (?,?,?,?,?,?)',
                           identifier, name, repo['id'], json.dumps(spec), due, self.clock())
        return self.plan(identifier)

    def backup_folders(self, paths):
        folders = self.plan_folders(paths)
        self.safe_folders(folders, self.local_repositories())
        return folders

    async def remove_plan(self, identifier):
        plan = await disk_work(self.plan, identifier)
        if self.plan_info(plan)['job']:
            raise ApiError(409, 'busy', 'This plan is running')
        await disk_work(self.delete_plan, identifier)
        self.interrupted.discard(identifier)
        self.retries.pop(identifier, None)
        self.changed.set()
        await self.alerts.clear('backup_failed', identifier)
        await self.alerts.clear('backup_overdue', identifier)

    def delete_plan(self, identifier):
        with self.state.lock, self.state.db as db:
            db.execute('DELETE FROM backup_plans WHERE id=?', (identifier,))
            db.execute('DELETE FROM backup_in_progress WHERE plan=?', (identifier,))

    def repository_location(self, repo):
        self.secret(repo['id'])
        location = repo['location']
        if repo['kind'] == 'folder':
            location = str(self.destination(location, repository=True))
        return location

    async def command(self, repo, *args, timeout=60, tail=False):
        if repo['kind'] == 'pitocore':
            origin, identity = repo['location'], repo['machine_id']
            await backup_remote.probe(origin, identity)
            credentials = await disk_work(self.read_private, self.credentials_file(repo['id']))
            client, secret = credentials.split('\n', 1)
            async with backup_remote.relay(origin, client) as (location, relay):
                process = asyncio.create_task(self.restic(repo, location, args, timeout, tail,
                                                         RESTIC_REST_USERNAME=client, RESTIC_REST_PASSWORD=secret))
                watch = asyncio.create_task(relay.watch(origin, identity))
                try:
                    done, _ = await asyncio.wait((process, watch), return_when=asyncio.FIRST_COMPLETED)
                    if watch in done:
                        watch.result()
                    code, output = await process
                    if code and relay.failure:
                        raise relay.failure
                    if code:
                        await backup_remote.probe(origin, identity)
                    if code and ('repository is already locked' in output or 'unable to create lock' in output):
                        raise backup_remote.waiting()
                    return code, output
                finally:
                    for task in (process, watch):
                        if not task.done():
                            task.cancel()
                    await asyncio.gather(process, watch, return_exceptions=True)
        location = await disk_work(self.repository_location, repo)
        return await self.restic(repo, location, args, timeout, tail)

    async def restic(self, repo, location, args, timeout, tail, **credentials):
        if not await self.version(refresh=self.tool is False):
            raise ApiError(503, 'restic_unavailable', 'Restic 0.17 or newer is required')
        command = ['restic', '--repo', location, '--password-file', str(self.password_file(repo['id']))]
        if repo['kind'] == 'sftp':
            command += ['-o', 'sftp.args=-oBatchMode=yes -oStrictHostKeyChecking=yes']
        env = {key: value for key, value in os.environ.items() if not key.upper().startswith('RESTIC_')}
        env.update(credentials)
        priority = ('nice', '-n', '10', 'ionice', '-c', '3') if sys.platform == 'linux' else ()
        try:
            return await self.run(*priority, *command, *args, timeout=timeout, tail=tail, env=env, group=True)
        except ApiError as error:
            if error.code == 'timeout':
                raise ApiError(504, 'backup_timeout', 'The backup operation timed out') from None
            raise ApiError(502, 'restic_failed', 'Restic could not complete the operation') from None

    async def checked(self, repo, *args, **options):
        code, output = await self.command(repo, *args, **options)
        if code:
            if code == 3 and args[0] == 'backup':
                raise ApiError(502, 'partial_backup', 'Restic reported a partial backup')
            raise ApiError(502, 'restic_failed', 'Restic could not complete the operation')
        return output

    def plan_repository(self, identifier):
        plan = self.plan(identifier)
        return plan, self.repo(plan['repository'])

    async def enqueue(self, identifier, device, scheduled=False):
        plan, repo = await disk_work(self.plan_repository, identifier)
        now = self.clock()
        if scheduled and self.next_run(plan, now) > now:
            self.changed.set()
            return None

        async def work(job):
            return await self.backup(plan, repo, job, scheduled)
        job = self.jobs.submit(None, 'backup.run', identifier, device, work, key=('backup', identifier),
                               long=True, timeout=LIMIT)
        self.running[identifier] = job['id']
        self.changed.set()
        return job

    async def cancel(self, identifier):
        plan = await disk_work(self.plan, identifier)
        job = self.plan_info(plan)['job']
        if not job or not self.jobs.cancel(job):
            raise ApiError(409, 'not_running', 'This backup plan has no running job')
        if self.jobs.tasks.get(job) not in self.jobs.working and identifier in self.interrupted:
            # The job can be cancelled before its work coroutine starts.
            self.interrupted.discard(identifier)
            due, _ = self.slots(plan, json.loads(plan['spec']), self.clock())
            await disk_work(self.finish_schedule, identifier, due, plan['missed'])
            self.changed.set()

    async def capture(self, repo, tags, *args):
        plan = next(tag for tag in tags if tag.startswith('plan:'))
        pending = 'pending:' + secrets.token_hex(16)
        capture_tags = [tag for tag in tags if tag != plan] + [pending]
        output = await self.checked(repo, 'backup', '--json', '--tag', ','.join(capture_tags), *args,
                                    timeout=LIMIT, tail=True)
        for line in reversed(output.splitlines()):
            try:
                row = json.loads(line)
                size = row.get('total_bytes_processed')
                # Restic's summary uses a short ID. A successful process plus a summary is required.
                if (row.get('message_type') == 'summary' and isinstance(size, int) and size >= 0
                        and re.fullmatch(r'[a-f0-9]{8,64}', row.get('snapshot_id', ''))):
                    await self.checked(repo, 'tag', '--tag', ','.join(('pitocore', self.tag, pending)),
                                       '--remove', pending, '--add', plan)
                    snapshots = json.loads(await self.checked(repo, 'snapshots', '--json', '--tag', ','.join(tags)))
                    if any((snapshot.get('original') or '').startswith(row['snapshot_id'])
                           for snapshot in snapshots or []):
                        return size
            except (ValueError, TypeError, AttributeError):
                continue
        raise ApiError(502, 'snapshot_missing', 'Restic did not report a finished snapshot')

    async def capture_container(self, repo, tags, target, job):
        source, name = self.docker.container(target)
        with self.docker.services.changing(target):
            instance = await self.docker.services._instance(source, name)
            items = await self.docker.inspect(source, 'container', [instance])
            if len(items) != 1 or items[0].get('Id') != instance or not CONTAINER_ID.fullmatch(instance):
                raise ApiError(409, 'changed', 'The container changed. Refresh the list.')
            item = items[0]
            cli = ('docker', '--host', source.host)
            kind = await self.container_database(item, cli, instance)
            tags = [*tags, 'container:' + target]
            size, saved, warning = 0, False, None
            if kind in DUMPS:
                filename, command = DUMPS[kind]
                self.jobs.progress(job, 'Saving a database dump')
                size += await self.capture(repo, tags, '--stdin-filename', filename, '--stdin-from-command',
                                           '--', *cli, 'exec', '--', instance, 'sh', '-ec', command)
                saved = True
            elif kind == 'unknown':
                self.jobs.progress(job, 'Warning: the database type or dump tool could not be verified')
                warning = 'unknown_database'
                tags = [*tags, 'unknown_database']
            elif kind and item['State']['Running']:
                self.jobs.progress(job, 'Warning: files copied from a running database may be unusable')
                warning = 'live_database_copy'
                tags = [*tags, 'live_database_copy']
            database_path = PurePosixPath('/var/lib/postgresql' if kind == 'postgresql' else '/var/lib/mysql')
            if kind == 'postgresql':
                env = next((value[7:] for value in item['Config'].get('Env') or [] if value.startswith('PGDATA=')), '')
                if env.startswith('/'):
                    database_path = PurePosixPath(env)
            for index, mount in enumerate(item.get('Mounts') or [], 1):
                destination = snapshot_path(mount.get('Destination'))
                if destination == PurePosixPath('/'):
                    raise ApiError(409, 'unsafe_mount', 'The container has a mount that cannot be saved safely')
                if kind in DUMPS and overlaps(destination, database_path):
                    continue
                host_path = mount.get('Source')
                if mount.get('Type') == 'bind' and host_path:
                    if await disk_work(self.private_bind, host_path):
                        raise ApiError(409, 'unsafe_mount', 'The container has a mount that cannot be saved safely')
                target_tag = 'mount:' + base64.urlsafe_b64encode(str(destination).encode()).decode()
                self.jobs.progress(job, 'Saving a container mount')
                size += await self.capture(repo, [*tags, target_tag], '--stdin-filename', f'mount-{index}.tar',
                                           '--stdin-from-command', '--', *cli, 'cp', '--', f'{instance}:{destination}', '-')
                saved = True
            if not saved:
                if warning == 'unknown_database':
                    raise ApiError(409, 'unknown_database', 'The database type or dump tool could not be verified')
                raise ApiError(409, 'nothing_to_backup', 'The container has no dump or mounts to save')
            await self.docker.services.checked_instance(source, name, instance)
            return instance, size, warning

    async def container_database(self, item, cli, instance):
        variables = {value.partition('=')[0] for value in item['Config'].get('Env') or []}
        mounts = [snapshot_path(mount.get('Destination')) for mount in item.get('Mounts') or []]
        postgres = any(key.startswith('POSTGRES_') or key == 'PGDATA' for key in variables) or any(
            path.is_relative_to('/var/lib/postgresql') or path == PurePosixPath('/var/lib/postgres') for path in mounts)
        maria = any(key.startswith('MARIADB_') for key in variables) or any(
            path.is_relative_to('/var/lib/mariadb') for path in mounts)
        mysql = any(key.startswith('MYSQL_') for key in variables) or any(
            path.is_relative_to('/var/lib/mysql') for path in mounts)
        if postgres and (maria or mysql):
            return 'unknown'
        choices = ('postgresql',) if postgres else ('mariadb',) if maria else ('mariadb', 'mysql') if mysql else ()
        if not choices:
            hint = database_kind(item)
            return 'unknown' if hint in DUMPS else hint
        if item['State']['Running']:
            for kind in choices:
                code, _ = await self.run(*cli, 'exec', '--', instance, 'sh', '-c', 'command -v "$1"',
                                         'pitocore', DUMP_TOOLS[kind])
                if code == 0:
                    return kind
        return 'unknown'

    def private_bind(self, host_path):
        bind = Path(host_path).resolve()
        protected = [self.config.data_dir, *self.local_repositories()]
        if self.config.backup_store is not None:
            protected.append(self.config.backup_store)
        return any(overlaps(bind, path) for path in protected)

    def slots(self, plan, spec, now):
        due, count = plan['next'], 0
        while due <= now:
            count += 1
            due = next_slot(spec['schedule'], due)
        return due, count

    async def backup(self, plan, repo, job, scheduled):
        identifier, spec = plan['id'], json.loads(plan['spec'])
        due, elapsed = plan['next'], 0
        tags = ['pitocore', self.tag, 'plan:' + identifier]
        good, cancelled, restarting, waiting = False, False, False, False
        resume = bool(plan['pending_maintenance'])
        if (scheduled or plan['retry_at']) and not resume:
            due, elapsed = self.slots(plan, spec, self.clock())
        try:
            await disk_work(self.state.run, 'INSERT OR IGNORE INTO backup_in_progress VALUES (?)', identifier)
            await self.checked(repo, 'unlock')
            warning = plan['warning']
            if not resume:
                size, warning = await self.capture_plan(plan, repo, job, spec, tags)
                await disk_work(self.state.run, 'UPDATE backup_plans SET last_good=?, size=?, warning=?, '
                                'next=?, pending_maintenance=? WHERE id=?', self.clock(), size, warning,
                                due, int(repo['kind'] == 'pitocore'), identifier)
                await self.alerts.clear('backup_overdue', identifier)
            self.jobs.progress(job, 'Applying the retention policy')
            retention = [f'--keep-{period}={count}' for period, count in spec['retention'].items() if count]
            await self.checked(repo, 'forget', '--tag', ','.join(tags), '--group-by', 'host,paths,tags',
                               *retention, timeout=LIMIT, tail=True)
            await self.maintenance(repo, job)
            good = True
            await self.alerts.clear('backup_failed', identifier)
            return 0, 'Backup finished with database copy warnings' if warning else 'Backup finished'
        except (Exception, asyncio.CancelledError) as error:
            if isinstance(error, asyncio.CancelledError):
                cancelled = job['id'] in self.jobs.cancelled
                restarting = self.jobs.closing and not cancelled
                code = 'backup_timeout'
            else:
                code = error.code if isinstance(error, ApiError) else 'backup_failed'
                if code == 'backup_waiting':
                    waiting = True
                    await self.set_waiting(identifier)
                    return 0, error.message
            if not (cancelled or restarting):
                await self.alerts.set('backup_failed', identifier, 'error', 'A backup plan failed', {'code': code})
            raise
        finally:
            if not restarting and not waiting:
                missed = 0 if good else plan['missed'] + (0 if cancelled else elapsed)
                await disk_work(self.finish_schedule, identifier, due, missed)
                self.interrupted.discard(identifier)
                self.retries.pop(identifier, None)
            self.changed.set()

    async def capture_plan(self, plan, repo, job, spec, tags):
        folders = await disk_work(self.backup_folders, spec['folders'])
        size, warning = 0, None
        if folders:
            self.jobs.progress(job, 'Saving folders')
            private = [self.config.data_dir]
            if self.config.backup_store is not None:
                private.append(self.config.backup_store)
            excludes = [*spec.get('excludes', DEFAULT_EXCLUDES), *[glob.escape(p.as_posix()) for p in private]]
            args = [item for pattern in excludes for item in ('--exclude', pattern)]
            size += await self.capture(repo, tags, *args, '--', *map(str, folders))
            if any(self.config.data_dir.is_relative_to(folder) for folder in folders):
                with tempfile.TemporaryDirectory(prefix='pitocore-db-') as scratch:
                    copy = Path(scratch) / 'pitocore.db'
                    await disk_work(self.copy_database, copy)
                    size += await self.capture(repo, [*tags, 'core_database'], '--stdin-filename', copy.name,
                                               '--stdin-from-command', '--', 'cat', '--', str(copy))
        for target in spec['containers']:
            instance, captured, caution = await self.capture_container(repo, tags, target, job)
            size += captured
            if caution:
                if warning is None or caution == 'unknown_database':
                    warning = caution
            else:
                await disk_work(self.state.run, 'INSERT OR REPLACE INTO backup_container_copies VALUES (?,?,?,?,?)',
                                repo['id'], plan['id'], target, instance, self.clock())
        return size, warning

    def copy_database(self, destination):
        db = sqlite3.connect(destination)
        try:
            with self.state.lock:
                self.state.db.backup(db)
        finally:
            db.close()

    async def set_waiting(self, identifier):
        delay = RETRY + random.uniform(0, 60)
        retry = self.clock() + delay
        self.retries[identifier] = retry, self.monotonic() + delay
        await disk_work(self.record_waiting, identifier, retry)
        self.interrupted.discard(identifier)

    def record_waiting(self, identifier, retry):
        with self.state.lock, self.state.db as db:
            db.execute('UPDATE backup_plans SET retry_at=? WHERE id=?', (retry, identifier))
            db.execute('DELETE FROM backup_in_progress WHERE plan=?', (identifier,))

    def finish_schedule(self, identifier, due, missed):
        with self.state.lock, self.state.db as db:
            db.execute('UPDATE backup_plans SET next=?, missed=?, retry_at=NULL, pending_maintenance=0 WHERE id=?',
                       (due, missed, identifier))
            db.execute('DELETE FROM backup_in_progress WHERE plan=?', (identifier,))

    async def maintenance(self, repo, job):
        for field, command in (('pruned', ('prune',)), ('checked', ('check', '--read-data-subset=5%'))):
            if repo[field] is None or self.clock() - repo[field] >= 7 * DAY:
                self.jobs.progress(job, 'Cleaning unused backup data' if field == 'pruned' else 'Checking backup data')
                await self.checked(repo, *command, timeout=LIMIT, tail=True)
                await disk_work(self.state.run, f'UPDATE backup_repositories SET {field}=? WHERE id=?',
                                self.clock(), repo['id'])

    def next_run(self, plan, now=None):
        if plan['retry_at'] is not None:
            now = self.clock() if now is None else now
            monotonic = self.monotonic()
            stored, deadline = self.retries.get(plan['id'], (None, None))
            if stored != plan['retry_at']:
                deadline = monotonic + min(RETRY + 60, max(0, plan['retry_at'] - now))
                self.retries[plan['id']] = plan['retry_at'], deadline
            return now + max(0, deadline - monotonic)
        if plan['id'] in self.interrupted or plan['next'] <= self.started:
            return self.started + 300
        return plan['next']

    async def scheduler(self):
        while True:
            self.changed.clear()
            wait = None
            now = self.clock()
            plans = await disk_work(self.plans)
            for plan in plans:
                await self.check_overdue(plan, now)
            for plan in sorted(plans, key=lambda row: self.next_run(row, now)):
                due = self.next_run(plan, now)
                if due <= now:
                    async with self.repository_lock:
                        if self.jobs.closing:
                            return
                        if self.jobs.long_tasks:
                            wait = 5
                        else:
                            try:
                                await self.enqueue(plan['id'], None, scheduled=True)
                            except ApiError as error:
                                if self.jobs.closing:
                                    return
                                if error.code == 'not_found':
                                    self.changed.set()
                                else:  # Another operation, such as a core update, holds the slot.
                                    wait = 60
                    break
                wait = max(0, due - now)
                break
            try:
                if wait is None:
                    await self.changed.wait()
                else:
                    # An operating system clock correction does not wake an asyncio timer.
                    await asyncio.wait_for(self.changed.wait(), min(wait, 300))
            except TimeoutError:
                pass

    async def check_overdue(self, plan, now):
        baseline = plan['last_good'] if plan['last_good'] is not None else plan['created']
        days = int((now - baseline) // DAY)
        limit = json.loads(plan['spec']).get('overdue_days', 3)
        if days >= limit:
            await self.alerts.set('backup_overdue', plan['id'], 'warning',
                                  'A backup plan is overdue', {'days': days, 'limit': limit})

    @staticmethod
    def snapshot_id(identifier):
        if not SNAPSHOT.fullmatch(identifier):
            raise bad('Invalid snapshot ID')
        return identifier

    async def snapshots(self, identifier):
        repo = await disk_work(self.repo, identifier)
        try:
            rows = json.loads(await self.checked(repo, 'snapshots', '--json'))
            return {'snapshots': [self.snapshot_info(row) for row in reversed(rows or [])
                                   if SNAPSHOT.fullmatch(row.get('id', ''))]}
        except (TypeError, AttributeError, ValueError):
            raise ApiError(502, 'restic_failed', 'Restic returned invalid snapshot information') from None

    def snapshot_info(self, row):
        tags = row.get('tags') or []
        paths = row.get('paths') or []
        filenames = {name for name, _ in DUMPS.values()}
        archive = None
        if any(tag.startswith('container:') for tag in tags) and len(paths) == 1:
            filename = PurePosixPath(paths[0]).name
            if filename in filenames or re.fullmatch(r'mount-\d+\.tar', filename):
                archive = filename
        mount = next((tag[6:] for tag in tags if tag.startswith('mount:')), None)
        try:
            mount = str(snapshot_path(base64.urlsafe_b64decode(mount).decode())) if mount else None
        except (ApiError, ValueError):
            mount = None
        return dict(id=row['id'], time=row['time'], paths=paths, archive=archive, mount=mount,
                    warning=('backup_unverified' if any(tag.startswith('pending:') for tag in tags)
                             else 'unknown_database' if 'unknown_database' in tags
                             else 'live_database_copy' if 'live_database_copy' in tags else None))

    async def snapshot_files(self, identifier, snapshot, path):
        snapshot, path = self.snapshot_id(snapshot), snapshot_path(path)
        repo = await disk_work(self.repo, identifier)
        output = await self.checked(repo, 'ls', '--json', snapshot, '--', str(path))
        entries = []
        try:
            for line in output.splitlines():
                row = json.loads(line)
                if (row.get('message_type') or row.get('struct_type')) != 'node':
                    continue
                try:
                    node = snapshot_path(row['path'])
                except ApiError:
                    continue
                if node != path and node.parent == path:
                    entries.append(dict(path=str(node), name=node.name, type=row['type'], size=row.get('size')))
        except (ValueError, TypeError, KeyError):
            raise ApiError(502, 'restic_failed', 'Restic returned invalid snapshot files') from None
        return {'files': entries}

    async def restore(self, identifier, snapshot, data, device):
        fields(data, 'folder')
        snapshot = self.snapshot_id(snapshot)
        async def work(job):
            self.jobs.progress(job, 'Checking restore size and free space')
            output = await self.checked(repo, 'stats', '--json', '--mode', 'restore-size', snapshot, timeout=LIMIT)
            try:
                size = json.loads(output)['total_size']
                if type(size) is not int or size < 0:
                    raise ValueError
            except (TypeError, KeyError, ValueError):
                raise ApiError(502, 'restic_failed', 'Restic could not determine the restore size') from None
            if (await disk_work(shutil.disk_usage, folder)).free < size:
                raise ApiError(409, 'no_space', 'There is not enough free space to restore this snapshot')
            self.jobs.progress(job, 'Restoring files to a new folder')
            async with disk_context(self.restore_folder(folder, snapshot)) as (target, anchored):
                await self.checked(repo, 'restore', snapshot, '--overwrite', 'never', '--target', anchored,
                                   timeout=LIMIT, tail=True)
            return 0, str(target)

        async with self.repository_lock:
            repo, folder = await disk_work(self.restore_inputs, identifier, data.get('folder'))
            return self.jobs.submit(None, 'backup.restore', identifier, device, work, key=('backup', identifier),
                                    timeout=LIMIT, long=True)

    def restore_inputs(self, identifier, raw):
        repo = self.repo(identifier)
        folder = self.destination(raw, reveal=True)
        if (any(folder.is_relative_to(location) for location in self.local_repositories())
                or self.config.backup_store is not None and folder.is_relative_to(self.config.backup_store)):
            raise ApiError(409, 'repository_overlap', 'Restore into a folder outside the repository')
        return repo, folder

    @staticmethod
    @contextmanager
    def restore_folder(folder, snapshot):
        with directory(folder) as parent:
            for index in range(1, 1001):
                name = f'restore-{snapshot[:8]}' + (f'-{index}' if index > 1 else '')
                target = folder / name
                try:
                    os.mkdir(name if parent is not None else target, mode=0o700, dir_fd=parent)
                except FileExistsError:
                    continue
                break
            else:
                raise ApiError(409, 'restore_folder_taken', 'A new restore folder could not be created')
            if parent is None:
                yield target, str(target)
            else:
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
                try:
                    yield target, f'/proc/{os.getpid()}/fd/{fd}/.'
                finally:
                    os.close(fd)
