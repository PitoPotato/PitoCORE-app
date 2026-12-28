import tempfile
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock

from pitocore.alerts import Alerts
from pitocore.battery import Battery
from pitocore.errors import ApiError
from pitocore.events import Events
from pitocore.history import History
from pitocore.http import CORE
from pitocore.services import Services
from pitocore.state import State
from pitocore.watch import DEFAULTS, Watch
from test_core_auth import CoreTest


class NotificationRoutes(CoreTest):
    async def test_monitor(self):
        view = await self.sign_in(await self.register(('view',)))
        await self.request('GET', '/monitor', 401)
        status = await self.request('GET', '/monitor', headers=view)
        self.assertEqual(status['interval'], 30)
        self.assertEqual(status['sources'], [])
        self.assertIsNone(status['problem'])

    async def test_viewer_can_follow_test_by_id_and_old_client_can_read(self):
        view = await self.sign_in(await self.register(('view',)))
        await self.request('POST', '/alerts/test', 401)
        core = self.client.server.app[CORE]
        await core.alerts.set('ram', 'machine', 'warning', 'RAM high', {'limit': 90})
        before = core.events.counter
        test = await self.request('POST', '/alerts/test', headers=view)
        await self.request('POST', '/alerts/test', 429, headers=view)
        snapshot = await self.request('GET', '/alerts', headers=view)
        self.assertEqual(core.events.counter, before + 1)
        stream = core.events.snapshots['alerts'][1]
        self.assertEqual(stream['latest'], test['id'])
        self.assertEqual(stream['active'], snapshot['active'])
        self.assertEqual([r['kind'] for r in stream['active']], ['ram'])
        row, = snapshot['recent']
        self.assertEqual(row['id'], test['id'])
        self.assertEqual(row['since'], row['ended'])
        self.assertEqual(set(row), set(snapshot['active'][0]))
        self.now += 10
        await self.request('POST', '/alerts/test', headers=view)


class Notifications(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.now = 1000
        self.state = State(Path(tmp.name), lambda: self.now)
        self.addCleanup(self.state.close)
        self.events = Events(None)
        self.alerts = Alerts(self.state, self.events, self.state.clock)
        self.watch = Watch(self.state, self.alerts, clock=self.state.clock)

    async def kinds(self):
        return {r['kind'] for r in await self.alerts.active()}

    async def test_log_options_use_durations_and_preserve_the_old_default(self):
        calls = []

        async def fake(*args, **kwargs):
            calls.append(args)
            if 'inspect' in args:
                return 0, 'a' * 64 + ' /app'
            return 0, ''

        source = SimpleNamespace(name='fixture', host='fixture')
        services = Services(SimpleNamespace(docker=[source]), fake)
        await services.logs('docker:fixture:app', 50)
        self.assertIn('--timestamps', calls[-1])
        self.assertNotIn('--since', calls[-1])
        await services.logs('docker:fixture:app', 50, False, 3600)
        self.assertNotIn('--timestamps', calls[-1])
        self.assertEqual(calls[-1][calls[-1].index('--since') + 1], '3600s')

    async def test_clock_corrections_and_short_reboot(self):
        self.now = 200000
        uptime = 86400
        await self.watch.sample(dict(ts=self.now, uptime_seconds=uptime))
        for correction in (3600, -3600):
            self.now += 30 + correction
            uptime += 30
            await self.watch.sample(dict(ts=self.now, uptime_seconds=uptime))
            with self.subTest(correction=correction):
                self.assertEqual(await self.alerts.recent(10), [])
        last = self.now
        self.watch = Watch(self.state, self.alerts, clock=self.state.clock)
        for uptime in (5, 35):
            self.now = last + 12 + uptime
            await self.watch.sample(dict(ts=self.now, uptime_seconds=uptime))
        boot, = await self.alerts.recent(10)
        self.assertEqual(boot['kind'], 'machine_started')
        self.assertEqual(boot['data']['last_sample'], last)

    async def test_daily_report_and_reboot(self):
        history = History(self.state.folder, 10, 30, monotonic=None)
        self.addCleanup(history.close)
        self.now = datetime(2026, 5, 15, 8).timestamp()
        await self.watch.configure({'report_hour': 8})
        sample = dict(ts=self.now, cpu=10, ram={'percent': 30}, uptime_seconds=200,
                      disks=[dict(mount='/', device='fixture', percent=20)],
                      temperature=[dict(sensor='one', label='', celsius=60), dict(sensor='two', label='', celsius=50)])
        history.add(sample | {'ts': self.now - 30, 'cpu': 20, 'temperature': [dict(sensor='two', label='', celsius=70)]})
        history.add(sample)
        await self.inventory(self.container())
        await self.alerts.set('backup_failed', 'fixture', 'warning', 'Failed', {})
        await self.watch.sample(sample, history)
        report, = await self.alerts.recent(10)
        self.assertEqual(report['data']['cpu'], {'avg': 15, 'max': 20})
        self.assertEqual(report['data']['temperature'], {'avg': 65, 'max': 70})
        self.assertEqual(report['data']['disk']['avg'], 20)
        self.assertEqual(report['data']['alerts'], 1)
        self.assertEqual(report['data']['running'], 1)
        self.watch = Watch(self.state, self.alerts, clock=self.state.clock)
        self.now += 30
        await self.watch.sample(sample | {'ts': self.now, 'uptime_seconds': 230}, history)
        self.assertEqual(await self.alerts.recent(10), [report])
        self.now += 86400 + 10800
        await self.watch.sample(sample | {'ts': self.now}, history)
        boot, previous = await self.alerts.recent(10)
        self.assertEqual(previous, report)
        self.assertEqual(boot['kind'], 'machine_started')
        self.assertEqual(boot['data']['last_sample'], sample['ts'] + 30)

    def container(self, name='app', instance='a', phase='running', unhealthy=False):
        return ({'id': 'docker:fixture:' + name, 'instance': instance * 64},
                {'State': {'Status': phase, 'ExitCode': 1, 'StartedAt': '2026-01-01',
                           'Health': {'Status': 'unhealthy' if unhealthy else 'healthy'}}})

    async def inventory(self, *rows, advance=0, settings=DEFAULTS):
        self.now += advance
        return await self.watch.containers('fixture', rows, settings)

    async def test_docker_restarts_during_stopped_alert_are_silent(self):
        row, item = self.container()
        await self.inventory((row, item))
        item['State']['Status'] = 'restarting'
        await self.inventory((row, item), advance=1)
        await self.inventory((row, item), advance=30)
        self.assertEqual(await self.kinds(), {'container_stopped'})
        for count in range(1, 5):
            item['RestartCount'] = count
            item['State'].update(Status='running', StartedAt=str(self.now))
            await self.inventory((row, item), advance=5)
            await self.inventory((row, item), advance=10)
            self.assertEqual(await self.kinds(), {'container_stopped'})
        self.assertFalse(await self.alerts.recent(10))

    async def test_docker_restarts_are_hourly_per_container_and_manual_restarts_are_unlimited(self):
        app, other = self.container(), self.container('other', 'b')
        await self.inventory(app, other)
        start = self.now

        async def restart(container, second, count):
            container[1]['RestartCount'] = count
            container[1]['State']['StartedAt'] = str(second)
            self.now = start + second
            await self.inventory(app, other)
            await self.inventory(app, other, advance=10)
            await self.inventory(app, other, advance=20)

        await restart(app, 45, 1)
        await restart(app, 90, 2)
        await restart(other, 135, 1)
        self.watch = Watch(self.state, self.alerts, clock=self.state.clock)
        await restart(app, 180, 3)
        await restart(app, 3645, 4)
        await restart(app, 3690, 0)
        await restart(app, 3735, 0)
        events = list(reversed(await self.alerts.recent(10)))
        self.assertEqual([(e['target'], e['since'] - start) for e in events], [
            (app[0]['id'], 55), (other[0]['id'], 145), (app[0]['id'], 3655),
            (app[0]['id'], 3700), (app[0]['id'], 3745)])
        self.assertTrue(all(e['kind'] == 'container_restarted' for e in events))

    async def test_recreate_restart_and_crash(self):
        await self.inventory(self.container())
        await self.inventory(advance=1)
        await self.inventory(self.container(instance='b'), advance=6)
        await self.inventory(self.container(instance='b'), advance=9)
        self.assertFalse(await self.alerts.recent(10))
        await self.inventory(self.container(instance='b'), advance=1)
        self.assertEqual((await self.alerts.recent(1))[0]['kind'], 'container_restarted')
        self.watch = Watch(self.state, self.alerts, clock=self.state.clock)
        await self.inventory(advance=2)
        await self.inventory(advance=10)
        self.assertEqual((await self.alerts.recent(1))[0]['kind'], 'container_removed')
        await self.inventory(self.container())
        await self.inventory(self.container(), advance=10)
        await self.inventory(self.container(phase='exited'))
        await self.inventory(self.container(phase='exited'), advance=30)
        self.assertEqual(await self.kinds(), {'container_stopped'})
        self.assertEqual([r['kind'] for r in await self.alerts.recent(10)],
                         ['container_started', 'container_removed', 'container_restarted'])

    async def test_required_and_unavailable(self):
        target = 'docker:fixture:app'
        settings = DEFAULTS | {'required': [target], 'ignore': [target]}
        await self.inventory(settings=settings)
        await self.watch.stopped('fixture', ['a' * 64])
        await self.inventory(self.container(phase='exited'), advance=29, settings=settings)
        self.assertEqual(await self.kinds(), set())
        await self.inventory(self.container(unhealthy=True), advance=1, settings=settings)
        self.assertEqual(await self.kinds(), {'container_required'})
        before = await self.alerts.active()
        self.watch = Watch(self.state, self.alerts, clock=self.state.clock)
        await self.inventory(settings=settings)
        self.assertEqual(await self.alerts.active(), before)
        self.assertEqual(await self.watch.containers('fixture', OSError(), settings), self.now + 60)
        self.now += 60
        await self.watch.containers('fixture', OSError(), settings)
        self.assertEqual(await self.kinds(), {'container_required', 'docker_unavailable'})
        await self.inventory(self.container(), settings=settings)
        self.assertEqual(await self.kinds(), set())
        self.assertNotIn('container_started', [r['kind'] for r in await self.alerts.recent(10)])

    async def test_batch_and_intentional_stop(self):
        await self.inventory()
        batch = [self.container(str(i)) for i in range(7)]
        for advance in (0, 10):
            await self.inventory(*batch, advance=advance, settings=DEFAULTS | {'ignore': ['docker:fixture:0']})
        row, = await self.alerts.recent(10)
        self.assertEqual(row['data'], {'count': 6})
        await self.watch.stopped('fixture', ['a' * 64])
        batch[0] = self.container('0', phase='exited')
        for advance in (0, 10):
            await self.inventory(*batch, advance=advance)
        self.assertEqual((await self.alerts.recent(1))[0]['kind'], 'container_stopped_ok')

    async def test_validation_and_legacy_write(self):
        clear = DEFAULTS['clear'] | {'cpu': 80}
        for invalid in ({'clear': {}}, {'clear': clear | {'cpu': 90}}, {'power': 1}, {'battery_low': True},
                        {'battery_critical': 101}, {'containers': ['oops']}, {'required': ['a' * 64]},
                        {'mute_until': self.now + 30 * 86400 + 1}, {'report_hour': 24}, {'report_hour': 3.5}):
            with self.subTest(invalid=invalid), self.assertRaises(ApiError):
                await self.watch.configure(invalid)
        await self.watch.configure({'clear': clear, 'power': False, 'battery_low': None})
        saved = await self.watch.configure({'cpu': 80})
        self.assertIsNone(saved['clear']['cpu'])
        self.assertFalse(saved['power'])
        self.assertIsNone(saved['battery_low'])

    async def test_hysteresis_labels_and_mute_expiry(self):
        await self.watch.configure({'minutes': 0, 'clear': DEFAULTS['clear'] | {'cpu': 70},
                                    'mute_until': self.now + 20})
        await self.watch.sample({'cpu': 95, 'disks': [{'mount': '/', 'percent': 99},
                                                       {'mount': '/fixture', 'percent': 91}]})
        snapshot = await self.alerts.snapshot()
        self.assertEqual(snapshot['mute_until'], self.now + 20)
        self.assertNotIn('/fixture', str(snapshot))
        self.assertIn({'mount': '/', 'value': 99, 'limit': 90}, [r['data'] for r in snapshot['active']])
        await self.watch.sample({'cpu': 71})
        self.assertTrue(all(r['data']['muted'] for r in await self.alerts.recent(2)))
        before = self.events.counter
        self.now += 20
        await self.watch.sample({'cpu': 71})
        self.assertGreater(self.events.counter, before)
        self.assertIsNone(self.events.snapshots['alerts'][1]['mute_until'])
        self.assertEqual(await self.kinds(), {'cpu'})
        await self.watch.sample({'cpu': 70})
        self.assertEqual(await self.kinds(), set())

    async def test_power(self):
        reading = True, {'percent': 9}
        self.watch.battery = battery = Battery(
            self.state, self.alerts, clock=self.state.clock, reader=lambda **_: reading,
            boot=lambda: 'fixture', action=AsyncMock(side_effect=AssertionError('No power-off in tests')))
        await battery.start(await self.watch.settings())

        async def sample(value, mains=False, advance=5):
            nonlocal reading
            self.now += advance
            reading = mains, {'percent': value}
            await battery.tick()
            return await self.kinds()

        self.assertEqual(await sample(9, True), set())
        self.assertEqual(await sample(20), set())
        self.assertEqual(await sample(20, advance=10), {'power', 'battery_low'})
        self.assertEqual(await sample(10), {'power', 'battery_low', 'battery_critical'})
        self.assertIn('battery_critical', await sample(14))
        self.assertEqual(await sample(15), {'power', 'battery_low'})
        self.assertEqual(await sample(25), {'power'})
        await self.watch.configure({'power': False})
        self.assertEqual(await sample(20), {'battery_low'})
        self.assertEqual(await sample(8, True), set())

    async def test_chatter_reserves_ended_incidents(self):
        await self.alerts.set('disk', 'fixture', 'warning', 'High', {})
        self.now += 1
        await self.alerts.clear('disk', 'fixture')
        for i in range(501):
            await self.alerts.event('container_started', str(i), 'info', 'Started', {})
        recent = (await self.alerts.snapshot())['recent']
        self.assertEqual(len(recent), 200)
        self.assertEqual(recent[-1]['kind'], 'disk')
        self.assertEqual(recent[0]['target'], '500')
