import asyncio
import json
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock, patch

from aiohttp import ClientSession, TCPConnector

from pitocore.config import Config, DockerSource
from pitocore.docker import COMPOSE, Docker
from pitocore.http import CORE
from pitocore.process import run
from pitocore.services import Services
from test_core_auth import CoreTest

INSTANCE = '1' * 64
NETWORK = '2' * 64
IMAGE = 'sha256:' + '3' * 64
CREATED = '2026-01-02T03:04:05.123456789Z'
SERVICE = 'docker:local:app'
CONTAINER = '/docker/containers/' + SERVICE
PROJECT = '/docker/local/projects/demo'


def json_rows(rows):
    return '\n'.join(map(json.dumps, rows))


def container(name, instance, labels, *, running=True):
    return dict(Id=instance, Name='/' + name, Image=IMAGE, Created=CREATED, Path='busybox', Args=['true'],
                Config=dict(Image='busybox', Labels=labels, Env=['SECRET_FIXTURE=synthetic-value']),
                HostConfig=dict(RestartPolicy=dict(Name='no'), PortBindings={}),
                State=dict(Status='running' if running else 'exited', Running=running, ExitCode=0, StartedAt=CREATED,
                           Health=dict(Status='healthy', Log=[dict(Start=CREATED, End=CREATED, ExitCode=0,
                                                                   Output='synthetic-value')])),
                NetworkSettings=dict(Ports={'80/tcp': [dict(HostIp='127.0.0.1', HostPort='8080')]},
                                     Networks={'demo_default': dict(NetworkID=NETWORK)}),
                Mounts=[dict(Type='volume', Source='/test/vol', Destination='/data', Name='demo_data', RW=True)])


class FakeDocker:
    def __init__(self, files, folder, env_files):
        labels = {COMPOSE + key: value for key, value in {
            'project': 'demo', 'service': 'web', 'project.working_dir': str(folder),
            'project.config_files': ','.join(map(str, files)),
            'project.environment_file': ','.join(map(str, env_files)),
        }.items()}
        self.items = {'app': container('app', INSTANCE, labels)}
        self.calls = []
        self.ps_hosts = []
        self.warning = ''
        self.image_tags, self.retarget = ['latest'], False
        self.live, self.event_lines, self.event_attempts = set(), asyncio.Queue(), []
        self.local_available = True
        self.compose_cwds = []
        self.started, self.release, self.cancelled = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.release.set()
        self.volume_names = ['demo_data', 'unknown_size']
        self.df_started = asyncio.Event()
        self.df_gate = None
        self.df_code = 0
        self.df_volume_sizes = 'demo_data     1         2.5kB\nunknown_size  0         N/A\n'

    @property
    def last(self):
        """The last command that is not a read. The alert watch also reads in the background."""
        return next(call for call in reversed(self.calls) if call[0][0] not in ('ps', 'inspect'))

    async def __call__(self, tool, host_flag, host, *args, **options):
        self.calls.append((args, options))
        command, *rest = args
        if command == 'ps':
            self.ps_hosts.append(host)
        if command == 'events':
            self.event_attempts.append((host, asyncio.get_running_loop().time()))
            if not host.endswith('offline') and self.local_available:
                self.live.add(host)
                try:
                    while (line := await self.event_lines.get()) is not None:
                        options['on_line'](line)
                finally:
                    self.live.remove(host)
            return 1, 'Event stream closed'
        if host.endswith('offline') or not self.local_available:
            return 1, 'Fixture daemon unavailable'
        if command == 'ps':
            return 0, json_rows([dict(Names=name, ID=item['Id'], Status='Up (' + item['State']['Health']['Status'] + ')',
                                      State=item['State']['Status'])
                                 for name, item in self.items.items()])
        if command == 'version':
            return 0, '29.10.0'
        if command == 'inspect':
            kind = rest[1]
            targets = rest[rest.index('--') + 1:]
            if kind == 'container':
                by_id = {item['Id']: item for item in self.items.values()}
                items = [self.items.get(target) or by_id.get(target) for target in targets]
                if not all(items):
                    return 1, 'No such container'
                if '{{.Id}} {{.Name}}' in rest:
                    return 0, items[0]['Id'] + ' ' + items[0]['Name']
                return 0, json_rows(items)
            if kind == 'volume':
                return 0, json_rows([dict(Name=name, Driver='local', CreatedAt=CREATED, Mountpoint='/test/vol')
                                     for name in targets])
            if kind == 'network':
                return 0, json_rows([dict(Id=NETWORK, Name='demo_default', Driver='bridge', Created=CREATED)])
        if command == 'stats':
            return 0, json_rows([dict(Name='app', CPUPerc='1.42%', MemUsage='3MiB / 4GiB', PIDs='2',
                                      NetIO='1.2kB / 0B', BlockIO='0B / 2kB')])
        if args[:2] == ('image', 'ls'):
            return 0, json_rows([dict(ID=IMAGE, Repository='busybox', Tag=tag, Size='2.3MB',
                                      CreatedAt='2026-01-02 03:04:05 +0000 UTC') for tag in self.image_tags])
        if args[:2] == ('image', 'inspect'):
            ids = [IMAGE] * len(rest[rest.index('--') + 1:])
            if self.retarget:
                ids[-1] = 'sha256:' + '7' * 64
            return 0, '\n'.join(ids)
        if args[:2] == ('volume', 'ls'):
            return 0, json_rows([dict(Name=name) for name in self.volume_names])
        if args[:2] == ('volume', 'rm'):
            self.volume_names.remove(rest[-1])
            return 0, rest[-1]
        if args[:2] == ('network', 'ls'):
            return 0, NETWORK + '\n' if '--filter' in rest else json_rows([dict(ID=NETWORK)])
        if args[:2] == ('system', 'df'):
            self.df_started.set()
            if self.df_gate is not None:
                await self.df_gate.wait()
            if self.df_code:
                return self.df_code, 'Fixture disk measurement failed'
            if '--verbose' in rest:
                return 0, ('Images space usage:\n\nIMAGE   SIZE\n\nLocal Volumes space usage:\n\n'
                           f'VOLUME NAME   LINKS     SIZE\n{self.df_volume_sizes}\n'
                           'Build cache usage: 0B\n')
            return 0, json_rows([dict(Type='Build Cache', Size='3GB', Reclaimable='2.1GB (70%)')])
        if command == 'compose' and 'config' in rest:
            return 0, self.warning if '--quiet' in rest else '{"name":"new-demo"}'
        if command == 'create' or args in (('start', '--', '6' * 64), ('start', '--', '7' * 64)):
            return await run(sys.executable, str(Path(__file__).with_name('fake_docker.py')), host_flag, host,
                             *args, **options)
        if command == 'compose' or args[:2] == ('image', 'pull'):
            if command == 'compose':
                self.compose_cwds.append((options['cwd'], list(options['cwd'].iterdir())))
            self.started.set()
            try:
                await self.release.wait()
            except asyncio.CancelledError:
                self.cancelled.set()
                raise
            return 0, '\x1b[32mready\x1b[0m\n' + 'é' * 40000 + ' tail'
        if command == 'rm':
            self.items = {name: item for name, item in self.items.items() if item['Id'] not in rest}
        return 0, ''


@unittest.skipUnless(sys.platform == 'linux', 'Docker routes are Linux-only, including with a fake daemon')
class DockerTests(CoreTest):
    def settings(self):
        self.compose_dir = self.root / 'compose'
        self.compose_dir.mkdir()
        self.files = [self.compose_dir / f'compose-{i}.yaml' for i in range(5)]
        self.env_files = [self.compose_dir / name for name in ('.env', '.env.override')]
        for path in self.files + self.env_files:
            path.touch()
        self.socket_folder = self.root / 'socket-parent'
        self.socket_folder.mkdir()
        return replace(super().settings(), docker=(
            DockerSource('local', 'unix://' + (self.socket_folder / 'docker.sock').as_posix(), True),
            DockerSource('offline', 'unix:///fake/offline'),
        ))

    def app_options(self):
        self.fake = FakeDocker(self.files, self.compose_dir, self.env_files)
        return {'services': Services(self.config, self.fake, clock=lambda: self.now)}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.device = await self.register()
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)

    async def api(self, method, path, expected=200, **options):
        return await self.request(method, path, expected, headers=options.pop('headers', self.headers), **options)

    async def finished(self, job):
        async with asyncio.timeout(5):
            while True:
                row = await self.api('GET', '/docker/jobs/' + job['id'])
                if row['state'] != 'running':
                    return row
                await asyncio.sleep(0.01)

    async def service_event(self, ws, matches):
        async with asyncio.timeout(8):
            while True:
                frame = await ws.receive_json()
                # A snapshot published before the socket was ready arrives inside the reset frame.
                data = frame['data'].get('services') if frame['type'] == 'reset' else frame['data']
                if frame['type'] in ('services', 'reset') and data and matches(data):
                    return data

    async def test_container_event_stream_lifecycle_and_coalesced_changes(self):
        async with asyncio.timeout(5):
            while not self.fake.live:
                await asyncio.sleep(0.01)

        def reads():
            return sum(not host.endswith('offline') for host in self.fake.ps_hosts)

        async with self.client.ws_connect('/api/v1/events', headers=self.headers) as first:
            await self.service_event(first, lambda data: bool(data['services']))
            async with self.client.ws_connect('/api/v1/events', headers=self.headers) as second:
                await second.receive_json()
                events = [args for args, _ in self.fake.calls if args[0] == 'events']
                self.assertTrue(all('type=container' in args and 'event=health_status' in args for args in events))
                self.assertFalse(any('event=top' in args or 'event=exec_start' in args for args in events))
                async with asyncio.timeout(5):
                    while 'local' not in self.client.server.app[CORE].services.streaming:
                        await asyncio.sleep(0.01)
                await asyncio.sleep(0.55)
                before = reads()
                for noise in ('top', 'exec_create: true', 'exec_start: true'):
                    self.fake.event_lines.put_nowait(noise)
                await asyncio.sleep(0.65)
                self.assertEqual(reads(), before)

                state = self.fake.items['app']['State']
                state['Health']['Status'] = 'unhealthy'
                for event in ('health_status: unhealthy', 'start', 'health_status: unhealthy'):
                    self.fake.event_lines.put_nowait(event)
                await self.service_event(first, lambda data: any(row['health'] == 'unhealthy' for row in data['services']))
                self.assertEqual(reads() - before, 1)
                await first.close()
                state['Status'] = 'exited'
                self.fake.event_lines.put_nowait('die')
                await self.service_event(second, lambda data: any(row['state'] == 'exited' for row in data['services']))
                self.assertEqual(sum(not host.endswith('offline') for host, _ in self.fake.event_attempts), 1)
        self.assertTrue(self.fake.live)

    async def test_event_stream_reports_outage_and_recovers_without_polling(self):
        async with self.client.ws_connect('/api/v1/events', headers=self.headers) as ws:
            await self.service_event(ws, lambda data: bool(data['services']))
            self.fake.local_available = False
            self.fake.event_lines.put_nowait(None)
            await self.service_event(ws, lambda data: any(row['source'] == 'local' for row in data['errors']))
            before = sum(args[0] == 'ps' for args, _ in self.fake.calls)
            async with asyncio.timeout(6):
                while sum(not host.endswith('offline') for host, _ in self.fake.event_attempts) < 3:
                    await asyncio.sleep(0.02)
            ticks = [when for host, when in self.fake.event_attempts if not host.endswith('offline')]
            self.assertGreaterEqual(ticks[1] - ticks[0], 0.98)
            self.assertGreaterEqual(ticks[2] - ticks[1], 1.98)
            self.assertEqual(sum(args[0] == 'ps' for args, _ in self.fake.calls), before)
            self.fake.local_available = True
            await self.service_event(ws, lambda data: bool(data['services'])
                                     and all(row['source'] != 'local' for row in data['errors']))

    async def test_reads_partial_failure_legacy_control_and_on_demand_stats(self):
        self.assertFalse(any(args[0] == 'stats' for args, _ in self.fake.calls))
        result = await self.api('GET', '/docker')
        self.assertEqual([(s['name'], s['ok'], s['manage']) for s in result['sources']],
                         [('local', True, True), ('offline', False, False)])
        self.assertEqual(result['projects'][0]['files'], list(map(str, self.files)))
        self.assertTrue(result['projects'][0]['can_up'])
        listed = await self.api('GET', '/docker/containers')
        row, = listed['containers']
        self.assertEqual((row['service'], row['ports'][0]['host'], row['networks']), ('web', 8080, ['demo_default']))
        self.assertEqual(listed['errors'][0]['source'], 'offline')
        detail = await self.api('GET', CONTAINER)
        self.assertEqual(detail['env_names'], ['SECRET_FIXTURE'])
        self.assertNotIn('synthetic-value', str(detail))
        item = self.fake.items['app']
        item['Args'] = ['--listen=80', '123', 'value=synthetic-value']
        item['Config']['Env'].extend(['PORT=80', 'COUNT=1'])
        detail = await self.api('GET', CONTAINER)
        self.assertEqual(detail['command'], ['busybox', '--listen=80', '123', 'value=[redacted]'])
        self.assertFalse(any(args[0] == 'stats' for args, _ in self.fake.calls))
        stats, shared = await asyncio.gather(self.api('GET', '/docker/stats'), self.api('GET', '/docker/stats'))
        self.assertEqual(stats, shared)
        self.assertEqual(stats['stats'][0], dict(id=SERVICE, cpu=1.42, memory=3145728, memory_limit=4294967296,
                                               pids=2, net_in=1200, net_out=0, disk_read=0, disk_write=2000))
        self.assertEqual(sum(args[0] == 'stats' for args, _ in self.fake.calls), 2)
        self.now += 3
        await self.api('GET', '/docker/stats')
        self.assertEqual(sum(args[0] == 'stats' for args, _ in self.fake.calls), 4)
        await self.api('POST', '/services/' + SERVICE + '/restart', 204, json={'instance': INSTANCE})
        await self.api('POST', '/docker/offline/images', 403, json={'image': 'busybox'})

    async def test_instance_delete_and_updates(self):
        await self.api('GET', '/docker/containers')
        self.fake.items['app']['Id'] = '4' * 64
        response = await self.api('POST', CONTAINER + '/kill', 409, json={'instance': INSTANCE})
        self.assertEqual(response['error']['code'], 'changed')
        instance = self.fake.items['app']['Id']
        await self.api('PATCH', CONTAINER, 204, json={'instance': instance, 'restart': 'always'})
        self.assertEqual(self.fake.last[0], ('update', '--restart', 'always', '--', instance))
        await self.api('PATCH', CONTAINER, 204, json={'instance': instance, 'name': 'replacement'})
        self.assertEqual(self.fake.last[0], ('rename', '--', instance, 'replacement'))
        body = {'instance': instance, 'confirm': 'app'}
        self.assertEqual((await self.api('DELETE', CONTAINER, 409, json=body))['error']['code'], 'running')
        self.fake.items['app']['State'].update(Running=False, Status='exited')
        self.assertEqual((await self.api('DELETE', CONTAINER, 409, json=body))['error']['code'], 'compose_member')
        await self.api('DELETE', CONTAINER, 204, json=body | {'compose': True})
        self.assertEqual(self.fake.last[0], ('rm', '--', instance))

    async def test_resource_in_use_and_non_forced_deletion(self):
        base = '/docker/local/'
        for kind, name in (('images', IMAGE), ('volumes', 'demo_data'), ('networks', NETWORK)):
            resources = await self.api('GET', base + kind)
            self.assertEqual(resources[kind][0]['used_by'], ['app'])
            self.assertIsNotNone(resources[kind][0]['created'])
            if kind == 'volumes':
                self.assertEqual([row['size'] for row in resources[kind]], [None, None])
                self.assertTrue(resources['measuring'])
            denied = await self.api('DELETE', base + kind + '/' + name, 409, json={'confirm': name})
            self.assertEqual(denied['error']['code'], 'in_use')
        self.assertFalse(any(args[1:2] == ('rm',) for args, _ in self.fake.calls))
        self.fake.items.clear()
        await self.api('DELETE', base + 'networks/demo_default', 400, json={'confirm': 'demo_default'})
        await self.api('DELETE', base + 'networks/' + NETWORK, 204, json={'confirm': NETWORK})
        self.assertEqual(self.fake.last[0], ('network', 'rm', '--', NETWORK))
        await self.api('DELETE', base + 'images/' + IMAGE, 204, json={'confirm': IMAGE})
        self.assertEqual(self.fake.last[0], ('image', 'rm', '--no-prune', '--', IMAGE))
        self.fake.image_tags = ['latest', 'extra']
        self.fake.retarget = True
        response = await self.api('DELETE', base + 'images/' + IMAGE, 409, json={'confirm': IMAGE})
        self.assertEqual(response['error']['code'], 'changed')
        self.fake.retarget = False
        await self.api('DELETE', base + 'images/' + IMAGE, 204, json={'confirm': IMAGE})
        self.assertEqual(self.fake.last[0], ('image', 'rm', '--no-prune', '--', 'busybox:extra', 'busybox:latest'))
        self.assertEqual((await self.api('GET', base + 'usage'))['build_cache']['reclaimable'], 2100000000)
        await self.api('POST', base + 'prune', 400, json={'target': 'volumes'})

    async def test_volume_scan_finishes_after_list_and_is_shared(self):
        base = '/docker/local/'
        self.fake.df_gate = asyncio.Event()
        docker = self.client.server.app[CORE].docker
        async with asyncio.timeout(2):
            first, second = await asyncio.gather(self.api('GET', base + 'volumes'), self.api('GET', base + 'volumes'))
            await self.fake.df_started.wait()
            await self.api('GET', '/docker/containers')
        self.assertEqual(first, second)
        self.assertTrue(first['measuring'])
        self.assertIsNone(first['volumes'][0]['size'])
        scan, = docker.disk_tasks.values()
        usages = [asyncio.create_task(self.api('GET', base + 'usage')) for _ in range(2)]
        try:
            self.assertEqual(sum(args[:2] == ('system', 'df') for args, _ in self.fake.calls), 1)
        finally:
            self.fake.df_gate.set()
            first_usage, second_usage = await asyncio.gather(*usages)
        await scan
        self.assertEqual(first_usage, second_usage)
        cached = await self.api('GET', base + 'volumes')
        self.assertFalse(cached['measuring'])
        self.assertEqual([row['size'] for row in cached['volumes']], [2500, None])
        calls = [options for args, options in self.fake.calls if args[:2] == ('system', 'df')]
        self.assertEqual(len(calls), 2)
        self.assertTrue(all(options['timeout'] > 24 for options in calls))

    async def test_volume_scan_failure_keeps_cache_and_does_not_loop(self):
        base = '/docker/local/'
        docker = self.client.server.app[CORE].docker
        self.fake.df_gate = asyncio.Event()
        await self.api('GET', base + 'volumes')
        first, = docker.disk_tasks.values()
        self.fake.df_gate.set()
        await first
        self.now += 301
        self.fake.df_gate.clear()
        self.fake.df_code = 1
        loading = await self.api('GET', base + 'volumes')
        self.assertEqual(loading['volumes'][0]['size'], 2500)
        failed, = docker.disk_tasks.values()
        self.fake.df_gate.set()
        await failed
        result = await self.api('GET', base + 'volumes')
        self.assertFalse(result['measuring'])
        self.assertEqual(result['volumes'][0]['size'], 2500)
        self.assertEqual(sum(args[:2] == ('system', 'df') for args, _ in self.fake.calls), 2)

    async def test_delete_volume_does_not_wait_and_discards_in_flight_sizes(self):
        base = '/docker/local/'
        docker = self.client.server.app[CORE].docker
        self.fake.items.clear()
        self.fake.df_gate = asyncio.Event()
        await self.api('GET', base + 'volumes')
        scan, = docker.disk_tasks.values()
        async with asyncio.timeout(2):
            await self.api('DELETE', base + 'volumes/demo_data', 204, json={'confirm': 'demo_data'})
            result = await self.api('GET', base + 'volumes')
            self.assertEqual([row['name'] for row in result['volumes']], ['unknown_size'])
        self.fake.df_gate.set()
        await scan
        self.fake.volume_names.insert(0, 'demo_data')
        self.fake.df_gate.clear()
        result = await self.api('GET', base + 'volumes')
        self.assertIsNone(result['volumes'][0]['size'])
        self.assertTrue(result['measuring'])
        self.fake.df_gate.set()

    async def test_usage_can_reuse_volume_sizes_when_summary_fails(self):
        base = '/docker/local/'
        self.fake.df_volume_sizes = 'demo_data 1 2.5kB\nunknown_size 0 1kB\n'
        self.fake.df_gate = asyncio.Event()
        await self.api('GET', base + 'volumes')
        scan, = self.client.server.app[CORE].docker.disk_tasks.values()
        self.fake.df_gate.set()
        await scan
        self.fake.df_code = 1
        usage = await self.api('GET', base + 'usage')
        self.assertEqual(usage['volumes'], {'size': 3500, 'reclaimable': 1000})
        self.assertEqual(usage['images'], {'size': None, 'reclaimable': None})

    async def test_compose_label_files_warning_missing_and_down(self):
        label = COMPOSE + 'project.environment_file'
        labels = self.fake.items['app']['Config']['Labels']
        self.fake.items['worker'] = container('worker', '4' * 64, labels | {label: str(self.env_files[0])})
        mismatch = (await self.api('GET', '/docker'))['projects'][0]
        self.assertEqual((mismatch['can_up'], mismatch['up_problem']), (False, 'files_differ'))
        self.fake.items.pop('worker')
        self.fake.warning = 'time=fixture level=warning msg="The \\"MISSING\\" variable is not set. Defaulting to a blank string."'
        job = await self.finished(await self.api('POST', PROJECT + '/up', 202, json={}))
        self.assertEqual(job['state'], 'failed')
        self.assertIn('The "MISSING" variable is not set', job['output'])
        args, options = next((args, options) for args, options in self.fake.calls if args[0] == 'compose')
        self.assertEqual([args[index + 1] for index, arg in enumerate(args) if arg == '--file'], list(map(str, self.files)))
        self.assertEqual([args[index + 1] for index, arg in enumerate(args) if arg == '--env-file'],
                         list(map(str, self.env_files)))
        self.assertEqual(options['cwd'], self.compose_dir)
        self.assertFalse(any('up' in args for args, _ in self.fake.calls))
        self.files[-1].unlink()
        missing = (await self.api('GET', '/docker'))['projects'][0]
        self.assertEqual((missing['can_up'], missing['up_problem']), (False, 'files_missing'))
        job = await self.finished(await self.api('POST', PROJECT + '/pull', 202, json={}))
        self.assertIn('Compose files are missing', job['output'])
        await self.api('POST', PROJECT + '/down', 409, json={'confirm': 'incorrect'})
        job = await self.finished(await self.api('POST', PROJECT + '/down', 202, json={'confirm': 'demo'}))
        self.assertEqual(job['state'], 'done')
        self.assertEqual(self.fake.last[0], ('compose', '--project-name', 'demo', 'down'))
        cwd, entries = self.fake.compose_cwds[-1]
        self.assertEqual(entries, [])
        self.assertEqual(cwd.parent, self.config.data_dir)
        self.assertFalse(cwd.exists())

    async def test_compose_default_env_and_outside_roots(self):
        labels = self.fake.items['app']['Config']['Labels']
        env_key = COMPOSE + 'project.environment_file'
        labels[env_key] = ''
        for route, payload in ((PROJECT + '/up', {}), (PROJECT + '/pull', {}),
                               ('/docker/local/projects', {'file': str(self.files[0]), 'name': 'new-demo'})):
            with patch.dict('os.environ', {'COMPOSE_DISABLE_ENV_FILE': '1', 'COMPOSE_ENV_FILES': '/ignored'}):
                job = await self.finished(await self.api('POST', route, 202, json=payload))
            self.assertEqual(job['state'], 'done')
            args, options = self.fake.last
            self.assertNotIn('--env-file', args)
            self.assertNotIn('COMPOSE_DISABLE_ENV_FILE', options['env'])
            self.assertNotIn('COMPOSE_ENV_FILES', options['env'])
            if route.endswith('/pull'):
                self.assertEqual(args[-2:], ('pull', '--ignore-buildable'))

        outside = self.config.data_dir / 'outside.env'
        outside.touch()
        with patch('pitocore.files.Path.resolve', autospec=True) as resolve:
            resolve.side_effect = lambda path, **kw: outside if path == self.env_files[0] else original_resolve(path, **kw)
            project = (await self.api('GET', '/docker'))['projects'][0]
            self.assertEqual((project['can_up'], project['up_problem']), (False, 'outside_roots'))
            created = await self.finished(await self.api('POST', '/docker/local/projects', 202,
                                                         json={'file': str(self.files[0])}))
            self.assertEqual(created['state'], 'failed')
            labels[env_key] = str(self.env_files[1])
            project = (await self.api('GET', '/docker'))['projects'][0]
            self.assertEqual((project['can_up'], project['up_problem']), (True, None))

    async def test_permissions_jobs_conflicts_events_and_disconnect(self):
        self.state.run('DELETE FROM pairings')
        control = await self.register(('view', 'control'))
        limited = await self.sign_in(control)
        self.state.run('DELETE FROM pairings')
        viewer = await self.sign_in(await self.register(('view',)))
        await self.unlock(control, limited)
        for path, data in (('/docker/local/containers', {'image': 'busybox', 'name': 'new'}),
                           ('/docker/local/projects', {'file': str(self.files[0])}),
                           (PROJECT + '/up', {})):
            denied = await self.api('POST', path, 403, headers=limited, json=data)
            self.assertEqual(denied['error']['code'], 'not_permitted')
        self.fake.release.clear()
        async with self.client.ws_connect('/api/v1/events', headers=viewer) as ws:
            await ws.receive_json()
            url = self.client.make_url('/api/v1' + PROJECT + '/up')
            async with ClientSession(connector=TCPConnector(force_close=True)) as client:
                async with client.post(url, json={}, headers=self.headers) as response:
                    self.assertEqual(response.status, 202)
                    submitted = await response.json()
            await asyncio.wait_for(self.fake.started.wait(), 2)
            conflict = await self.api('POST', PROJECT + '/stop', 409, json={})
            self.assertEqual(conflict['error']['code'], 'busy')
            self.fake.release.set()
            completed = await self.finished(submitted)
            self.assertEqual(completed['state'], 'done')
            self.assertLessEqual(len(completed['output'].encode()), 65536)
            self.assertTrue(completed['output'].endswith(' tail'))
            self.assertTrue(all(char == '\n' or char.isprintable() for char in completed['output']))
            args, options = next((args, options) for args, options in self.fake.calls if args[-2:] == ('up', '--detach'))
            self.assertEqual(options['env']['COMPOSE_REMOVE_ORPHANS'], 'false')
            filtered = await self.api('GET', '/docker/jobs/' + submitted['id'], headers=viewer)
            self.assertNotIn('output', filtered)
            self.assertIn('output', await self.api('GET', '/docker/jobs/' + submitted['id'], headers=limited))
            states = []
            while len(states) < 2:
                frame = await ws.receive_json(timeout=2)
                if frame['type'] == 'docker_job':
                    self.assertEqual(set(frame['data']), {'id', 'target', 'state', 'kind'})
                    states.append(frame['data']['state'])
            self.assertEqual(states, ['running', 'done'])

    async def test_create_mount_rejections_and_environment_subprocess(self):
        base = '/docker/local/containers'
        payload = dict(image='busybox', name='test', command=['true'], env={'FIXTURE_VALUE': 'synthetic env contents'},
                       ports=[dict(host=8080, container=80),
                              dict(host=8081, container=81, protocol='udp', public=True)])
        outside = self.root.parent
        await self.api('POST', base, 403, json=payload | {'volumes': [{'source': str(outside), 'target': '/data'}]})
        await self.api('POST', base, 403,
                       json=payload | {'volumes': [{'source': str(self.socket_folder), 'target': '/data'}]})
        link = self.root / 'linked-socket-folder'
        with patch('pitocore.files.Path.resolve', autospec=True) as resolve:
            resolve.side_effect = lambda path, **kw: self.socket_folder if path == link else original_resolve(path, **kw)
            await self.api('POST', base, 403, json=payload | {'volumes': [{'source': str(link), 'target': '/data'}]})
        for invalid in ({'privileged': True}, {'network': 'host'}, {'name': '--option'}, {'image': '--option'},
                        {'env': {'FIXTURE_VALUE': 'line\nbreak'}}):
            await self.api('POST', base, 400, json=payload | invalid)
        for name, state in (('test', 'done'), ('fail', 'failed'), ('conflict', 'failed')):
            job = await self.finished(await self.api('POST', base, 202, json=payload | {'name': name}))
            self.assertEqual(job['state'], state)
            self.assertNotIn('synthetic env contents', str(job))
            if name == 'fail':
                self.assertEqual(job['output'], 'Port is already allocated\nDetails: [redacted]\nNext line\n')
            if name == 'conflict':
                self.assertIn('Name already in use', job['output'])
        self.assertEqual([args for args, _ in self.fake.calls if args[0] == 'rm'], [('rm', '--', '7' * 64)])
        for args, _ in self.fake.calls:
            self.assertNotIn('synthetic env contents', str(args))
            if '--env-file' in args:
                self.assertFalse(Path(args[args.index('--env-file') + 1]).exists())
        audit = await self.api('GET', '/audit')
        self.assertNotIn('synthetic env contents', str(audit))
        entries = [row for row in audit['entries'] if row['action'] == 'docker.container.create']
        self.assertEqual([(row['target'], row['result']) for row in entries],
                         [('local:conflict', 'action_failed'), ('local:fail', 'action_failed'), ('local:test', 'ok')])

    async def test_new_project_name_and_shutdown(self):
        job = await self.finished(await self.api('POST', '/docker/local/projects', 202, json={'file': str(self.files[0])}))
        self.assertEqual((job['state'], job['target']), ('done', 'new-demo'))
        self.fake.release.clear()
        self.fake.started.clear()
        job = await self.api('POST', '/docker/local/images', 202, json={'image': 'busybox'})
        await asyncio.wait_for(self.fake.started.wait(), 2)
        core = self.client.server.app[CORE]
        await core.docker.close()
        self.assertTrue(self.fake.cancelled.is_set())
        self.assertEqual((await self.api('GET', '/docker/jobs/' + job['id']))['state'], 'failed')

    async def test_job_limit_is_shared_by_all_targets(self):
        self.fake.release.clear()
        jobs = [await self.api('POST', '/docker/local/images', 202, json={'image': f'busybox:fixture{i}'})
                for i in range(4)]
        blocked = await self.api('POST', PROJECT + '/up', 429, json={})
        self.assertEqual(blocked['error']['code'], 'busy')
        self.fake.release.set()
        for job in jobs:
            self.assertEqual((await self.finished(job))['state'], 'done')

    async def test_protected_container_and_project_confirmations(self):
        services = self.client.server.app[CORE].services
        services.config = replace(services.config, protected=frozenset([SERVICE]))
        denied = await self.api('POST', CONTAINER + '/pause', 409, json={'instance': INSTANCE})
        self.assertEqual(denied['error']['code'], 'confirm_name')
        await self.api('POST', CONTAINER + '/pause', 204, json={'instance': INSTANCE, 'confirm': 'app'})
        overview = await self.api('GET', '/docker')
        self.assertTrue(overview['projects'][0]['protected'])
        await self.api('POST', PROJECT + '/stop', 400, json={'confirm_containers': ['app']})
        for action in ('stop', 'restart', 'up'):
            failed = await self.finished(await self.api('POST', PROJECT + '/' + action, 202, json={'confirm': 'app'}))
            self.assertIn('Type the exact name', failed['output'])
        for action in ('start', 'stop', 'restart', 'up', 'down'):
            done = await self.finished(await self.api('POST', PROJECT + '/' + action, 202, json={'confirm': 'demo'}))
            self.assertEqual(done['state'], 'done')
            if action != 'up':
                self.assertEqual(self.fake.last[0], ('compose', '--project-name', 'demo', action))


original_resolve = Path.resolve


class DockerReadTests(unittest.IsolatedAsyncioTestCase):
    async def test_list_retries_only_the_busy_source_and_does_not_cache_its_last_read(self):
        busy, quiet = (DockerSource(name, 'unix:///fake/' + name) for name in ('busy', 'quiet'))
        services = Services(Config(Path('.'), docker=(busy, quiet)))
        reads = {'busy': 0, 'quiet': 0}

        async def read(source):
            name = source.name
            reads[name] += 1
            if name == 'busy':
                services.invalidate(name)
            return [dict(name=name, detail=reads[name], ok=True, project=None)]

        with patch.object(services, '_containers', side_effect=read):
            result = await asyncio.wait_for(services.list(), 2)
        self.assertEqual(reads, {'busy': 3, 'quiet': 1})
        self.assertEqual([row['detail'] for row in result['services']], [3, 1])
        self.assertNotIn('busy', services.cache)

    async def test_inventory_has_one_budget_for_list_and_inspect_invalidations(self):
        source = DockerSource('busy', 'unix:///fake/busy')
        services = Services(Config(Path('.'), docker=(source,)))
        docker = Docker(services, None, None, None, jobs=object())
        reads = 0

        async def listed(source):
            nonlocal reads
            reads += 1
            services.invalidate(source.name)
            return [dict(name='app', instance=INSTANCE, detail=reads)]

        async def inspected(source, kind, ids):
            services.invalidate(source.name)
            return [dict(Id=INSTANCE, Name='/app')]

        with patch.object(services, '_containers', side_effect=listed) as listing, \
                patch.object(docker, 'inspect', side_effect=inspected) as inspection:
            found, errors = await asyncio.wait_for(docker.read_sources(docker.shared_inventory), 2)
        self.assertEqual((listing.await_count, inspection.await_count), (3, 3))
        self.assertEqual(errors, [])
        self.assertEqual(found['busy'][0][0]['detail'], 3)
        self.assertNotIn('busy', services.cache)

    async def test_lists_age_by_stream_health_and_invalidate_one_source(self):
        first, second = (DockerSource(name, 'unix:///fake/' + name) for name in ('first', 'second'))
        now = 0
        services = Services(Config(Path('.'), docker=(first, second)), clock=lambda: now)
        services.streaming.update(services.sources)
        with patch.object(services, '_containers', AsyncMock(return_value=[])) as read:
            await services.list()
            for now in (15, 30, 45):
                await services.list()
            self.assertEqual(read.await_count, 2)
            services.invalidate(first.name)
            await services.list(use_last=True)
            self.assertEqual(read.await_count, 3)
            self.assertEqual(read.await_args.args, (first,))
            services.streaming.remove(first.name)
            services.invalidate(first.name)
            await services.list()
            now += 2
            await services.list()
            self.assertEqual(read.await_count, 5)

    async def test_inventory_joins_readers_and_discards_an_invalidated_read(self):
        source = DockerSource('first', 'unix:///fake/docker')
        services = Services(Config(Path('.'), docker=(source,)))
        docker = Docker(services, None, None, None, jobs=object())
        entered, release = asyncio.Event(), asyncio.Event()

        async def inventory(*args, **kwargs):
            if read.await_count == 1:
                entered.set()
                await release.wait()
                return ['old']
            return ['new']

        with patch.object(docker, 'inventory', AsyncMock(side_effect=inventory)) as read:
            first = asyncio.create_task(docker.read_sources(docker.shared_inventory))
            await entered.wait()
            second = asyncio.create_task(docker.read_sources(docker.shared_inventory))
            await asyncio.sleep(0)
            await asyncio.sleep(0)
            self.assertEqual(read.await_count, 1)
            services.invalidate(source.name)
            release.set()
            self.assertEqual(await asyncio.gather(first, second), [({'first': ['new']}, [])] * 2)
            self.assertEqual(read.await_count, 2)


class DockerConfigTests(unittest.TestCase):
    def test_manage_defaults_false_and_must_be_boolean(self):
        source = dict(name='local', host='unix:///fake/socket')
        self.assertFalse(Config.parse({'docker': [source]}).docker[0].manage)
        self.assertTrue(Config.parse({'docker': [source | {'manage': True}]}).docker[0].manage)
        with self.assertRaisesRegex(ValueError, 'manage must be a bool'):
            Config.parse({'docker': [source | {'manage': 'true'}]})
