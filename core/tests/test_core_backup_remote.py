import asyncio
import sqlite3
from contextlib import asynccontextmanager
from pathlib import Path
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock, patch

from aiohttp import ClientSession, web
from aiohttp.test_utils import TestClient, TestServer

from pitocore import backup_remote
from pitocore.backups import DAY, DEFAULT_EXCLUDES, RETRY
from pitocore.errors import ApiError
from test_core_docker_upgrade import INSTANCE, UpgradeFixture

ORIGIN = 'https://fixture-node.fixture-tailnet.ts.net'
MACHINE = 'f' * 32
CLIENT = 'a' * 32
SECRET = 'S' * 43


class RemoteBackupTests(UpgradeFixture):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.online = True
        self.identity = MACHINE
        self.disconnect = asyncio.Event()
        self.probe = AsyncMock(side_effect=self.hello)
        self.relay = backup_remote.StoreRelay(ORIGIN, CLIENT, None)
        self.relay.disconnected = self.disconnect

        async def watch(origin, machine):
            await self.disconnect.wait()
            await self.hello(origin, machine)

        self.relay.watch = watch
        self.addCleanup(patch.stopall)
        patch.object(backup_remote, 'probe', self.probe).start()
        patch.object(backup_remote, 'relay', self.transport).start()
        self.ticks = 100
        self.backups.monotonic = lambda: self.ticks

    async def hello(self, origin, machine):
        if not self.online:
            raise backup_remote.waiting()
        if machine != self.identity:
            raise backup_remote.untrusted()
        self.assertEqual(origin, ORIGIN)

    @asynccontextmanager
    async def transport(self, origin, client):
        self.assertEqual((origin, client), (ORIGIN, CLIENT))
        yield 'rest:http+unix:///fixture/rest.sock:/', self.relay

    def repo_data(self):
        return dict(name='Remote fixture', kind='pitocore', location=ORIGIN, machine_id=MACHINE,
                    client_id=CLIENT, secret=SECRET)

    async def remote_repository(self):
        created = await self.backups.add_repository(self.repo_data())
        return await self.backups.confirm_repository(created['repository']['id'], {'last4': created['password'][-4:]})

    async def test_offline_retry_coalesces_and_survives_wall_clock_changes(self):
        repo = await self.remote_repository()
        plan = await self.plan(repo)
        self.assertEqual(plan['excludes'], list(DEFAULT_EXCLUDES))
        self.assertEqual(plan['overdue_days'], 3)
        self.now = plan['next'] + 2 * DAY
        self.online = False
        self.fake.restic.clear()
        self.probe.reset_mock()
        await self.finish(await self.backups.enqueue(plan['id'], self.device, scheduled=True))
        row = self.backups.plan(plan['id'])
        delay = self.backups.next_run(row) - self.now
        self.assertGreaterEqual(delay, RETRY)
        self.assertLessEqual(delay, RETRY + 60)
        self.now -= 3600
        self.assertAlmostEqual(self.backups.next_run(row) - self.now, delay)
        self.now += 11 * 3600
        self.assertIsNone(await self.backups.enqueue(plan['id'], None, scheduled=True))
        self.assertEqual(self.backups.plan_info(row)['state'], 'waiting')
        self.assertEqual(self.fake.restic, [])
        self.assertEqual(self.probe.await_count, 1)
        self.assertEqual(await self.alerts.active(), [])
        self.online = True
        self.ticks += 961
        await self.finish(await self.backups.enqueue(plan['id'], None, scheduled=True))
        self.assertEqual(self.backups.plan_info(self.backups.plan(plan['id']))['state'], 'idle')
        calls = [(args, options) for args, options in self.fake.restic if args and '--repo' in args]
        self.assertEqual(sum('backup' in args for args, _ in calls), 1)
        for args, options in calls:
            self.assertNotIn(SECRET, repr(args))
            self.assertNotIn(CLIENT, repr(args))
            self.assertEqual(options['env']['RESTIC_REST_USERNAME'], CLIENT)
            self.assertEqual(options['env']['RESTIC_REST_PASSWORD'], SECRET)
        self.assertNotIn(SECRET, repr(self.backups.repo_info(self.backups.repo(repo['id']))))
        self.assertNotIn(SECRET, repr(self.state.audits(100)))

    async def test_disconnect_during_prune_retries_maintenance_without_another_copy(self):
        repo = await self.remote_repository()
        plan = await self.plan(repo, excludes=['cache-fixture'])
        real = self.backups.run
        stopped = asyncio.Event()

        async def failing(*args, **options):
            if 'prune' in args:
                self.online = False
                self.disconnect.set()
                try:
                    await asyncio.Future()
                finally:
                    stopped.set()
            return await real(*args, **options)

        self.backups.run = failing
        await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertTrue(stopped.is_set())
        row = self.backups.plan(plan['id'])
        self.assertIsNotNone(row['last_good'])
        self.assertTrue(row['pending_maintenance'])
        self.assertEqual(self.backups.plan_info(row)['state'], 'waiting')
        self.assertEqual(await self.alerts.active(), [])
        backup_args = next(args for args, _ in self.fake.restic if 'backup' in args)
        self.assertIn('cache-fixture', backup_args)
        self.fake.restic.clear()
        self.online = True
        self.disconnect.clear()
        self.ticks += 961
        self.backups.run = real
        await self.finish(await self.backups.enqueue(plan['id'], None, scheduled=True))
        self.assertNotIn('backup', [arg for args, _ in self.fake.restic for arg in args])
        self.assertTrue(any('prune' in args for args, _ in self.fake.restic))
        self.assertTrue(any('check' in args for args, _ in self.fake.restic))
        self.assertFalse(self.backups.plan(plan['id'])['pending_maintenance'])

    async def test_identity_and_space_fail_immediately_and_overdue_updates_daily(self):
        repo = await self.remote_repository()
        plan = await self.plan(repo, overdue_days=1)
        self.identity = 'e' * 32
        self.fake.restic.clear()
        self.assertEqual((await self.finish(await self.backups.enqueue(plan['id'], self.device)))['state'], 'failed')
        self.assertEqual(self.fake.restic, [])
        alert, = await self.alerts.active()
        self.assertEqual(alert['data']['code'], 'backup_store_identity')
        self.identity = MACHINE
        self.now += DAY
        await self.backups.check_overdue(self.backups.plan(plan['id']), self.now)
        self.now += DAY
        await self.backups.check_overdue(self.backups.plan(plan['id']), self.now)
        overdue = next(row for row in await self.alerts.active() if row['kind'] == 'backup_overdue')
        self.assertEqual(overdue['data']['days'], 2)
        self.relay.failure = ApiError(507, 'backup_store_full', 'Store disk full')
        self.fake.backup_exit = 1
        await self.finish(await self.backups.enqueue(plan['id'], self.device))
        failed = next(row for row in await self.alerts.active() if row['kind'] == 'backup_failed')
        self.assertEqual(failed['data']['code'], 'backup_store_full')
        self.fake.backup_exit = 0
        await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(await self.alerts.active(), [])

    async def test_database_kind_uses_environment_mounts_and_dump_tools(self):
        item = {'Config': {'Image': 'fixture/db:live', 'Env': ['MYSQL_ROOT_PASSWORD=synthetic-value']},
                'Mounts': [{'Destination': '/var/lib/mysql'}], 'State': {'Running': True}}
        for expected, available in [('mariadb', 'mariadb-dump'), ('mysql', 'mysqldump'), ('unknown', '')]:
            with patch.object(self.backups, 'run', AsyncMock(side_effect=lambda *args: (args[-1] != available, ''))):
                self.assertEqual(await self.backups.container_database(item, ('fixture',), INSTANCE), expected)
        item['Config']['Env'] = ['POSTGRES_PASSWORD_FILE=/fixture/password']
        self.assertEqual(await self.backups.container_database(item, ('fixture',), INSTANCE), 'unknown')

    async def test_core_database_is_copied_outside_the_private_folder(self):
        repo = await self.remote_repository()
        plan = await self.plan(repo, folders=[str(self.root)])
        real = self.backups.run
        copies = []

        async def inspect_copy(*args, **options):
            if '--stdin-filename' in args and 'pitocore.db' in args:
                path = Path(args[-1])
                self.assertFalse(path.is_relative_to(self.root))
                database = sqlite3.connect(path)
                try:
                    copies.extend(database.execute('SELECT name FROM backup_plans').fetchall())
                finally:
                    database.close()
            return await real(*args, **options)

        self.backups.run = inspect_copy
        result = await self.finish(await self.backups.enqueue(plan['id'], self.device))
        self.assertEqual(result['state'], 'done', result['output'])
        self.assertEqual(copies, [('Fixture plan',)])
        files = next(args for args, _ in self.fake.restic if 'backup' in args and '--stdin-filename' not in args)
        self.assertIn(self.config.data_dir.as_posix(), files)


class RelayTests(IsolatedAsyncioTestCase):
    async def test_stream_and_block_redirect_without_forwarding_auth_to_target(self):
        hits = []

        async def upstream(request):
            hits.append((request.path, request.headers.get('Authorization')))
            if request.path.endswith('redirect'):
                raise web.HTTPTemporaryRedirect('/redirected')
            if request.path.endswith('hello'):
                return web.json_response({'machine_id': MACHINE})
            body = await request.read()
            return web.Response(body=body, headers={'Content-Type': 'application/octet-stream'})

        remote = web.Application()
        remote.router.add_route('*', '/{path:.*}', upstream)
        async with TestServer(remote) as server, ClientSession() as session:
            origin = str(server.make_url('/')).rstrip('/')
            await backup_remote.probe(origin, MACHINE)
            with self.assertRaisesRegex(ApiError, 'identity'):
                await backup_remote.probe(origin, 'c' * 32)
            relay = backup_remote.StoreRelay(origin, CLIENT, session)
            app = web.Application()
            app.router.add_route('*', '/{path:.*}', relay.forward)
            async with TestClient(TestServer(app)) as app_client:
                async with app_client.post('/data/item', data=b'test body', headers={'Authorization': 'Basic fixture'}) as response:
                    self.assertEqual(await response.read(), b'test body')
                async with app_client.post('/redirect', data=b'fixture', headers={'Authorization': 'Basic fixture'}) as response:
                    self.assertEqual(response.status, 403)
        self.assertEqual(hits[-2:], [(f'/api/v1/backup-store/{CLIENT}/data/item', 'Basic fixture'),
                                    (f'/api/v1/backup-store/{CLIENT}/redirect', 'Basic fixture')])

    async def test_disallow_non_tailnet_urls_and_userinfo(self):
        for invalid in ('http://fixture.ts.net', 'https://fixture.ts.net.invalid', 'https://user@fixture.ts.net',
                        'https://fixture.ts.net/a', 'https://fixture.ts.net?', 'https://fixture.ts.net:99999'):
            with self.assertRaises(ApiError):
                backup_remote.store_origin(invalid)
        self.assertEqual(backup_remote.store_origin(ORIGIN + ':443/'), ORIGIN)
