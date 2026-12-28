"""Locally published and public releases, and core update coordination."""
import asyncio
import base64
import json
import logging
import os
import random
import re
import secrets
import shutil
import sys
import tempfile
import time
from contextlib import asynccontextmanager, contextmanager
from pathlib import Path
from urllib.parse import urljoin

from aiohttp import ClientError, ClientSession, ClientTimeout, DummyCookieJar
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, utils

from . import VERSION, updater
from .config import config_path, update_url
from .errors import ApiError, bad, missing
from .files import disk_work
from .process import run

NAMES = {'core': 'pitocore-{version}-py3-none-any.whl',
         'android': 'PitoCORE.apk', 'windows': 'PitoCORE-windows.zip'}
MAX_MANIFEST = 16 * 1024
UNIT = 'pitocore-update.service'
RELEASE_SCAN_SECONDS = 180
RECOVERY_SECONDS = 60
QUEUE_GRACE = 30
PUBLIC_INTERVAL = 6 * 3600
PUBLIC_JITTER = 180
CHECK_TIMEOUT = 5
CHECK_COOLDOWN = 60
WHEEL_TIMEOUT = 120
PUBLIC_POINT = '3cbsKavBNjwmGSS34MCDmOEy6yUtC0kyRllJnanu1dDByzX3cGahfDgzskQetfp821hbS3UP0uuKgWeUQA6YWw=='
LOG = logging.getLogger(__name__)


class SourceSizeError(ValueError):
    pass


def version(value):
    if not isinstance(value, str) or not re.fullmatch(r'(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}', value):
        raise ValueError('Expected a version in x.y.z format')
    return tuple(map(int, value.split('.')))


def small_file(path, limit):
    if path.is_symlink() or not path.is_file():
        raise ValueError('A release file is missing or is not a regular file')
    with path.open('rb') as handle:
        data = handle.read(limit + 1)
    if len(data) > limit:
        raise ValueError('A release metadata file exceeds its size limit')
    return data


def read_release(folder):
    manifest = small_file(folder / 'release.json', MAX_MANIFEST)
    signature = small_file(folder / 'release.sig', 64)
    if len(signature) != 64:
        raise ValueError('Expected a 64-byte release signature')
    return parse_manifest(manifest), manifest, signature


def parse_manifest(manifest):
    try:
        data = json.loads(manifest.decode('utf-8'))
    except (ValueError, RecursionError):
        raise ValueError('Invalid release manifest') from None
    if not isinstance(data, dict) or set(data) != {'version', 'notes', 'files'}:
        raise ValueError('Invalid release manifest fields')
    release = data['version']
    version(release)
    if not isinstance(data['notes'], str) or not isinstance(data['files'], dict) or not data['files']:
        raise ValueError('Expected release notes and at least one file')
    for kind, item in data['files'].items():
        if (kind not in NAMES or not isinstance(item, dict) or set(item) != {'name', 'size', 'sha256'}
                or item['name'] != NAMES[kind].format(version=release)
                or type(item['size']) is not int or item['size'] <= 0
                or not isinstance(item['sha256'], str) or not re.fullmatch(r'[0-9a-f]{64}', item['sha256'])):
            raise ValueError('Invalid release file metadata')
    return data


def verify_release(manifest, signature):
    if len(signature) != 64:
        raise InvalidSignature
    key = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), b'\x04' + base64.b64decode(PUBLIC_POINT))
    r = int.from_bytes(signature[:32], 'big')
    s = int.from_bytes(signature[32:], 'big')
    key.verify(utils.encode_dss_signature(r, s), manifest, ec.ECDSA(hashes.SHA256()))


@asynccontextmanager
async def source_response(session, url):
    for _ in range(6):
        async with session.get(url, allow_redirects=False) as response:
            if response.status in (301, 302, 303, 307, 308):
                location = response.headers.get('Location')
                if not location:
                    raise ValueError('The release redirect has no location')
                url = update_url(urljoin(url, location), redirect=True)
            elif response.status in (200, 404):
                yield response
                return
            else:
                raise ValueError('The release source returned an unexpected status')
    raise ValueError('The release source redirected too many times')


def source_session():
    return ClientSession(timeout=ClientTimeout(total=None, sock_connect=5, sock_read=10),
                         auto_decompress=False, cookie_jar=DummyCookieJar(),
                         headers={'User-Agent': 'PitoCORE', 'Accept-Encoding': 'identity'})


async def read_source(session, url, limit, write):
    async with source_response(session, url) as response:
        if response.status == 404:
            return None
        if response.content_length is not None and response.content_length > limit:
            raise SourceSizeError('The release file exceeds its size limit')
        count = 0
        while chunk := await response.content.read(min(64 * 1024, limit - count + 1)):
            count += len(chunk)
            if count > limit:
                raise SourceSizeError('The release file exceeds its size limit')
            write(chunk)
        return count


def releases(root):
    found = []
    if root.is_dir():
        for folder in root.iterdir():
            if folder.is_symlink() or not folder.is_dir():
                continue
            try:
                key = version(folder.name)
                data, manifest, signature = read_release(folder)
                if data['version'] == folder.name:
                    found.append((key, data, manifest, signature))
            except (OSError, ValueError):
                continue
    return sorted(found, key=lambda row: row[0], reverse=True)


def add_release(root, folder):
    data, manifest, signature = read_release(folder)
    release = data['version']
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    target = root / release
    if target.exists():
        raise ValueError('This release version already exists')
    with tempfile.TemporaryDirectory(prefix='.staging-', dir=root) as staging:
        stage = Path(staging)
        for kind, item in data['files'].items():
            name = NAMES[kind].format(version=release)
            source = folder / name
            if source.is_symlink() or not source.is_file() or source.stat().st_size != item['size']:
                raise ValueError('A release file is missing or has the wrong size')
            shutil.copyfile(source, stage / name)
            if not updater.matches(stage / name, item['size'], item['sha256']):
                raise ValueError('A release file has the wrong size or SHA-256')
        (stage / 'release.json').write_bytes(manifest)
        (stage / 'release.sig').write_bytes(signature)
        try:
            stage.rename(target)
        except OSError:
            if target.exists():
                raise ValueError('This release version already exists') from None
            raise
    for _, old, _, _ in releases(root)[3:]:
        shutil.rmtree(root / old['version'], ignore_errors=True)
    return release


class Updates:
    def __init__(self, config, alerts, jobs, runner=run, clock=time.monotonic, wall=time.time, *, loopback=False,
                 events=None):
        self.config, self.alerts, self.run = config, alerts, runner
        self.jobs, self.clock, self.wall = jobs, clock, wall
        self.events = events
        self.folder = config.data_dir / 'updates'
        self.root = config.data_dir / 'releases'
        self.windows = sys.platform == 'win32'
        self.lock = asyncio.Lock()
        self.app_resume_lock = asyncio.Lock()
        self.scan_lock = asyncio.Lock()
        self.public_lock = asyncio.Lock()
        self.problem_lock = asyncio.Lock()
        self.problem_due = float('-inf')
        self.last_problem = self.failed_status = None
        self.update_status = {}
        self.scan_due = float('-inf')
        self.recover_due = float('-inf')
        self.windows_recovery_due = float('-inf')
        self.check_due = float('-inf')
        self.public_due = self.clock() + random.uniform(0, PUBLIC_JITTER)
        self.source = update_url(config.update_source, loopback=loopback).rstrip('/') if config.update_source else ''
        self.public = None
        self.public_release = None
        self.bad_signature_logged = False
        self.queue_seen = None
        self.app_refresh_attempt = None
        self.scan_stamp = None
        self.rows = []
        from .app_update import AppUpdate

        self.app = AppUpdate(self)
        jobs.admit = self.admit_job

    @contextmanager
    def admit_job(self):
        try:
            with updater.job_gate(self.folder, exclusive=False):
                if updater.status(self.folder).get('state') == 'updating':
                    raise ApiError(409, 'update_running', 'Wait for the core update to finish before starting a job')
                yield
        except BlockingIOError:
            raise ApiError(409, 'update_running', 'Wait for the core update to finish before starting a job') from None

    def _platform_problem(self):
        if not self.windows and sys.platform != 'linux':
            return 'linux_required'
        if sys.prefix == sys.base_prefix:
            return 'windows_setup_required' if self.windows else 'venv_required'
        env = Path(sys.prefix).resolve()
        if self.config.data_dir.is_relative_to(env) or env.is_relative_to(self.config.data_dir):
            return 'separate_data_required'
        if self.windows and os.environ.get('PITOCORE_CONFIG'):
            return 'windows_setup_mismatch'
        return None

    def _windows_install(self):
        return updater.windows_install(Path(sys.prefix).resolve(), self.config.port, sys._base_executable)

    async def installation_problem(self, status=None, *, fresh=False):
        async with self.problem_lock:
            failed = status if status and status.get('state') in ('failed', 'rolled_back') else None
            if fresh or self.clock() >= self.problem_due or failed != self.failed_status:
                self.last_problem = await self.problem()
                self.problem_due = self.clock() + 600
                self.failed_status = failed
            return self.last_problem

    async def problem(self):
        if problem := self._platform_problem():
            return problem
        if self.windows:
            try:
                windows = await asyncio.to_thread(self._windows_install)
                if await asyncio.to_thread(updater.windows_task, windows, 'inspect'):
                    return None
                return 'windows_task_required'
            except FileNotFoundError:
                return 'windows_setup_required'
            except (OSError, ValueError, KeyError):
                return 'windows_setup_mismatch'
        try:
            code, pid = await self.run('systemctl', '--user', 'show', 'pitocore.service', '-p', 'MainPID',
                                       '--value', timeout=5)
            if code == 0 and pid.strip() == str(os.getpid()):
                return None
        except ApiError:
            pass
        return 'systemd_required'

    @staticmethod
    def _core(rows):
        return next((data for _, data, _, _ in rows if 'core' in data['files']), None)

    def _offer(self):
        local = self._core(self.rows)
        if self.public and (not local or version(self.public['version']) > version(local['version'])):
            return self.public, 'public'
        return (local, 'local') if local else (None, None)

    def _release_stamp(self):
        try:
            info = self.root.stat()
            return info.st_ino, info.st_mtime_ns
        except FileNotFoundError:
            return None

    async def scan(self, *, requested=False):
        if not requested and self.clock() < self.scan_due:
            return self.rows
        async with self.scan_lock:
            stamp = await asyncio.to_thread(self._release_stamp)
            if stamp != self.scan_stamp or self.clock() >= self.scan_due:
                self.scan_due = self.clock() + RELEASE_SCAN_SECONDS
                self.rows = await asyncio.to_thread(releases, self.root)
                self.scan_stamp = stamp
                await self.alert()
            return self.rows

    async def _fetch_release(self):
        base = self.source + '/latest/download/'
        async with asyncio.timeout(CHECK_TIMEOUT), source_session() as session:
            manifest, signature = bytearray(), bytearray()
            if await read_source(session, base + 'release.json', MAX_MANIFEST, manifest.extend) is None:
                return None
            try:
                if await read_source(session, base + 'release.sig', 64, signature.extend) is None:
                    return None
            except SourceSizeError:
                raise InvalidSignature from None
            verify_release(bytes(manifest), signature)
            return parse_manifest(manifest), bytes(manifest), bytes(signature)

    async def refresh(self, *, requested=False):
        if not self.source or not requested and self.clock() < self.public_due:
            return
        joined = self.public_lock.locked()
        async with self.public_lock:
            if joined or not requested and self.clock() < self.public_due:
                return
            self.public_due = self.clock() + PUBLIC_INTERVAL + random.uniform(0, PUBLIC_JITTER)
            try:
                public = await self._fetch_release()
            except InvalidSignature:
                if not self.bad_signature_logged:
                    LOG.warning('The public release signature is invalid')
                    self.bad_signature_logged = True
                public = None
            except (ClientError, OSError, ValueError):
                return
            async with self.scan_lock:
                old = self.public_release
                self.public_release = public
                self.public = public[0] if public and 'core' in public[0]['files'] else None
                await self.alert(app_change=self.windows and old != public and any(
                    row and 'windows' in row[0]['files'] for row in (old, public)))

    async def alert(self, *, app_change=False):
        self.announce(app_change=app_change)
        core, _ = self._offer()
        if core and version(core['version']) > version(VERSION):
            await self.alerts.set('core_update', 'core', 'info', 'A core update is available',
                                  {'version': core['version']})
        else:
            await self.alerts.clear('core_update', 'core')

    def announce(self, *, app_change=False):
        if self.events is None:
            return
        core, source = self._offer()
        versions = [row[1]['version'] for row in self.rows]
        data = {
            'releases': versions, 'core': core['version'] if core else None, 'source': source,
            'state': self.update_status.get('state'), 'finished': self.update_status.get('finished'),
            'app_state': self.app.state.get('state'), 'app_finished': self.app.state.get('finished'),
        }
        if app_change and self.events.snapshots.get('updates') == (None, data):
            self.events.publish('updates', data)
        else:
            self.events.publish('updates', data, snapshot=True)

    async def get(self, platform=None):
        if platform not in (None, 'android', 'windows'):
            raise bad('platform must be android or windows')
        rows, status = await asyncio.gather(self.scan(requested=True), self.recover())
        core, source = self._offer()
        problem = await self.installation_problem(status)
        available = core['version'] if core and version(core['version']) > version(VERSION) else None
        result = {'core': dict(version=VERSION, available=available, notes=core['notes'] if available else None,
                               source=source if available else None,
                               can_update=problem is None, problem=problem, state=status.get('state'),
                               error=status.get('error'), finished=status.get('finished')),
                  'app': {'android': None, 'windows': None}, 'release': None, 'signature': None,
                  'windows_app': await self.app.status()}
        for _, data, manifest, sig in rows:
            for kind in result['app']:
                item = data['files'].get(kind)
                if item and result['app'][kind] is None:
                    result['app'][kind] = dict(version=data['version'], size=item['size'],
                                               sha256=item['sha256'], notes=data['notes'])
            if result['release'] is None and any(kind in data['files'] for kind in (('android', 'windows') if
                                                                                   platform is None else (platform,))):
                result.update(release=base64.b64encode(manifest).decode(), signature=base64.b64encode(sig).decode())
        return result

    async def check(self, platform=None):
        if platform not in (None, 'android', 'windows'):
            raise bad('platform must be android or windows')
        if self.clock() < self.check_due:
            raise ApiError(429, 'busy', 'Wait before checking for updates again')
        self.check_due = self.clock() + CHECK_COOLDOWN
        await self.refresh(requested=True)
        return await self.get(platform)

    async def _fetch_wheel(self, data, path):
        item = data['files']['core']
        url = f"{self.source}/download/v{data['version']}/{item['name']}"
        async with asyncio.timeout(WHEEL_TIMEOUT), source_session() as session:
            with path.open('xb') as handle:
                count = await read_source(session, url, item['size'], handle.write)
            if count != item['size'] or not await disk_work(updater.matches, path, item['size'], item['sha256']):
                raise ValueError('The public core wheel does not match the release')

    @contextmanager
    def download(self, platform, requested):
        try:
            if requested is not None:
                version(requested)
        except ValueError as error:
            raise bad(str(error)) from None
        if requested is None:
            release = next((data for _, data, _, _ in self.rows if platform in data['files']), None)
        else:
            release = self._published(requested)
        if platform not in ('android', 'windows') or not release or platform not in release['files']:
            raise missing('This app release is not available')
        name = NAMES[platform]
        try:
            handle = (self.root / release['version'] / name).open('rb')
        except OSError:
            raise missing('This app release is not available') from None
        with handle:
            yield name, handle, os.fstat(handle.fileno()).st_size

    def _published(self, requested):
        folder = self.root / requested
        try:
            if not folder.is_symlink():
                data, _, _ = read_release(folder)
                if data['version'] == requested:
                    return data
        except (OSError, ValueError):
            pass
        return None

    def _stage(self, data, machine_id, public_wheel=None, windows=None, app_device=None):
        self.folder.mkdir(mode=0o700, exist_ok=True)
        name = NAMES['core'].format(version=data['version'])
        item = data['files']['core']
        job = dict(version=data['version'], wheel=name, size=item['size'], sha256=item['sha256'],
                   env=str(Path(sys.prefix).resolve()), port=self.config.port, machine=machine_id,
                   config=str(config_path().expanduser().resolve()), pid=os.getpid(), previous=VERSION)
        if windows:
            job['windows'] = windows
        with updater.worker_gate(self.folder):
            if public_wheel is None:
                shutil.copyfile(self.root / data['version'] / name, self.folder / name)
            else:
                public_wheel.replace(self.folder / name)
            shutil.copyfile(updater.__file__, self.folder / 'updater.py.tmp')
            (self.folder / 'updater.py.tmp').replace(self.folder / 'updater.py')
            updater.write(self.folder / 'job.json', job)
            if app_device is not None:
                from .app_update import AppError

                try:
                    installed = self.app.installed()
                except (AppError, OSError, ValueError):
                    installed = None
                if installed and version(installed[1]) < version(data['version']):
                    with self.app.gate():
                        try:
                            latest = self.app._load()
                        except (AppError, OSError, ValueError):
                            raise ApiError(409, 'update_unsupported', 'The app update journal cannot be read') from None
                        if latest.get('state') == 'updating' or latest.get('transaction') is not None:
                            raise ApiError(409, 'update_running', 'A previous Windows app update needs recovery')
                        attempt = secrets.token_hex(16)
                        queue = dict(state='queued', version=data['version'], device=app_device,
                                     attempt=attempt, queued=self.wall(), step=None, error=None, finished=None)
                        updater.record(self.folder, 'updating', 'queued', attempt=attempt)
                        try:
                            self.app._write(queue)
                        except OSError:
                            updater.record(self.folder, 'failed', 'queued', 'The app update could not be queued')
                            raise
                    return queue
            updater.record(self.folder, 'updating', 'queued')

    async def _launch(self, mode):
        if self.windows:
            try:
                await disk_work(updater.windows_detach, self.folder, mode,
                                str(Path(sys._base_executable).with_name('pythonw.exe')))
            except (OSError, ValueError):
                raise ApiError(503, 'updater_unavailable', 'The Windows updater could not be started') from None
            return
        args = [sys._base_executable, '-I', str(self.folder / 'updater.py'), str(self.folder)]
        recovery = ':' + ' '.join(json.dumps(arg.replace('%', '%%'), ensure_ascii=False) for arg in (*args, 'recover'))
        # systemd before 254 has no --expand-environment=no, so "$" is escaped instead.
        code, _ = await self.run('systemd-run', '--user', '--collect', '--quiet', '--unit=' + UNIT,
                                 '--property=Type=exec',
                                 '--property=ExecStopPost=' + recovery, '--property=TimeoutStopSec=240',
                                 *(arg.replace('$', '$$') for arg in args), mode, timeout=15)
        if code:
            raise ApiError(503, 'updater_unavailable', 'The systemd updater could not be started')

    async def start_app(self, requested, device):
        from .app_update import AppError, bundle

        unsupported = ApiError(409, 'update_unsupported', 'A safe Windows app installation is required')
        if not self.windows:
            raise unsupported
        async with self.lock:
            if self.app.queued or self.app.active or self.app.interrupted:
                raise ApiError(409, 'update_running', 'A Windows app update is already running')
            current = await disk_work(updater.status, self.folder)
            if current.get('state') == 'updating' or current.get('scratch'):
                raise ApiError(409, 'jobs_running', 'Wait for the core update to finish')
            await self.scan(requested=True)
            try:
                installed = await disk_work(self.app.installed)
                if installed is None:
                    raise unsupported
                await disk_work(bundle, installed[0].parent)
            except (AppError, OSError, ValueError):
                raise unsupported from None
            choice = self.app.offer(installed[1])
            if choice is None or choice[0][0]['version'] != requested:
                raise ApiError(409, 'release_changed', 'This Windows app release is no longer available for update')
            return self.app.submit(installed, choice, device)

    async def start(self, requested, machine_id, *, device=None):
        try:
            wanted = version(requested)
        except ValueError as error:
            raise bad(str(error)) from None
        async with self.lock:
            if self.app.active or self.app.interrupted:
                raise ApiError(409, 'jobs_running', updater.JOBS_RUNNING)
            if await self.installation_problem(fresh=True):
                message = ('Core updates require the recorded Windows setup and its running sign-in task'
                           if self.windows else 'Core updates require a Linux systemd user service and virtual environment')
                raise ApiError(409, 'update_unsupported', message)
            current = await self._recover()
            if current.get('state') == 'updating':
                raise ApiError(409, 'update_running', 'A core update is already running')
            if current.get('scratch'):
                raise ApiError(409, 'update_recovery_needed', 'Resolve the previous update before starting another')
            if self.jobs.tasks:
                raise ApiError(409, 'jobs_running', updater.JOBS_RUNNING)
            await self.scan(requested=True)
            release, source = self._offer()
            if not release or release['version'] != requested or wanted <= version(VERSION):
                raise ApiError(409, 'release_changed', 'This core release is no longer available for update')
            if source == 'local' and await asyncio.to_thread(self._published, requested) != release:
                raise ApiError(409, 'release_changed', 'This core release is no longer available for update')
            try:
                if source == 'public':
                    self.folder.mkdir(mode=0o700, exist_ok=True)
                    with tempfile.TemporaryDirectory(prefix='.download-', dir=self.folder) as temporary:
                        wheel = Path(temporary) / release['files']['core']['name']
                        await self._fetch_wheel(release, wheel)
                        await self.scan(requested=True)
                        if self._offer() != (release, source):
                            raise ApiError(409, 'release_changed', 'This core release is no longer available for update')
                        await self._queue(release, machine_id, wheel, device)
                else:
                    await self._queue(release, machine_id, None, device)
                await self._launch('apply')
            except BlockingIOError:
                raise ApiError(409, 'jobs_running', updater.JOBS_RUNNING) from None
            except (ClientError, OSError, ValueError):
                raise ApiError(503, 'update_stage_failed', 'The core update could not be staged') from None
            except ApiError as error:
                if error.code == 'updater_unavailable':
                    await disk_work(self._failed_launch, error.message)
                # A timeout leaves the queued state intact. The unit may already own it.
                raise
            self.update_status = {'state': 'updating'}
            self.announce()
            return {'state': 'updating', 'version': requested}

    async def _queue(self, release, machine_id, wheel, device):
        windows = await asyncio.to_thread(self._windows_install) if self.windows else None
        if self.jobs.tasks:
            raise ApiError(409, 'jobs_running', updater.JOBS_RUNNING)
        app_device = {key: device[key] for key in ('id', 'name')} if self.windows and device else None
        with updater.job_gate(self.folder, exclusive=True):
            queue = await disk_work(self._stage, release, machine_id, wheel, windows, app_device)
        if queue is not None:
            self.app.state = queue
            self.announce()

    def _app_core_result(self, queue):
        from .app_update import QUEUE_SECONDS

        current = updater.status(self.folder)
        if self.wall() - queue['queued'] > QUEUE_SECONDS or current.get('attempt') != queue['attempt']:
            return 'failed'
        if current.get('state') == 'done' and VERSION != queue['version']:
            return 'failed'
        return current.get('state')

    async def resume_app(self):
        from .app_update import AppError, bundle

        if not self.windows or not self.app.queued or self.app_resume_lock.locked():
            return
        async with self.app_resume_lock:
            queue = self.app.state
            result = await disk_work(self._app_core_result, queue)
            if result in ('failed', 'rolled_back'):
                try:
                    self.app.finish_queue(queue, 'core_failed')
                except BlockingIOError:
                    pass
                return
            if result != 'done':
                return  # The new core starts serving before the worker writes its final outcome.
            try:
                with updater.job_gate(self.folder, exclusive=False):
                    pass
            except BlockingIOError:
                return

            state = self.jobs.state
            device = queue['device']
            requested = queue['version']

            def allowed():
                paired = state.device(device['id'])
                return paired is not None and {'control', 'terminal'}.issubset(paired['permissions'])

            error = None
            if not await disk_work(allowed):
                error = 'app_denied'
            else:
                try:
                    installed = await disk_work(self.app.installed)
                    if installed is None or version(installed[1]) >= version(requested):
                        raise AppError('app_busy')
                    await disk_work(bundle, installed[0].parent)
                    await disk_work(self.app.busy, installed[0].parent)
                except (AppError, OSError, ValueError):
                    error = 'app_busy'
                else:
                    try:
                        await self.scan(requested=True)
                        choice = self.app.offer(installed[1])
                        if (self.source and self.app_refresh_attempt != queue['attempt']
                                and (choice is None or version(choice[0][0]['version']) < version(requested))):
                            self.app_refresh_attempt = queue['attempt']
                            await self.refresh(requested=True)
                            choice = self.app.offer(installed[1])
                    except (OSError, ValueError):
                        choice = None
                    if choice is None or choice[0][0]['version'] != requested:
                        error = 'app_download'

            try:
                with updater.job_gate(self.folder, exclusive=False), state.lock:
                    result = self._app_core_result(queue)
                    if result in ('failed', 'rolled_back'):
                        error = 'core_failed'
                    elif result != 'done':
                        return
                    elif not allowed():
                        error = 'app_denied'
                    if error:
                        self.app.finish_queue(queue, error)
                    else:
                        try:
                            self.app.submit(installed, choice, device, queue=queue)
                        except ApiError:
                            self.app.finish_queue(queue, 'app_busy')
            except BlockingIOError:
                pass

    def _failed_launch(self, error):
        try:
            with updater.worker_gate(self.folder):
                current = updater.status(self.folder)
                if current.get('state') == 'updating' and current.get('step') == 'queued':
                    updater.record(self.folder, 'failed', 'queued', error)
        except BlockingIOError:
            pass

    async def recover_periodic(self):
        if self.clock() >= self.recover_due:
            await self.recover()

    async def recover(self):
        if self.lock.locked():
            return await asyncio.to_thread(updater.status, self.folder)
        async with self.lock:
            self.update_status = await self._recover()
            self.announce()
            return self.update_status

    def _clean_finished(self):
        try:
            with updater.worker_gate(self.folder):
                status = updater.status(self.folder)
                if status.get('step') == 'finished' and status.get('scratch'):
                    job = json.loads((self.folder / 'job.json').read_text('utf-8'))
                    updater.cleanup(self.folder, job, status['scratch'])
        except BlockingIOError:
            pass

    async def _recover(self):
        self.recover_due = self.clock() + RECOVERY_SECONDS
        status = await asyncio.to_thread(updater.status, self.folder)
        if self._platform_problem():
            return status
        if status.get('state') != 'updating':
            self.queue_seen = None
            if status.get('step') == 'finished' and status.get('scratch'):
                await disk_work(self._clean_finished)
                return await asyncio.to_thread(updater.status, self.folder)
            return status
        if status.get('step') == 'queued':
            queued = status.get('queued')
            if self.queue_seen is None or self.queue_seen[0] != queued:
                self.queue_seen = queued, self.clock()
            recent = queued is None or self.wall() - queued < QUEUE_GRACE
            if recent and self.clock() - self.queue_seen[1] < QUEUE_GRACE:
                return status
        else:
            self.queue_seen = None
        if self.jobs.tasks:
            return status
        try:
            if self.windows:
                if self.clock() < self.windows_recovery_due:
                    return status
                with updater.worker_gate(self.folder):
                    updating = updater.status(self.folder).get('state') == 'updating'
                if updating:
                    self.windows_recovery_due = self.clock() + QUEUE_GRACE
                    await self._launch('recover')
                return await asyncio.to_thread(updater.status, self.folder)
            code, output = await self.run('systemctl', '--user', 'show', UNIT, '-p', 'ActiveState', '-p', 'LoadState',
                                          timeout=5)
            fields = dict(line.split('=', 1) for line in output.splitlines() if '=' in line)
            if fields.get('LoadState') == 'not-found' or code == 0 and fields.get('ActiveState') in ('inactive', 'failed'):
                await self._launch('recover')
        except (ApiError, BlockingIOError):
            pass
        return await asyncio.to_thread(updater.status, self.folder)
