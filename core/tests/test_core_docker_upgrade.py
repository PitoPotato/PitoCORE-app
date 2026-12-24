import asyncio
import json
import os
import shutil
import sys
import tempfile
from contextlib import nullcontext
from datetime import datetime, timedelta
from pathlib import Path
from unittest import IsolatedAsyncioTestCase, skipUnless

from pitocore.alerts import Alerts
from pitocore.backups import Backups, next_slot
from pitocore.config import Config
from pitocore.docker import COMPOSE, Docker
from pitocore.docker_compose import Compose
from pitocore.docker_update import DockerUpdate
from pitocore.errors import ApiError
from pitocore.events import Events
from pitocore.files import Files
from pitocore.http import CORE
from pitocore.image_updates import ImageUpdates
from pitocore.jobs import Jobs
from pitocore.process import run
from pitocore.services import Services
from pitocore.state import State
from test_core_auth import CoreTest
from test_core_docker import FakeDocker, IMAGE, INSTANCE, SERVICE, container, json_rows

NEW = 'sha256:' + 'a' * 64
OLD_DIGEST, NEW_DIGEST, INDEX = ('sha256:' + character * 64 for character in 'bcd')
SNAPSHOT = 'e' * 64


class UpgradeDockerFake(FakeDocker):
    def __init__(self, folder):
        file = folder / 'compose.yaml'
        file.write_text('services: {}', encoding='utf-8')
        super().__init__([file], folder, [])
        self.items['app']['Config']['Healthcheck'] = {'Test': ['CMD', 'true']}
        self.image = 'busybox'
        self.images = {IMAGE: self.image_meta(IMAGE, OLD_DIGEST), NEW: self.image_meta(NEW, NEW_DIGEST)}
        self.tags = {'docker.io/library/busybox:latest': IMAGE}
        self.remote = {}
        self.registries = []
        self.pulled = NEW
        self.updated_health = 'healthy'
        self.rollback_health = 'healthy'
        self.registry_answers = True
        self.buildx = True
        self.replica_count = 1
        self.during_up = None
        self.read_errors = []
        self.offline_image = None
        self.restic = []
        self.initialized = False
        self.backup_exit = 0
        self.folder_size = 42
        self.fake_error = ''
        self.live_restic = False
        self.fake_state = folder / 'restic-state.json'

    def image_meta(self, image, digest):
        return dict(Id=image, RepoDigests=[self.image.split(':')[0] + '@' + digest], Os='linux', Architecture='amd64')

    def set_image(self, image):
        self.image = image
        self.items['app']['Config']['Image'] = image
        self.tags = {'docker.io/library/' + image + ':latest': IMAGE}
        self.images = {IMAGE: self.image_meta(IMAGE, OLD_DIGEST), NEW: self.image_meta(NEW, NEW_DIGEST)}

    async def __call__(self, tool, *args, **options):
        if tool in ('restic', 'nice'):
            if self.live_restic:
                return await run(tool, *args, **options)
            args = args[args.index('restic') + 1:] if 'restic' in args else args
            self.restic.append((args, options))
            return await run(sys.executable, str(Path(__file__).with_name('fake_restic.py')),
                             str(self.fake_state), str(self.backup_exit), str(self.folder_size), *args, **options)
        _, _, *command = args
        if command and command[0] == 'exec' and 'command -v "$1"' in command:
            return (0, '/fixture/pg_dumpall') if command[-1] == 'pg_dumpall' else (1, '')
        if command[:3] == ['inspect', '--type', 'container'] and command[-1] == 'app' and '{{json .}}' in command:
            if self.items['app']['Image'] == self.offline_image:
                return 1, 'Cannot connect to the fixture daemon'
            if self.items['app']['Image'] == NEW and self.read_errors:
                error = self.read_errors.pop(0)
                if error == 'timeout':
                    raise ApiError(504, 'timeout', 'Fixture read timed out')
                return 1, 'Cannot connect to the fixture daemon'
        if command[:2] == ['buildx', 'version']:
            return (0, 'fixture buildx') if self.buildx else (1, 'unknown command')
        if command[:3] == ['buildx', 'imagetools', 'inspect']:
            reference = command[-1]
            self.registries.append(reference)
            if not self.registry_answers:
                return 1, 'fixture private registry diagnostics'
            return 0, json.dumps(self.remote.get(reference, {'digest': NEW_DIGEST}))
        if command[:3] == ['inspect', '--type', 'image']:
            images = [self.images.get(self.tags.get(ref, ref)) for ref in command[command.index('--') + 1:]]
            return (0, json_rows(images)) if all(images) else (1, 'No such image')
        if command[:2] == ['image', 'tag']:
            self.tags[command[-1]] = command[-2]
            return 0, ''
        if command[:2] == ['image', 'inspect']:
            return (0, self.tags[command[-1]]) if command[-1] in self.tags else (1, 'No such image')
        if command[:2] == ['image', 'rm']:
            self.tags.pop(command[-1], None)
            return 0, ''
        if command[0] == 'compose':
            self.calls.append((tuple(command), options))
            if 'config' in command:
                if '--quiet' in command:
                    return 0, self.warning
                return 0, json.dumps({'services': {'web': {'image': self.image, 'scale': self.replica_count}}})
            reference = 'docker.io/library/' + self.image + ':latest'
            if 'pull' in command:
                self.tags[reference] = self.pulled
                return 0, ''
            if 'up' in command:
                current = self.tags[reference]
                if self.during_up is not None:
                    self.during_up.set()
                    await asyncio.Future()
                item = self.items['app']
                item['Image'] = current
                item['Id'] = ('9' if current == NEW else '8') * 64
                item['State']['Health']['Status'] = self.updated_health if current == NEW else self.rollback_health
                return 0, ''
        return await super().__call__(tool, *args, **options)


class UpgradeFixture(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.config = Config.parse(dict(roots=[str(self.root)], data_dir=str(self.root / 'private'),
                                        docker=[dict(name='local', host='unix:///fixture', manage=True)]))
        self.source, = self.config.docker
        self.now = 1_800_000_000
        self.elapsed = 0
        self.state = State(self.config.data_dir, lambda: self.now)
        self.addCleanup(self.state.close)
        self.events = Events(None)
        self.alerts = Alerts(self.state, self.events, self.state.clock)
        self.fake = UpgradeDockerFake(self.root)
        self.files = Files(self.config)
        self.docker = Docker(Services(self.config, self.fake), self.files, self.events, self.state)
        self.addAsyncCleanup(self.docker.close)
        self.compose = Compose(self.docker)
        self.backups = Backups(self.config, self.files, self.docker, self.docker.jobs,
                               self.state, self.alerts, self.state.clock)
        self.images = ImageUpdates(self.docker, self.compose, self.state, self.alerts, self.backups, self.state.clock)
        self.update = DockerUpdate(self.docker, self.compose, self.state, self.alerts, self.backups,
                                   self.state.clock, lambda: self.elapsed, self.advance)
        self.device = {'id': None, 'name': 'Fixture'}
        self.repo_folder = self.root / 'repo'
        self.repo_folder.mkdir()
        self.saved = self.root / 'saved'
        self.saved.mkdir()

    async def advance(self, seconds):
        self.elapsed += seconds

    async def finish(self, job):
        task = self.docker.jobs.tasks.get(job['id'])
        if task is not None:
            await asyncio.wait_for(task, 30)
        return self.docker.jobs.job(job['id'], True, files=True)

    async def repository(self):
        result = await self.backups.add_repository(dict(name='Fixture repo', kind='folder', location=str(self.repo_folder)))
        repo, password = result['repository'], result['password']
        self.assertTrue(repo['same_disk'])
        self.assertFalse(repo['ready'])
        self.assertEqual(self.fake.restic, [])
        repo = await self.backups.confirm_repository(repo['id'], {'last4': password[-4:]})
        return repo, password

    async def plan(self, repo, **changes):
        data = dict(name='Fixture plan', repository=repo['id'], folders=[str(self.saved)], containers=[],
                    schedule=dict(frequency='daily', time='02:30'))
        return await self.backups.save_plan(data | changes)


class ImageUpgradeTests(UpgradeFixture):
    async def test_registry_same_new_multi_platform_pinned_local_and_two_tags(self):
        primary = 'docker.io/library/busybox:latest'
        self.fake.remote[primary] = {'digest': OLD_DIGEST}
        self.fake.items['second'] = container('second', '2' * 64, {})
        self.fake.items['second']['Config']['Image'] = 'busybox:next'
        self.fake.items['third'] = container('third', '3' * 64, {})
        self.fake.items['third']['Config']['Image'] = 'busybox@' + OLD_DIGEST
        self.fake.items['fourth'] = container('fourth', '4' * 64, {})
        self.fake.items['fourth']['Config']['Image'] = 'my-local-image'
        self.fake.items['fifth'] = container('fifth', '5' * 64, {})
        self.assertEqual(await self.images.check(), (0, 'Image check finished'))
        rows = {row['id'].rsplit(':', 1)[-1]: row for row in (await self.images.status())['containers']}
        self.assertEqual([rows[name]['state'] for name in ('app', 'second', 'third', 'fourth', 'fifth')],
                         ['current', 'available', 'pinned', 'local', 'current'])
        self.assertCountEqual(self.fake.registries, [primary, 'docker.io/library/busybox:next'])
        alert, = await self.alerts.active()
        self.assertEqual((alert['target'], alert['data']), ('local', {'containers': 1}))
        self.fake.remote[primary] = {'digest': INDEX, 'manifests': [
            {'digest': OLD_DIGEST, 'platform': {'os': 'linux', 'architecture': 'amd64'}},
            {'digest': NEW_DIGEST, 'platform': {'os': 'linux', 'architecture': 'arm64'}},
        ]}
        await self.images.check()
        app = (await self.images.status())['containers'][0]
        self.assertEqual((app['state'], app['current'], app['latest']), ('current', OLD_DIGEST, INDEX))
        self.fake.registry_answers = False
        await self.images.check()
        self.assertEqual((await self.images.status())['containers'][0]['reason'], 'registry_unavailable')
        self.fake.buildx = False
        await self.images.check()
        self.assertEqual((await self.images.status())['containers'][0]['reason'], 'buildx_unavailable')

    async def test_update_healthy_retains_tag_and_expires_it(self):
        job = await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device)
        row = await self.finish(job)
        self.assertEqual(row['state'], 'done', row['output'])
        self.assertIn('passed its health check', row['output'])
        pull = next(args for args, _ in self.fake.calls if 'pull' in args)
        up = next(args for args, _ in self.fake.calls if 'up' in args)
        self.assertEqual(pull[-2:], ('--', 'web'))
        self.assertIn('--no-deps', up)
        self.assertIn('--no-build', up)
        rollback, = [tag for tag in self.fake.tags if tag.startswith('pitocore-rollback/')]
        self.assertEqual(self.fake.tags[rollback], IMAGE)
        self.now += 14 * 86400
        await self.update.clean_tags(self.source)
        self.assertNotIn(rollback, self.fake.tags)

    async def test_same_image_skips_recreate_and_stable_run_without_health(self):
        self.fake.pulled = IMAGE
        row = await self.finish(await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device))
        self.assertIn('was not recreated', row['output'])
        self.assertFalse(any('up' in args for args, _ in self.fake.calls))
        self.fake.pulled = NEW
        del self.fake.items['app']['Config']['Healthcheck']
        row = await self.finish(await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device))
        self.assertIn('30 seconds without restarting', row['output'])
        self.assertEqual(self.elapsed, 30)
        self.assertEqual(sum(tag.startswith('pitocore-rollback/') for tag in self.fake.tags), 1)

    async def test_unhealthy_tries_rollback_and_reports_both_outcomes(self):
        for restored in (True, False):
            with self.subTest(restored=restored):
                self.fake.items['app']['Id'] = INSTANCE
                self.fake.items['app']['Image'] = IMAGE
                self.fake.updated_health = 'unhealthy'
                self.fake.rollback_health = 'healthy' if restored else 'unhealthy'
                row = await self.finish(await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device))
                self.assertEqual(row['state'], 'failed')
                self.assertIn('Docker reported no passing health check by the deadline.', row['output'])
                self.assertIn('running again' if restored else 'could not be restored', row['output'])
                alert, = await self.alerts.active()
                self.assertEqual(alert['kind'], 'image_update_failed')
                self.assertEqual(alert['data']['rolled_back'], restored)

    async def test_health_retries_read_errors_instead_of_rolling_back(self):
        self.fake.read_errors = ['timeout', 'daemon_down']
        row = await self.finish(await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device))
        self.assertEqual(row['state'], 'done', row['output'])
        self.assertIn('passed its health check', row['output'])
        self.assertEqual(sum('up' in args for args, _ in self.fake.calls), 1)

    async def test_health_reports_no_answer_at_deadline(self):
        self.fake.offline_image = NEW
        row = await self.finish(await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device))
        self.assertEqual(row['state'], 'failed')
        self.assertIn('Docker did not answer before the health deadline.', row['output'])
        self.assertIn('The previous image is running again.', row['output'])

    async def test_restart_observes_only_and_releases_pending(self):
        self.fake.during_up = asyncio.Event()
        await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device)
        await asyncio.wait_for(self.fake.during_up.wait(), 5)
        await self.docker.close()
        before = len(self.fake.calls)
        self.fake.items['app']['State']['Running'] = False

        async def docker_starts(seconds):
            self.assertEqual(len(self.fake.calls), before)
            self.assertGreaterEqual(seconds, 180)
            await self.advance(seconds)
            self.fake.items['app']['State']['Running'] = True

        self.update.sleep = docker_starts
        await self.update.recover()
        self.assertFalse(any('pull' in args or 'up' in args for args, _ in self.fake.calls[before:]))
        self.assertIsNone(self.state.one('SELECT 1 FROM image_update_pending'))
        alert, = await self.alerts.active()
        self.assertEqual(alert['data'], {'interrupted': True, 'recovered': True})

    async def test_needs_finished_backup_of_exact_database_instance_and_refuses_replicas(self):
        self.fake.set_image('postgres')
        self.fake.items['app']['Config']['Env'] = ['POSTGRES_USER=fixture']
        with self.assertRaisesRegex(ApiError, 'last 24 hours'):
            await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device)
        repo, _ = await self.repository()
        plan = await self.plan(repo, folders=[], containers=[SERVICE])
        saved = await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(saved['state'], 'done', saved['output'])
        self.assertEqual(self.backups.last_backup(SERVICE, INSTANCE), self.now)
        self.assertIsNone(self.backups.last_backup(SERVICE, '9' * 64))
        self.assertEqual((await self.finish(await self.update.submit(SERVICE, {'instance': INSTANCE}, self.device)))['state'],
                         'done')
        with self.assertRaisesRegex(ApiError, 'last 24 hours'):
            await self.update.submit(SERVICE, {'instance': '9' * 64}, self.device)
        self.fake.items['other'] = container('other', '7' * 64, self.fake.items['app']['Config']['Labels'])
        with self.assertRaises(ApiError) as caught:
            await self.update.submit(SERVICE, {'instance': '9' * 64, 'without_backup': True}, self.device)
        self.assertEqual(caught.exception.code, 'replicas')


class BackupTests(UpgradeFixture):
    async def test_user_cancel_does_not_alert_or_retry(self):
        repo, _ = await self.repository()
        plan = await self.plan(repo)
        entered = asyncio.Event()

        async def blocked(*args, **options):
            entered.set()
            await asyncio.Future()

        self.backups.checked = blocked
        job = await self.backups.enqueue(plan['id'], self.device)
        await asyncio.wait_for(entered.wait(), 5)
        await self.backups.cancel(plan['id'])
        result = await self.finish(job)
        self.assertEqual(result['state'], 'done')
        self.assertIn('job was cancelled', result['output'])
        self.assertEqual(await self.alerts.active(), [])
        self.assertIsNone(self.state.one('SELECT plan FROM backup_in_progress'))
        self.assertEqual(self.backups.plan(plan['id'])['next'], plan['next'])

    async def test_restarting_a_manual_backup_retries_without_alert(self):
        repo, _ = await self.repository()
        plan = await self.plan(repo)
        entered = asyncio.Event()

        async def blocked(*args, **options):
            entered.set()
            await asyncio.Future()

        self.backups.checked = blocked
        await self.backups.enqueue(plan['id'], self.device)
        await asyncio.wait_for(entered.wait(), 5)
        await self.docker.jobs.close()
        self.assertEqual(await self.alerts.active(), [])
        self.assertEqual(self.state.one('SELECT plan FROM backup_in_progress')[0], plan['id'])
        self.docker.jobs = Jobs(self.state, self.events)
        backups = Backups(self.config, self.files, self.docker, self.docker.jobs, self.state, self.alerts, self.state.clock)
        self.assertLess(backups.started + 300, plan['next'])
        worker = asyncio.create_task(backups.scheduler())
        try:
            await asyncio.sleep(0)
            self.assertEqual(backups.running, {})
            self.now += 301
            backups.changed.set()
            async with asyncio.timeout(5):
                while plan['id'] not in backups.running:
                    await asyncio.sleep(.01)
            result = await self.finish({'id': backups.running[plan['id']]})
            self.assertEqual(result['state'], 'done', result['output'])
        finally:
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)
        self.assertEqual(await self.alerts.active(), [])
        self.assertIsNone(self.state.one('SELECT plan FROM backup_in_progress'))

    async def test_confirm_validate_and_keep_repository_password_out_of_process_and_audit(self):
        repo, password = await self.repository()
        path = self.backups.password_file(repo['id'])
        if os.name == 'posix':
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        plan = await self.plan(repo)
        row = await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(row['state'], 'done', row['output'])
        fixture = json.loads(self.fake.fake_state.read_text())
        self.assertEqual(fixture['password_file'], str(path))
        self.assertFalse(fixture['secret_in_process'])
        self.assertNotIn(password, str((self.fake.restic, row, self.state.audits(10))))
        self.assertEqual(self.backups.show_password(repo['id'], {'confirm': 'Fixture repo'})['password'], password)
        for location in ('sftp:-oProxyCommand:/safe', 'sftp:user:password@remote:/safe',
                         'sftp:remote:/safe/../secret', 'rclone::local:/safe'):
            with self.subTest(location=location), self.assertRaises(ApiError):
                await self.backups.add_repository(dict(name='Remote', kind=location.partition(':')[0], location=location))
        for data in ({'folders': [str(self.root)]}, {'containers': ['docker:local:--bad']},
                     {'containers': ['docker:local:app;other']}):
            with self.assertRaises(ApiError):
                await self.plan(repo, **(dict(name='Invalid') | data))
        self.assertTrue(self.backups.repo_info(self.backups.repo(repo['id']))['same_disk'])

    async def test_failed_dump_and_partial_backup_never_succeed_or_leak_diagnostics(self):
        repo, password = await self.repository()
        self.fake.set_image('postgres')
        self.fake.items['app']['Config']['Env'] = ['POSTGRES_PASSWORD=synthetic-value']
        plan = await self.plan(repo, folders=[], containers=[SERVICE])
        for code in (1, 3):
            self.fake.backup_exit = code
            row = await self.finish(await self.backups.enqueue(plan['id'], self.device))
            self.assertEqual(row['state'], 'failed', row['output'])
            self.assertNotIn(password, row['output'])
            self.assertEqual(self.backups.plan(plan['id'])['last_good'], None)
            self.assertIsNone(self.backups.last_backup(SERVICE, INSTANCE))
            call = next(args for args, _ in reversed(self.fake.restic) if 'backup' in args)
            self.assertIn('--stdin-from-command', call)
            self.assertIn(INSTANCE, call)
            self.assertNotIn('synthetic-value', str(call))
        alert, = await self.alerts.active()
        self.assertEqual(alert['data']['code'], 'partial_backup')

    async def test_restore_in_new_folder_hostile_snapshot_and_paths(self):
        repo, _ = await self.repository()
        plan = await self.plan(repo)
        await self.finish(await self.backups.enqueue(plan['id'], self.device))
        for snapshot in ('latest', '--help', SNAPSHOT + ':/'):
            with self.assertRaises(ApiError):
                await self.backups.restore(repo['id'], snapshot, {'folder': str(self.root)}, self.device)
        for path in ('/../etc', '//etc', '/file\\name', 'relative'):
            with self.assertRaises(ApiError):
                await self.backups.snapshot_files(repo['id'], SNAPSHOT, path)
        self.assertEqual((await self.backups.snapshot_files(repo['id'], SNAPSHOT, '/'))['files'][0]['name'], 'example')
        existing = self.root / ('restore-' + SNAPSHOT[:8])
        existing.mkdir()
        sentinel = existing / 'keep'
        sentinel.write_text('sentinel')
        row = await self.finish(await self.backups.restore(repo['id'], SNAPSHOT, {'folder': str(self.root)}, self.device))
        self.assertEqual(row['state'], 'done', row['output'])
        self.assertTrue((self.root / (existing.name + '-2') / 'fixture-restored').is_file())
        self.assertEqual(sentinel.read_text(), 'sentinel')
        self.assertNotIn('output', self.docker.jobs.job(row['id'], True))

    async def test_scheduler_survives_a_core_update(self):
        repo, _ = await self.repository()
        plan = await self.plan(repo)
        self.backups.started = self.now = plan['next'] - 301
        self.now = plan['next']
        refused = asyncio.Event()

        def updating():
            refused.set()
            raise ApiError(409, 'update_running', 'Fixture update')

        self.docker.jobs.admit = updating
        worker = asyncio.create_task(self.backups.scheduler())
        try:
            await asyncio.wait_for(refused.wait(), 5)
            await asyncio.sleep(0)
            self.assertFalse(worker.done())
            self.assertEqual(self.backups.running, {})
            self.docker.jobs.admit = nullcontext
            self.backups.changed.set()
            async with asyncio.timeout(5):
                while plan['id'] not in self.backups.running:
                    await asyncio.sleep(.01)
            result = await self.finish({'id': self.backups.running[plan['id']]})
            self.assertEqual(result['state'], 'done', result['output'])
        finally:
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)

    async def test_missed_times_and_clock_changes(self):
        repo, _ = await self.repository()
        plan = await self.plan(repo, overdue_days=2)
        scheduled = plan['next']
        self.now = scheduled + 2 * 86400
        self.backups.started = self.now
        self.fake.backup_exit = 3
        self.assertEqual(self.backups.slots(self.backups.plan(plan['id']), plan, scheduled - 1), (scheduled, 0))
        due, missed = self.backups.slots(self.backups.plan(plan['id']), plan, self.now)
        self.assertGreater(due, self.now)
        self.assertGreaterEqual(missed, 2)
        worker = asyncio.create_task(self.backups.scheduler())
        try:
            await asyncio.sleep(0)
            self.assertEqual(self.backups.running, {})
            self.now += 301
            self.backups.changed.set()
            async with asyncio.timeout(5):
                while plan['id'] not in self.backups.running:
                    await asyncio.sleep(.01)
            await self.finish({'id': self.backups.running[plan['id']]})
        finally:
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)
        self.assertIn('backup_overdue', [row['kind'] for row in await self.alerts.active()])
        self.fake.backup_exit = 0
        await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(await self.alerts.active(), [])
        weekly = dict(frequency='weekly', time='01:00', weekday=2)
        monday = datetime(2026, 6, 1, 12)
        self.assertEqual(next_slot(weekly, monday.timestamp()),
                         int((monday + timedelta(days=2)).replace(hour=1).timestamp()))

    async def test_cancel_long_job_does_not_occupy_four_short_slots(self):
        jobs = self.docker.jobs
        entered, hold = asyncio.Event(), asyncio.Event()

        async def blocked(job):
            jobs.progress(job, 'Working now')
            entered.set()
            await hold.wait()
            return 0, 'Finished'

        long = jobs.submit(None, 'backup.run', 'fixture', self.device, blocked, key=('long',), long=True)
        await entered.wait()
        self.assertIn('Working now', jobs.job(long['id'], True, files=True)['output'])
        short = [jobs.submit(None, 'fixture', str(i), self.device, blocked, key=(i,)) for i in range(4)]
        self.assertTrue(jobs.cancel(long['id']))
        self.assertEqual((await self.finish(long))['state'], 'done')
        self.assertEqual(len(jobs.tasks), 4)
        hold.set()
        await asyncio.gather(*(self.finish(job) for job in short))


@skipUnless(sys.platform == 'linux', 'Docker and backups run on Linux')
class UpgradePermissionsTests(CoreTest):
    async def test_backups_and_update_permissions(self):
        view = await self.sign_in(await self.register(('view',)))
        await self.request('GET', '/docker/updates', headers=view)
        await self.request('GET', '/backups', 403, headers=view)
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        control_id = await self.register(('view', 'control'))
        control = await self.sign_in(control_id)
        await self.request('PUT', '/docker/updates/settings', 403, headers=control, json={'mode': 'off'})
        await self.unlock(control_id, control)
        await self.request('PUT', '/docker/updates/settings', 204, headers=control, json={'mode': 'off'})
        await self.request('POST', '/backups/repositories', 403, headers=control, json={})
        core = self.client.server.app[CORE]
        self.assertEqual(core.image_updates.setting('mode'), 'off')


@skipUnless(sys.platform == 'linux' and shutil.which('restic'), 'requires real restic on Linux')
class LinuxResticTests(UpgradeFixture):
    async def test_make_restore_and_detect_corruption(self):
        self.fake.live_restic = True
        if not await self.backups.version():
            self.skipTest('requires restic 0.17 or newer')
        (self.saved / 'readme').write_text('fixture', encoding='utf-8')
        repo, _ = await self.repository()
        plan = await self.plan(repo)
        row = await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(row['state'], 'done', row['output'])
        snapshot, = (await self.backups.snapshots(repo['id']))['snapshots']
        restored = await self.finish(await self.backups.restore(repo['id'], snapshot['id'], {'folder': str(self.root)},
                                                          self.device))
        self.assertEqual(restored['state'], 'done', restored['output'])
        destination = Path(restored['output'].splitlines()[-1])
        self.assertEqual((destination / self.saved.relative_to(self.saved.anchor) / 'readme').read_text(), 'fixture')
        pack = next((self.repo_folder / 'data').glob('*/*'))
        pack.chmod(pack.stat().st_mode | 0o200)
        pack.write_bytes(b'broken fixture pack')
        with self.assertRaises(ApiError):
            await self.backups.checked(self.backups.repo(repo['id']), 'check', '--read-data')

    @skipUnless(os.environ.get('PITOCORE_DOCKER_HOST'), 'requires a dedicated Linux Docker fixture daemon')
    async def test_archive_a_labelled_busybox_bind_mount(self):
        from secrets import token_hex

        host = os.environ['PITOCORE_DOCKER_HOST']
        config = Config.parse(dict(roots=[str(self.root)], data_dir=str(self.config.data_dir),
                                   docker=[dict(name='fixture', host=host)]))
        self.backups.docker = Docker(Services(config), self.files, self.events, self.state, jobs=self.docker.jobs)
        self.backups.run = run
        if not await self.backups.version():
            self.skipTest('requires restic 0.17 or newer')
        image = os.environ.get('PITOCORE_DOCKER_IMAGE', 'busybox:latest')
        label = 'pitocore.test=' + token_hex(8)
        name = 'pitocore-test-' + label.split('=', 1)[1]
        cli = ('docker', '--host', host)
        (self.saved / 'readme').write_text('fixture', encoding='utf-8')
        code, _ = await run(*cli, 'image', 'inspect', '--', image)
        self.assertEqual(code, 0, 'The busybox fixture image must already be present')

        async def cleanup():
            code, stdout = await run(*cli, 'ps', '-aq', '--no-trunc', '--filter', 'label=' + label)
            self.assertEqual(code, 0)
            if stdout.strip():
                code, _ = await run(*cli, 'rm', '-f', '--', *stdout.split())
                self.assertEqual(code, 0)

        self.addAsyncCleanup(cleanup)
        code, _ = await run(*cli, 'run', '--pull=never', '--detach', '--label', label, '--name', name,
                            '--mount', f'type=bind,src={self.saved},dst=/fixture,readonly', '--', image, 'sleep', '300')
        self.assertEqual(code, 0)
        repo, _ = await self.repository()
        plan = await self.plan(repo, folders=[], containers=['docker:fixture:' + name])
        row = await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(row['state'], 'done', row['output'])
        snapshot, = (await self.backups.snapshots(repo['id']))['snapshots']
        self.assertEqual((snapshot['archive'], snapshot['mount']), ('mount-1.tar', '/fixture'))
