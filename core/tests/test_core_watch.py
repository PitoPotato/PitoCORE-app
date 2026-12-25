import asyncio
import tempfile
from pathlib import Path
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch

from pitocore.alerts import Alerts, KEEP
from pitocore.config import Config, DockerSource
from pitocore.docker import Docker
from pitocore.events import Events
from pitocore.services import Services
from pitocore.state import State
from pitocore.watch import DEFAULTS, Watch
from test_core_auth import CoreTest


class AlertSettingsRoutes(CoreTest):
    async def test_settings_are_persisted_audited_and_require_unlock(self):
        device = await self.register(('view', 'control'))
        session = await self.sign_in(device)
        self.assertEqual(await self.request('GET', '/alerts/settings', headers=session), DEFAULTS)
        await self.request('PUT', '/alerts/settings', 403, headers=session, json={'cpu': None})
        await self.unlock(device, session)
        await self.request('PUT', '/alerts/settings', 400, headers=session, json={'ram': True})
        settings = await self.request('PUT', '/alerts/settings', headers=session, json={'cpu': None, 'minutes': 1.5})
        self.assertEqual(settings, DEFAULTS | {'cpu': None, 'minutes': 1.5})
        self.assertEqual(await self.request('GET', '/alerts/settings', headers=session), settings)
        self.assertEqual(self.state.audits(1)[0]['action'], 'alerts.settings')


class WatchTests(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.state = State(Path(temporary.name))
        self.addCleanup(self.state.close)
        self.alerts = Alerts(self.state, Events(None))
        self.now = 0
        self.watch = Watch(self.state, self.alerts, clock=lambda: self.now)

    async def kinds(self):
        return {item['kind'] for item in await self.alerts.active()}

    async def test_busy_source_is_evaluated_on_third_read_and_read_again(self):
        source = DockerSource('busy', 'unix:///fake/busy')
        services = Services(Config(Path('.'), docker=(source,)))
        docker = self.watch.docker = Docker(services, None, None, None, jobs=object())
        finished = asyncio.Event()
        reads, evaluated = 0, []

        async def watch_stream(_):
            await asyncio.Future()

        async def inventory(source, **_):
            nonlocal reads
            reads += 1
            if reads <= 3:
                services.invalidate(source.name)
            return reads

        async def evaluate(name, result, _):
            evaluated.append(result)
            if result == 3:
                self.assertIn(name, self.watch.dirty)
            if result == 4:
                finished.set()

        with patch.object(services, 'watch_docker', watch_stream), patch.object(docker, 'inventory', inventory), \
                patch.object(self.watch, 'containers', evaluate), patch('pitocore.watch.EVENT_JOIN', 0):
            task = asyncio.create_task(self.watch.run(lambda _: None, asyncio.Event()))
            try:
                await asyncio.wait_for(finished.wait(), 2)
                self.assertEqual(evaluated, [3, 4])
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)

    async def test_threshold_duration_hysteresis_and_disable(self):
        sample = {'cpu': 91, 'ram': {'percent': 92}, 'disks': [{'mount': '/fixture', 'percent': 91}],
                  'temperature': [{'celsius': 86}]}
        await self.watch.sample(sample)
        self.assertEqual(await self.kinds(), {'disk'})
        self.now += 299
        await self.watch.sample(sample)
        self.assertEqual(await self.kinds(), {'disk'})
        self.now += 1
        await self.watch.sample(sample)
        self.assertEqual(await self.kinds(), {'disk', 'cpu', 'ram', 'temperature'})
        await self.watch.sample(sample | {'cpu': 86})
        self.assertIn('cpu', await self.kinds())
        await self.watch.sample(sample | {'cpu': 85})
        self.assertNotIn('cpu', await self.kinds())
        await self.watch.configure({'temperature': None})
        self.assertNotIn('temperature', await self.kinds())

    async def test_active_alert_survives_retention(self):
        await self.alerts.set('cpu', 'machine', 'warning', 'High CPU', {})
        for index in range(KEEP + 1):
            await self.alerts.set('disk', str(index), 'warning', 'Full disk', {})
            await self.alerts.clear('disk', str(index))
        self.assertEqual(await self.kinds(), {'cpu'})
        self.assertEqual(len(await self.alerts.recent(KEEP)), KEEP)

    async def test_containers_finish_stop_restart_recreate_ignore_and_delete(self):
        target = 'docker:test:app'
        fixture = {'id': target, 'instance': 'a' * 64}

        async def observe(phase, code=1, policy='no', health='healthy', row=fixture, started='2026-01-01', settings=DEFAULTS):
            await self.watch.containers('test', [(row, {'State': {'Status': phase, 'ExitCode': code,
                                                                  'StartedAt': started, 'Health': {'Status': health}},
                                                       'HostConfig': {'RestartPolicy': {'Name': policy}}})], settings)

        await observe('exited', started='0001-01-01')
        self.now += 31
        await observe('exited', code=0)
        self.assertEqual(await self.kinds(), set())
        await observe('exited')
        self.now += 29
        await observe('exited')
        self.assertEqual(await self.kinds(), set())
        await observe('running', row=fixture | {'instance': 'b' * 64})
        self.now += 1
        await observe('running')
        self.assertEqual(await self.kinds(), set())
        await self.watch.stopped('test', (fixture['instance'],))
        await observe('exited')
        self.now += 31
        await observe('exited')
        self.assertEqual(await self.kinds(), set())
        await observe('restarting')
        self.now += 30
        await observe('restarting')
        self.assertEqual(await self.kinds(), {'container_stopped'})
        await observe('running', health='unhealthy')
        self.assertEqual(await self.kinds(), {'container_unhealthy'})
        await observe('running', health='unhealthy', settings=DEFAULTS | {'ignore': [target]})
        self.assertEqual(await self.kinds(), set())
        await observe('running', health='unhealthy')
        await self.watch.containers('test', [], DEFAULTS)
        self.assertEqual(await self.kinds(), set())
