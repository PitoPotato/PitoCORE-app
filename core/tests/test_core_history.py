import asyncio
import tempfile
import unittest
from pathlib import Path

from pitocore.config import Config
from pitocore.history import DAY, FIVE_MINUTES, HOUR, History
from pitocore.metrics import Metrics
from test_core_auth import CoreTest

BASE = 1_800_000_000


def sample(ts, cpu=10, battery=None, disk=None, mains=None):
    return {'ts': ts, 'cpu': cpu, 'ram': {'percent': 40},
            'disks': [{'device': 'fixture-disk', 'percent': disk}] if disk is not None else [],
            'temperature': [{'sensor': 'fixture-sensor', 'label': 'CPU', 'celsius': -2}],
            'battery': {'percent': battery} if battery is not None else None, 'on_mains': mains}


def populated(history):
    return [point for point in history['samples'] if point['cpu'] is not None]


class HistoryStoreTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'data'
        self.now = BASE
        self.store = self.open_store()

    def open_store(self, days=365, seconds=5):
        store = History(self.folder, days, seconds, lambda: self.now, monotonic=None)
        self.addCleanup(store.close)
        return store

    def test_battery_watts_only_in_ranges_that_have_rate_samples(self):
        self.store.add(sample(BASE - 20, battery=80))
        self.store.add(sample(BASE - 10) | {'battery': {'percent': 70, 'watts': 5.2}})
        self.assertTrue(all('battery_watts' not in point
                            for point in self.store.query(BASE - 25, BASE - 15)['samples']))
        points = self.store.query(BASE - 25, BASE)['samples']
        self.assertEqual([p['battery_watts'] for p in points if p['battery_watts'] is not None],
                         [{'avg': 5.2, 'max': 5.2}])

    def test_retention_and_boundaries_between_resolutions(self):
        for delta in (366 * DAY, 150 * DAY, 31 * DAY, 30 * DAY, 29 * DAY, 2 * DAY + 5, 2 * DAY,
                      2 * DAY - 5, 24 * HOUR, 0):
            self.store.add(sample(BASE - delta, cpu=delta))
        with self.store.lock:
            raw, five, hourly = [self.store.db.execute('SELECT min(ts) FROM history WHERE period=?',
                                                       (step,)).fetchone()[0] for step in (0, FIVE_MINUTES, HOUR)]
        self.assertEqual(raw, BASE - 2 * DAY)
        self.assertEqual(five, BASE - 30 * DAY)
        self.assertEqual(hourly, BASE - 150 * DAY)

        raw_response = self.store.query(BASE - DAY - 60, BASE - DAY + 60)
        self.assertEqual(raw_response['source_resolutions_seconds'], [5])
        self.assertEqual(raw_response['oldest'], BASE - 150 * DAY)
        five_response = self.store.query(BASE - 2 * DAY - 150, BASE - 2 * DAY + 120)
        self.assertEqual(five_response['source_resolutions_seconds'], [FIVE_MINUTES])
        self.assertEqual([row['cpu']['max'] for row in populated(five_response)], [2 * DAY + 5, 2 * DAY])
        hourly_response = self.store.query(BASE - 30 * DAY - HOUR, BASE - 30 * DAY + HOUR)
        self.assertEqual(hourly_response['source_resolutions_seconds'], [HOUR])
        self.assertEqual([row['cpu']['max'] for row in populated(hourly_response)], [30 * DAY])

    def test_restart_preserves_partial_rollups_spikes_and_ignores_clock_rollback(self):
        self.store.add(sample(BASE - 60, 95, 91, 42, True))
        self.store.add(sample(BASE - 45, 30, 65, 55, False))
        self.store.close()
        self.store = self.open_store()
        self.store.add(sample(BASE - 45, 100, 5, 90, True))
        self.now = BASE - 49
        self.store.add(sample(BASE - 49, 110, 0, 100, True))
        self.store.add(sample(BASE - 30, 25, 68, 60, True))
        self.now = BASE + 3 * DAY
        self.store.add(sample(self.now))
        five = self.store.query(BASE - FIVE_MINUTES, BASE)
        self.assertEqual(five['source_resolutions_seconds'], [FIVE_MINUTES])
        self.assertEqual(populated(five)[0]['cpu'], {'avg': 50, 'max': 95})
        self.now = BASE + 31 * DAY
        self.store.add(sample(self.now))
        points = populated(self.store.query(BASE - HOUR, BASE, 12))
        self.assertEqual(len(points), 1)
        point = points[0]
        self.assertEqual(point['cpu'], {'avg': 50, 'max': 95})
        self.assertEqual(point['battery'], {'avg': 74.667, 'max': 91, 'min': 65})
        self.assertEqual(point['on_mains'], {'avg': 0.667, 'max': True})
        self.assertEqual(point['disks']['fixture-disk'], {'avg': 52.333, 'max': 60})
        self.assertEqual(point['temperature']['fixture-sensor/CPU'], {'avg': -2, 'max': -2})
        self.assertEqual(self.store.query(BASE - HOUR, BASE)['source_resolutions_seconds'], [HOUR])

    def test_gaps_and_a_disk_appearing_and_disappearing(self):
        self.store.add(sample(BASE - 50))
        self.store.add(sample(BASE - 45, disk=70))
        self.store.add(sample(BASE - 10, battery=30))
        history = self.store.query(BASE - 50, BASE)
        self.assertLessEqual(len(history['samples']), 300)
        self.assertEqual(history['gaps'], [{'from': BASE - 44, 'to': BASE - 10}])
        rows = populated(history)
        self.assertIsNone(rows[0]['disks']['fixture-disk'])
        self.assertEqual(rows[1]['disks']['fixture-disk']['max'], 70)
        self.assertIsNone(rows[2]['disks']['fixture-disk'])
        self.assertTrue(any(row['cpu'] is None and row['disks']['fixture-disk'] is None for row in history['samples']))
        self.assertIsNone(rows[1]['battery'])
        self.assertIsNone(rows[0]['on_mains'])

    def test_short_hourly_retention_keeps_the_other_tiers(self):
        other = History(self.folder.parent / 'short', 1, 5, lambda: self.now, monotonic=None)
        self.addCleanup(other.close)
        other.add(sample(BASE - 20 * DAY))
        other.add(sample(BASE))
        self.assertEqual(other.query(BASE - 1)['oldest'], BASE - 20 * DAY)
        self.assertEqual(populated(other.query(BASE - 20 * DAY, BASE - 19 * DAY))[0]['cpu']['max'], 10)
        self.assertEqual(other.db.execute('SELECT count(*) FROM history WHERE period=3600').fetchone()[0], 1)

    def test_query_inside_exact_raw_boundary_uses_raw(self):
        self.now = BASE + 17
        cut = self.now - 2 * DAY
        self.store.add(sample(cut - 5, 95))
        self.store.add(sample(cut + 1, 10))
        self.store.add(sample(self.now, 20))
        result = self.store.query(cut, cut + 20)
        self.assertEqual(result['source_resolutions_seconds'], [5])
        self.assertEqual([point['cpu']['max'] for point in populated(result)], [10])

    def test_large_clock_correction_removes_future_and_preserves_valid_rollups(self):
        steady = 10
        store = History(self.folder.parent / 'jump', 365, 5, lambda: self.now, lambda: steady)
        self.addCleanup(store.close)
        store.add(sample(BASE + 1, 10))
        steady += 5
        store.add(sample(BASE + 40 * DAY, 999))
        steady += 5
        store.add(sample(BASE + 31, 99))
        steady += 5
        self.now = BASE + 15
        store.add(sample(self.now, 30))
        self.assertEqual(store.db.execute('SELECT max(last) FROM history').fetchone()[0], self.now)
        self.assertEqual(store.query(BASE, BASE + 16)['gaps'], [{'from': BASE + 2, 'to': BASE + 15}])
        for period in (FIVE_MINUTES, HOUR):
            payload = store.db.execute('SELECT metrics FROM history WHERE period=?', (period,)).fetchone()[0]
            self.assertIn('"cpu":[40,2,30]', payload)


class FixtureMetrics(Metrics):
    def measure(self):
        return self.clock(), sample(self.wall()), []


class HistoryAPITests(CoreTest):
    def app_options(self):
        return {'metrics': FixtureMetrics(5, lambda: self.now, lambda: BASE)}

    async def test_query_defaults_limits_and_invalid_ranges(self):
        device = await self.register(('view',))
        headers = await self.sign_in(device)
        result = await self.request('GET', '/machine/history', headers=headers)
        self.assertEqual(result['to'] - result['from'], DAY)
        self.assertEqual(result['oldest'], BASE)
        self.assertLessEqual(len(result['samples']), 300)
        self.assertEqual(populated(result)[0]['cpu']['max'], 10)

        for parameters in ({'from': 'invalid'}, {'to': -1}, {'from': BASE, 'to': BASE},
                           {'from': BASE + 1, 'to': BASE}, {'points': 9}, {'points': 1001}):
            with self.subTest(parameters=parameters):
                await self.request('GET', '/machine/history', 400, headers=headers, params=parameters)
        result = await self.request('GET', '/machine/history', headers=headers,
                                    params={'from': BASE - HOUR, 'to': BASE + 1, 'points': 10})
        self.assertLessEqual(len(result['samples']), 10)
        self.assertEqual(result['from'], BASE - HOUR)

    async def test_setting_range(self):
        self.assertEqual(Config.parse({}).history_days, 365)
        self.assertEqual(Config.parse({'history_days': 3650}).history_days, 3650)
        for value in (False, 0, 3651):
            with self.assertRaises(ValueError):
                Config.parse({'history_days': value})
