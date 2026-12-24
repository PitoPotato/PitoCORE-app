import asyncio
import json
import sys
import unittest
from urllib.parse import quote

from pitocore.config import Config, DockerSource
from pitocore.errors import ApiError
from pitocore.metrics import Metrics
from pitocore.process import run
from pitocore.services import LOG_LIMIT, Services
from test_core_auth import CoreTest

INSTANCE = '1' * 64
SERVICE = 'docker:local:app'


class FakeServices:
    def __init__(self):
        self.calls = []
        self.started, self.release = asyncio.Event(), asyncio.Event()
        self.release.set()

    async def __call__(self, *args, **options):
        self.calls.append((args, options))
        tool, _, source, *command = args
        if tool == 'systemctl':
            return 0, 'Id=pitocore.service\nLoadState=loaded\nDescription=PitoCORE\nActiveState=active\nSubState=running'
        if source.endswith('offline'):
            return 1, ''
        if command[0] == 'events':
            await asyncio.Future()
        if command[0] == 'ps':
            return 0, json.dumps(dict(Names='app', ID=INSTANCE, Status='Up', State='running', Env=['hidden']))
        if command[0] == 'inspect':
            return (0, INSTANCE + ' /app') if command[-1] == 'app' else (1, '')
        if command[0] == 'logs':
            return 0, 'a' * LOG_LIMIT + 'last'
        self.started.set()
        await self.release.wait()
        return 0, ''


@unittest.skipUnless(sys.platform == 'linux', 'Service control and logs require Linux')
class ServiceTests(CoreTest):
    def settings(self):
        return Config(self.root / 'private', docker=(DockerSource('local', 'unix:///fake/online'),
                                                     DockerSource('other', 'unix:///fake/offline')),
                      units=('pitocore.service',), control=frozenset((SERVICE, 'systemd:user:pitocore.service')),
                      protected=frozenset((SERVICE,)))

    def app_options(self):
        self.fake = FakeServices()
        return {'services': Services(self.config, self.fake, clock=lambda: self.now)}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        device = await self.register()
        self.headers = await self.sign_in(device)
        await self.unlock(device, self.headers)

    async def action(self, service=SERVICE, expected=204, instance=INSTANCE, confirm='app'):
        return await self.request('POST', '/services/' + quote(service, safe='') + '/restart', expected,
                                  json={'instance': instance, 'confirm': confirm}, headers=self.headers)

    async def test_list_partial_cache_actions_and_logs(self):
        result = await self.request('GET', '/services', headers=self.headers)
        self.assertEqual(result['errors'][0]['source'], 'other')
        self.assertNotIn('Env', str(result))
        calls = lambda: sum(args[3] != 'events' for args, _ in self.fake.calls)
        self.assertEqual(calls(), 3)
        await self.request('GET', '/services', headers=self.headers)
        self.assertEqual(calls(), 3)
        await self.action()
        await self.request('GET', '/services', headers=self.headers)
        self.assertEqual(calls(), 8)
        result = await self.request('GET', '/services/' + quote(SERVICE, safe='') + '/logs?lines=3000',
                                    headers=self.headers)
        self.assertEqual(len(result['text']), LOG_LIMIT)
        self.assertTrue(result['text'].endswith('last'))
        self.assertIn('2000', self.fake.calls[-1][0])
        self.assertEqual(self.fake.calls[-1][0][-1], INSTANCE)

    async def test_unknown_option_like_recreated_protected_and_self(self):
        await self.request('GET', '/services/docker:local:unknown/logs', 404, headers=self.headers)
        await self.action('docker:local:-option', 404)
        self.assertEqual((await self.action(expected=409, instance='0' * 64))['error']['code'], 'changed')
        self.assertEqual((await self.action(expected=409, confirm='wrong'))['error']['code'], 'confirm_name')
        await self.action('systemd:user:pitocore.service', 403)
        self.assertFalse(self.fake.started.is_set())

    async def test_two_actions_at_once(self):
        self.fake.release.clear()
        first = asyncio.create_task(self.action())
        try:
            await asyncio.wait_for(self.fake.started.wait(), 2)
            self.assertEqual((await self.action(expected=409))['error']['code'], 'busy')
        finally:
            self.fake.release.set()
            await first


class MetricsTests(CoreTest):
    def app_options(self):
        self.metrics = Metrics(5, lambda: self.now)
        return {'metrics': self.metrics}

    async def test_shared_metrics_and_top_processes(self):
        device = await self.register()
        headers = await self.sign_in(device)
        machine = await self.request('GET', '/machine', headers=headers)
        self.assertEqual(machine, await self.request('GET', '/machine', headers=headers))
        self.assertTrue({'name', 'os', 'uptime_seconds', 'cpu', 'ram', 'disks', 'temperature', 'battery'} <= machine.keys())
        self.metrics.record(self.now, machine, [{'cpu': n, 'ram': 20 - n, 'name': str(n)} for n in range(20)])
        processes = await self.request('GET', '/machine/processes?by=ram', headers=headers)
        self.assertEqual([p['name'] for p in processes['processes']], [str(i) for i in range(12)])
        self.assertTrue(processes['more'])


class ProcessTests(unittest.IsolatedAsyncioTestCase):
    async def test_stream_frames_lines_and_skips_overlong_output(self):
        lines = []
        code = 'import sys; sys.stdout.write("start\\r\\n" + "x" * 5000 + "\\ndie\\n")'
        self.assertEqual(await run(sys.executable, '-c', code, on_line=lines.append, limit=128), (0, ''))
        self.assertEqual(lines, ['start', 'die'])

    async def test_output_caps_and_timeout(self):
        code = 'import sys; sys.stdout.write("a" * 100000 + "end")'
        self.assertEqual(await run(sys.executable, '-c', code, limit=8, tail=True), (0, 'aaaaaend'))
        with self.assertRaises(ApiError) as cap:
            await run(sys.executable, '-c', code, limit=8)
        self.assertEqual(cap.exception.code, 'too_much_output')
        with self.assertRaises(ApiError) as timeout:
            await run(sys.executable, '-c', 'import time; time.sleep(10)', timeout=0.2)
        self.assertEqual(timeout.exception.code, 'timeout')
