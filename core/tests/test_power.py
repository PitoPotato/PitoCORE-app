import ctypes as ct
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

from pitocore.alerts import Alerts
from pitocore.battery import DEFAULT_SHUTDOWN, Battery, can_power_off
from pitocore.errors import ApiError
from pitocore.events import Events
from pitocore.http import CORE
from pitocore.power import WindowsBatteryState, decode_windows, linux_power
from pitocore.state import State
from pitocore.watch import DEFAULTS
from test_core_auth import CoreTest


class PowerReadingTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def supply(self, name, **fields):
        path = self.root / name
        path.mkdir(exist_ok=True)
        for key, value in fields.items():
            (path / key).write_text(str(value), encoding='utf-8')
        return path

    def test_laptop_charge_units_and_adapter_take_precedence(self):
        self.supply('ADP1', type='Mains', online=1)
        self.supply('BAT1', type='Battery', present=1, status='Not charging', capacity=90,
                    cycle_count=0, charge_full=1924000, charge_full_design=3316000, charge_now=1728000,
                    current_now=-500000, voltage_now=11400000, voltage_min_design=11400000,
                    serial_number='fixture-excluded')
        mains, battery = linux_power(self.root)
        self.assertIs(mains, True)
        self.assertEqual(battery, {
            'percent': 90, 'state': 'idle', 'watts': 5.7, 'seconds_left': None, 'seconds_to_full': None,
            'volts': 11.4, 'celsius': None, 'energy_wh': 19.6992, 'full_wh': 21.9336, 'design_wh': 37.8024,
            'health': 58.0, 'cycles': None, 'technology': None,
        })
        self.supply('BAT1', status='Discharging')
        mains, battery = linux_power(self.root)
        self.assertIs(mains, True)
        self.assertEqual((battery['state'], battery['seconds_left']), ('discharging', 12442))
        self.assertEqual(linux_power(self.root, quick=True), (True, {'percent': 90}))

    def test_energy_variant_and_two_batteries(self):
        for name, now, cap in [('BAT0', 20000000, 50), ('BAT1', 30000000, 75)]:
            self.supply(name, type='Battery', status='Charging', capacity=cap, energy_now=now,
                        energy_full=40000000, energy_full_design=50000000,
                        power_now=-5000000, temp=235, technology='Li-ion', cycle_count=12)
        self.supply('AC', type='Mains', online=0)
        self.supply('C', type='USB_C', online=1)
        mains, battery = linux_power(self.root)
        self.assertIs(mains, True)
        self.assertEqual((battery['energy_wh'], battery['full_wh'], battery['design_wh'], battery['watts']),
                         (50, 80, 100, 10))
        self.assertEqual((battery['health'], battery['percent'], battery['seconds_to_full'], battery['celsius']),
                         (80, 62.5, 10800, 23.5))
        self.assertEqual((battery['cycles'], battery['technology']), (12, 'Li-ion'))
        self.supply('C', online=0)
        self.assertEqual(linux_power(self.root, quick=True), (False, {'percent': 62.5}))

    def test_missing_and_bad_data_stays_unknown(self):
        self.supply('BAT1', type='Battery', status='Discharging', capacity='?', voltage_now=10000000,
                    charge_full=2000000, power_now='', current_now='1_000', cycle_count='')
        self.assertEqual(linux_power(self.root, quick=True), (False, {'percent': None}))
        mains, battery = linux_power(self.root)
        self.assertIs(mains, False)
        for key in ('watts', 'seconds_left', 'percent', 'cycles'):
            self.assertIsNone(battery[key])
        self.assertEqual(battery['full_wh'], 20)
        adapter = self.supply('AC', type='Mains', online='')
        self.assertIsNone(linux_power(self.root)[0])
        original = Path.read_text

        def read(path, *args, **kwargs):
            if path == adapter / 'online':
                raise PermissionError
            return original(path, *args, **kwargs)

        with patch.object(Path, 'read_text', read):
            self.assertIsNone(linux_power(self.root)[0])
        self.supply('BAT1', status='Not charging')
        (adapter / 'online').unlink()
        self.assertEqual(linux_power(self.root, quick=True), (None, {'percent': None}))

    def test_no_battery_and_peripheral_batteries(self):
        self.assertEqual(linux_power(self.root), (None, None))
        self.assertEqual(linux_power(self.root / 'missing'), (None, None))
        self.supply('mouse', type='Battery', scope='Device', status='Discharging', capacity=40)
        self.supply('absent', type='Battery', present=0, status='Discharging', capacity=40)
        self.assertEqual(linux_power(self.root), (None, None))
        self.supply('AC', type='Mains', online=1)
        self.assertEqual(linux_power(self.root), (True, None))

    def test_windows_decodes_signed_rate_and_unknowns(self):
        self.assertEqual(ct.sizeof(WindowsBatteryState), 32)
        data = WindowsBatteryState(present=1, rate=-4500, discharging=1, remaining=9000,
                                   max_capacity=20000, estimated=0xffffffff)
        mains, battery = decode_windows(data, 45)
        self.assertIs(mains, False)
        self.assertEqual((battery['state'], battery['watts'], battery['seconds_left']), ('discharging', 4.5, 7200))
        self.assertEqual((battery['energy_wh'], battery['design_wh'], battery['full_wh']), (9, 20, None))
        data.rate, data.remaining, data.max_capacity = -0x80000000, 0xffffffff, 0xffffffff
        self.assertIsNone(decode_windows(data, None)[1]['watts'])
        self.assertIsNone(decode_windows(data, None)[1]['energy_wh'])
        data.rate, data.ac_online, data.discharging = 0, 1, 0
        self.assertEqual(decode_windows(data, 100)[1]['watts'], 0)
        data.present = 0
        self.assertEqual(decode_windows(data, None), (True, None))


class OutageTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.real_action = self.enterContext(patch('pitocore.battery.power_off', AsyncMock(
            side_effect=AssertionError('A real power-off must never be reached by tests'))))
        self.addCleanup(self.real_action.assert_not_awaited)
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.now, self.steady, self.boot = datetime(2026, 12, 28, 12).timestamp(), 0, 'first-boot'
        self.state = State(self.root, lambda: self.now)
        self.addCleanup(self.state.close)
        self.alerts = Alerts(self.state, Events(None), lambda: self.now)
        self.read = Mock(return_value=(True, {'percent': 95}))
        self.probe = AsyncMock(return_value=True)
        self.action = AsyncMock(return_value=True)
        await self.restart()

    async def restart(self, *, linux=True):
        self.monitor = Battery(self.state, self.alerts, reader=self.read, clock=lambda: self.steady,
                               boot=lambda: self.boot, linux=linux, probe=self.probe, action=self.action)
        await self.monitor.start(DEFAULTS)

    async def tick(self, mains, percent=90, advance=0, *, verify=None):
        self.now += advance
        self.steady += advance
        self.read.return_value = mains, {'percent': percent}
        self.read.side_effect = [(mains, {'percent': percent}), verify] if verify is not None else None
        await self.monitor.tick()

    async def open_cut(self, percent=12):
        await self.tick(True)
        await self.tick(False, percent, 5)
        await self.tick(False, percent, 10)

    async def kinds(self):
        return {row['kind'] for row in await self.alerts.active()}

    async def test_confirmation_flicker_and_whole_cut_alert(self):
        await self.tick(True)
        start = self.now + 5
        await self.tick(False, 80, 5)
        await self.tick(None, None, 5)
        self.assertEqual(await self.kinds(), set())
        await self.tick(False, 70, 5)
        active, = await self.alerts.active()
        self.assertEqual(active['data'], {'began': start, 'percent': 70})
        await self.tick(True, 69, 5)
        await self.tick(False, 68, 55)
        restored = self.now + 5
        await self.tick(True, 69, 5)
        await self.tick(None, None, 55)
        self.assertEqual((await self.alerts.active())[0]['id'], active['id'])
        await self.tick(True, 71, 5)
        row, = await self.alerts.recent(10)
        self.assertEqual(row['id'], active['id'])
        self.assertEqual(row['ended'], restored)
        self.assertEqual(row['data'], {'began': start, 'ended': restored, 'exact': True, 'seconds': 75,
                                       'start_percent': 80, 'end_percent': 68, 'machine_off': False})
        self.assertEqual((await self.monitor.describe({}))['outages'][0]['ended'], restored)

    async def test_restart_resumes_open_row_and_closes_with_boot_evidence(self):
        await self.tick(False, 60)
        await self.tick(False, 59, 10)
        prior = self.monitor.outage.copy()
        self.assertFalse(prior['began_exact'])
        await self.restart()
        await self.tick(False, 57, 80)
        self.assertEqual(self.monitor.outage['id'], prior['id'])
        self.assertFalse(self.monitor.outage['machine_off'])
        self.boot = 'second-boot'
        await self.restart()
        await self.tick(None, None, 75)
        self.assertIsNotNone(self.monitor.outage)
        await self.tick(True, 57, 5)
        row, = (await self.monitor.describe({}))['outages']
        self.assertEqual((row['id'], row['ended'], row['ended_exact'], row['machine_off']),
                         (prior['id'], self.now, False, True))
        self.assertFalse((await self.alerts.recent(1))[0]['data']['exact'])

    async def test_same_boot_and_backward_wall_clock(self):
        await self.open_cut(50)
        began = self.monitor.outage['began']
        self.now -= 300
        await self.tick(True, 51)
        await self.tick(True, 51, 60)
        row, = (await self.monitor.describe({}))['outages']
        self.assertGreaterEqual(row['ended'], began)
        self.assertFalse(row['ended_exact'])
        await self.open_cut(50)
        await self.restart()
        await self.tick(True, 51, 80)
        latest = (await self.monitor.describe({}))['outages'][0]
        self.assertFalse(latest['machine_off'])
        self.assertFalse(latest['ended_exact'])

    async def test_legacy_alert_clears_and_power_switch_still_logs_cut(self):
        await self.alerts.set('power', 'machine', 'warning', 'Running on battery', {})
        await self.restart()
        self.assertEqual(await self.kinds(), set())
        await self.monitor.alert_settings(DEFAULTS | {'power': False})
        before = self.state.db.total_changes
        await self.tick(True, 80)
        await self.tick(True, 85, 5)
        self.assertEqual(self.state.db.total_changes, before)
        await self.open_cut(80)
        self.assertEqual(await self.kinds(), set())
        initial = self.state.one('SELECT seen FROM outages')['seen']
        await self.tick(False, 79, 5)
        self.assertEqual(self.state.one('SELECT seen FROM outages')['seen'], initial)
        await self.tick(False, 78, 25)
        self.assertEqual(self.state.one('SELECT seen FROM outages')['seen'], self.now)
        await self.tick(True, 77, 5)
        await self.tick(True, 77, 60)
        row, = (await self.monitor.describe({}))['outages']
        self.assertEqual(row['end_percent'], 78)

    async def test_months_by_local_start_and_retention(self):
        self.now = datetime(2026, 12, 31, 23, 59, 50).timestamp()
        await self.open_cut(90)
        result = await self.monitor.describe({})
        self.assertEqual(len(result['months']), 12)
        self.assertEqual(result['months'][-2], {'month': '2026-12', 'count': 1, 'seconds': 10, 'longest': 10})
        self.assertEqual(result['months'][-1]['count'], 0)
        await self.tick(True, 92, 15)
        await self.tick(True, 92, 60)
        self.assertEqual((await self.monitor.describe({}))['months'][-2]['seconds'], 25)
        old = datetime(2024, 1, 1)
        with self.state.write():
            self.state.db.executemany('INSERT INTO outages(began,began_exact,ended,seen) VALUES (?,1,?,?)',
                                      [(t, t + 10, t) for t in range(1000, 2000)])
            self.state.db.executemany('INSERT INTO battery_health(day,health,full_wh) VALUES (?,50,20)',
                                      [((old + timedelta(days=n)).date().isoformat(),) for n in range(750)])
        await self.open_cut(90)
        health = {'health': 58, 'full_wh': 21.9, 'cycles': None}
        await self.monitor.health({'ts': self.now, 'battery': health | {'health': 60}})
        await self.monitor.health({'ts': self.now + 5, 'battery': health})
        report = await self.monitor.describe({})
        self.assertEqual(self.state.one('SELECT count(*) FROM outages')[0], 1000)
        self.assertEqual(self.state.one('SELECT count(*) FROM battery_health')[0], 751)
        self.assertEqual((len(report['outages']), len(report['health'])), (100, 730))
        self.assertEqual(report['health'][-1], {'day': '2027-01-01'} | health)

    async def enable(self):
        await self.monitor.configure({'enabled': True, 'percent': 15, 'delay': 60})

    async def test_shutdown_disabled_unsupported_and_probe_cache(self):
        await self.open_cut()
        await self.tick(False, 10, 120)
        self.assertIsNone(self.monitor.at)
        self.probe.assert_not_awaited()
        self.action.assert_not_awaited()
        self.probe.return_value = False
        with self.assertRaises(ApiError) as error:
            await self.enable()
        self.assertEqual(error.exception.code, 'unsupported')
        self.probe.return_value = True
        self.assertFalse((await self.monitor.describe({}))['shutdown']['available'])
        self.probe.assert_awaited_once()
        self.steady += 180
        await self.enable()
        await self.restart(linux=False)
        await self.tick(False, 10, 180)
        self.assertIsNone(self.monitor.at)
        self.assertFalse((await self.monitor.describe({}))['shutdown']['available'])
        self.action.assert_not_awaited()

    async def test_shutdown_success_runs_once_across_restart(self):
        await self.enable()
        await self.open_cut(15)
        self.assertEqual(self.monitor.at, self.now + 60)
        self.now -= 120
        await self.tick(False, 14, 59)
        self.action.assert_not_awaited()
        await self.tick(False, 14, 1, verify=(False, {'percent': 13}))
        self.action.assert_awaited_once()
        self.assertNotIn('battery_shutdown', await self.kinds())
        await self.restart()
        await self.tick(False, 5, 120)
        self.action.assert_awaited_once()

    async def test_cancel_replug_disable_and_percentage_recovery_stop_countdown(self):
        await self.enable()
        with self.assertRaises(ApiError):
            await self.monitor.cancel()
        await self.open_cut(14)
        await self.tick(False, 16, 5)
        self.assertIsNone(self.monitor.at)
        await self.tick(False, 15, 5)
        await self.tick(True, 12, 5)
        self.assertIsNone(self.monitor.at)
        await self.tick(False, 15, 5)
        await self.monitor.configure(DEFAULT_SHUTDOWN)
        self.assertIsNone(self.monitor.at)
        await self.enable()
        await self.tick(False, 14, 5)
        await self.monitor.cancel()
        await self.restart()
        await self.tick(False, 9, 120)
        self.assertIsNone(self.monitor.at)
        self.assertTrue((await self.monitor.describe({}))['outages'][0]['cancelled'])
        self.action.assert_not_awaited()

    async def test_unknown_or_changed_final_reading_stops_shutdown(self):
        await self.enable()
        await self.open_cut(14)
        await self.tick(None, None, 60)
        self.assertIsNone(self.monitor.at)
        for reading in ((True, {'percent': 8}), (False, None), (False, {'percent': 16})):
            await self.tick(False, 10, 5)
            self.assertIsNotNone(self.monitor.at)
            await self.tick(False, 9, 60, verify=reading)
            self.assertIsNone(self.monitor.at)
        self.action.assert_not_awaited()

    async def test_shutdown_failure_becomes_one_ended_event(self):
        await self.enable()
        await self.open_cut()
        self.action.side_effect = OSError
        await self.tick(False, 7, 60, verify=(False, {'percent': 6}))
        await self.tick(False, 5, 120)
        row, = await self.alerts.recent(1)
        self.assertEqual((row['kind'], row['data'], row['since']), ('battery_shutdown_failed', {'percent': 6}, row['ended']))
        self.action.assert_awaited_once()

    async def test_capability_accepts_only_yes(self):
        with patch('pitocore.battery.run', new_callable=AsyncMock) as runner:
            for reply, expected in [((0, 's "yes"\n'), True), ((0, 's "challenge"'), False), ((1, 's "yes"'), False)]:
                runner.return_value = reply
                self.assertIs(await can_power_off(), expected)
            self.assertEqual(runner.call_args.args[-1], 'CanPowerOff')
            self.assertEqual(runner.call_args.kwargs['timeout'], 3)


class BatteryRoutes(CoreTest):
    async def asyncSetUp(self):
        self.probe = AsyncMock(return_value=True)
        self.read = Mock(return_value=(True, None))
        self.enterContext(patch('pitocore.http.Battery', side_effect=lambda state, alerts: Battery(
            state, alerts, reader=self.read, boot=lambda: 'fixture', clock=lambda: self.now, linux=True, probe=self.probe)))
        await super().asyncSetUp()
        self.core = self.client.server.app[CORE]

    async def test_status_and_control_routes(self):
        view = await self.sign_in(await self.register(('view',)))
        await self.request('GET', '/battery', 401)
        status = await self.request('GET', '/battery', headers=view)
        self.assertEqual(set(status), {'battery', 'on_mains', 'outages', 'months', 'health', 'shutdown'})
        self.assertIsNone(status['battery'])
        self.assertEqual(status['shutdown'], DEFAULT_SHUTDOWN | {'at': None, 'available': True})
        self.assertIs(status['on_mains'], True)
        machine = await self.request('GET', '/machine', headers=view)
        self.assertIn('battery', machine['core']['features'])
        self.core.metrics.current.update(on_mains=True, battery={'percent': 91, 'state': 'idle', 'watts': 0,
                                                                 'seconds_left': None, 'health': 58})
        self.assertEqual((await self.request('GET', '/machine', headers=view))['battery'],
                         {'percent': 91, 'state': 'idle', 'watts': 0, 'seconds_left': None, 'charging': True})
        await self.request('PUT', '/battery/shutdown', 403, headers=view, json=DEFAULT_SHUTDOWN)
        await self.request('POST', '/battery/shutdown/cancel', 403, headers=view)
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        device = await self.register(('view', 'control'))
        control = await self.sign_in(device)
        await self.request('PUT', '/battery/shutdown', 403, headers=control, json=DEFAULT_SHUTDOWN)
        await self.unlock(device, control)
        for invalid in ({}, DEFAULT_SHUTDOWN | {'enabled': 1}, DEFAULT_SHUTDOWN | {'percent': 4},
                        DEFAULT_SHUTDOWN | {'percent': 51}, DEFAULT_SHUTDOWN | {'delay': 59},
                        DEFAULT_SHUTDOWN | {'delay': 601}, DEFAULT_SHUTDOWN | {'percent': True},
                        DEFAULT_SHUTDOWN | {'extra': 1}):
            await self.request('PUT', '/battery/shutdown', 400, headers=control, json=invalid)
        await self.request('PUT', '/battery/shutdown', 400, headers=control,
                           data='{"enabled":true,"enabled":false,"percent":15,"delay":60}')
        await self.request('POST', '/battery/shutdown/cancel', 409, headers=control)
        settings = {'enabled': True, 'percent': 15, 'delay': 60}
        self.probe.return_value = False
        self.now += 180
        await self.request('PUT', '/battery/shutdown', 409, headers=control, json=settings)
        self.now += 180
        self.probe.return_value = True
        await self.request('PUT', '/battery/shutdown', headers=control, json=settings)
        self.read.return_value = False, {'percent': 10}
        await self.core.battery.tick()
        self.now += 10
        await self.core.battery.tick()
        await self.request('POST', '/battery/shutdown/cancel', 204, headers=control)
        self.assertEqual([(row['action'], row['result']) for row in self.state.audits(2)],
                         [('battery.shutdown.cancel', 'ok'), ('battery.shutdown.settings', 'ok')])
