"""Persistent machine samples and their five-minute and hourly summaries."""
import json
import math
import threading
import time

from .errors import bad
from .state import database

DAY = 86400
FIVE_MINUTES = 300
HOUR = 3600
RAW_AGE = 2 * DAY
FIVE_MINUTE_AGE = 30 * DAY
DEFAULT_POINTS = 300
MAX_TIME = 253402300800  # Exclusive end of year 9999 UTC.
BUILTINS = ('cpu', 'ram', 'battery', 'on_mains')


def metrics(sample):
    battery = sample.get('battery')
    values = {'cpu': sample['cpu'], 'ram': sample['ram']['percent'],
              'battery': battery['percent'] if battery else None, 'on_mains': sample.get('on_mains'),
              'battery_watts': battery.get('watts') if battery else None}
    values.update(('disk:' + disk['device'], disk['percent']) for disk in sample.get('disks', ()))
    counts = {}
    for reading in sample.get('temperature') or ():
        label = reading['sensor'] + '/' + reading['label']
        index = counts.get(label, 0) + 1
        counts[label] = index
        key = label if index == 1 else f'{label} ({index})'
        values['temperature:' + key] = reading['celsius']
    return {name: [value, 1, value, value] if name == 'battery' else [value, 1, value]
            for name, value in values.items()
            if isinstance(value, (int, float)) and math.isfinite(value)}


def merge(target, source):
    for key, item in source.items():
        previous = target.get(key)
        if previous is None:
            target[key] = item
            continue
        previous[0] += item[0]
        previous[1] += item[1]
        if item[2] > previous[2]:
            previous[2] = item[2]
        if key == 'battery' and item[3] < previous[3]:
            previous[3] = item[3]


def summary(values, key):
    entry = values.get(key)
    if entry is None:
        return None
    maximum = entry[2]
    result = {'avg': round(entry[0] / entry[1], 3), 'max': bool(maximum) if key == 'on_mains' else maximum}
    if key == 'battery':
        result['min'] = entry[3]
    return result


def ceiling(value, step):
    return -(-value // step) * step


class History:
    def __init__(self, folder, days, interval, clock=time.time, monotonic=time.monotonic):
        self.days, self.interval, self.clock, self.monotonic = days, interval, clock, monotonic
        self.lock = threading.RLock()
        self.db = database(folder, 'history.db')
        self.db.executescript('''
            CREATE TABLE IF NOT EXISTS history (
                period INTEGER NOT NULL, ts INTEGER NOT NULL, first INTEGER NOT NULL, last INTEGER NOT NULL,
                metrics TEXT NOT NULL, PRIMARY KEY (period, ts)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS history_gaps (
                end INTEGER PRIMARY KEY, start INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS history_clock (
                id INTEGER PRIMARY KEY CHECK (id=1), wall INTEGER NOT NULL, steady REAL NOT NULL
            );
        ''')

    def close(self):
        with self.lock:
            self.db.close()

    def _retention_time(self, ts):
        if self.monotonic is None:
            return ts
        now = self.monotonic()
        row = self.db.execute('SELECT wall,steady FROM history_clock WHERE id=1').fetchone()
        wall = row[0] + int(now - row[1]) if row and now >= row[1] else ts
        if ts <= wall + 2 * self.interval:
            self.db.execute('INSERT OR REPLACE INTO history_clock VALUES (1,?,?)', (ts, now))
            return ts
        # A forward wall-clock step must not immediately expire good samples.
        return wall

    def _remove_future(self, ts):
        self.db.execute('DELETE FROM history WHERE first > ?', (ts,))
        self.db.execute('DELETE FROM history_gaps WHERE end > ?', (ts,))
        for period in (FIVE_MINUTES, HOUR):
            bucket = ts // period * period
            changed = self.db.execute('DELETE FROM history WHERE period=? AND ts=? AND last>?',
                                      (period, bucket, ts)).rowcount
            if not changed:
                continue
            combined, first, last = {}, ts, bucket - 1
            if period == HOUR:
                for lo, hi, payload in self.db.execute(
                        'SELECT first,last,metrics FROM history WHERE period=? AND ts>=? AND ts<=? ORDER BY ts',
                        (FIVE_MINUTES, bucket, ts)):
                    merge(combined, json.loads(payload))
                    first, last = min(first, lo), hi
            for stamp, payload in self.db.execute(
                    'SELECT ts,metrics FROM history WHERE period=0 AND ts BETWEEN ? AND ? ORDER BY ts',
                    (max(bucket, last + 1), ts)):
                merge(combined, json.loads(payload))
                first, last = min(first, stamp), stamp
            if last >= bucket:
                self.db.execute('INSERT INTO history VALUES (?,?,?,?,?)',
                                (period, bucket, first, last, json.dumps(combined, separators=(',', ':'))))
        last = self.db.execute('SELECT max(last) FROM history').fetchone()[0]
        start = min(ts - 1, last + 1) if last is not None else ts - self.interval
        self.db.execute('INSERT OR REPLACE INTO history_gaps VALUES (?,?)', (ts, start))

    def add(self, sample):
        ts = int(sample['ts'])
        values = metrics(sample)
        encoded = json.dumps(values, separators=(',', ':'))
        with self.lock, self.db:
            self.db.execute('BEGIN IMMEDIATE')
            last = self.db.execute('SELECT max(ts) FROM history WHERE period=0').fetchone()[0]
            corrected = last is not None and last - ts > 2 * self.interval
            if corrected:
                self._remove_future(ts)
                last = self.db.execute('SELECT max(ts) FROM history WHERE period=0').fetchone()[0]
            if last is not None and ts <= last:
                return
            if not corrected and last is not None and ts - last > 2 * self.interval:
                self.db.execute('INSERT INTO history_gaps VALUES (?,?)', (ts, last + 1))
            self.db.execute('INSERT INTO history VALUES (0,?,?,?,?)', (ts, ts, ts, encoded))
            for period in (FIVE_MINUTES, HOUR):
                bucket = ts // period * period
                row = self.db.execute('SELECT first,metrics FROM history WHERE period=? AND ts=?',
                                      (period, bucket)).fetchone()
                if row:
                    first, previous = row[0], json.loads(row[1])
                    merge(previous, values)
                    combined = json.dumps(previous, separators=(',', ':'))
                else:
                    first, combined = ts, encoded
                self.db.execute('INSERT OR REPLACE INTO history VALUES (?,?,?,?,?)',
                                (period, bucket, first, ts, combined))
            watermark = self._retention_time(ts)
            for period, age in ((0, RAW_AGE), (FIVE_MINUTES, FIVE_MINUTE_AGE), (HOUR, self.days * DAY)):
                start = (watermark - age) // (period or 1) * (period or 1)
                self.db.execute('DELETE FROM history WHERE period=? AND ts < ?', (period, start))
            self.db.execute('DELETE FROM history_gaps WHERE end < ?', (watermark - max(30, self.days) * DAY - HOUR,))

    def daily(self, end, device):
        """Aggregate raw samples, taking the hottest sensor separately for each sample."""
        totals = {}
        with self.lock:
            for row in self.db.execute('SELECT metrics FROM history WHERE period=0 AND ts>? AND ts<=?',
                                       (end - DAY, end)):
                values = json.loads(row[0])
                readings = {key: values[key] for key in ('cpu', 'ram') if key in values}
                if device and 'disk:' + device in values:
                    readings['disk'] = values['disk:' + device]
                hottest = max((v[2] for k, v in values.items() if k.startswith('temperature:')), default=None)
                if hottest is not None:
                    readings['temperature'] = [hottest, 1, hottest]
                merge(totals, readings)
        return {key: summary(totals, key) for key in ('cpu', 'ram', 'disk', 'temperature')}

    def query(self, start=None, end=None, points=DEFAULT_POINTS):
        with self.lock:
            return self._query(start, end, points)

    def _query(self, start, end, points):
        starts = {}
        for period in (0, FIVE_MINUTES, HOUR):
            row = self.db.execute('SELECT first FROM history WHERE period=? ORDER BY ts LIMIT 1', (period,)).fetchone()
            if row:
                starts[period] = row[0]
        oldest = min(starts.values(), default=None)
        latest = self.db.execute('SELECT max(ts) FROM history WHERE period=0').fetchone()[0]
        now = max(int(self.clock()), latest if latest is not None else 0)
        end = now + 1 if end is None else end
        start = max(0, end - DAY) if start is None else start
        if not 0 <= start < end <= MAX_TIME:
            raise bad('from and to must be increasing Unix seconds')
        if not 10 <= points <= 1000:
            raise bad('points must be between 10 and 1000')
        raw_cut, five_cut = now - RAW_AGE, now - FIVE_MINUTE_AGE
        first_raw = ceiling(raw_cut, FIVE_MINUTES)
        first_five = ceiling(five_cut, HOUR)
        covered_start = max(start, oldest) if oldest is not None else end
        needed = HOUR if covered_start < five_cut else FIVE_MINUTES if covered_start < raw_cut else 1
        width = ceiling(max(self.interval, (end - start + points - 2) // (points - 1)), needed)
        if width >= HOUR:
            width = ceiling(width, HOUR)
        elif width >= FIVE_MINUTES:
            width = ceiling(width, FIVE_MINUTES)

        if width < FIVE_MINUTES and covered_start >= raw_cut:
            sources = [(0, start, end)]
        elif width >= HOUR and starts.get(HOUR, end) <= covered_start:
            sources = [(HOUR, start, end)]
        elif width >= FIVE_MINUTES and starts.get(FIVE_MINUTES, end) <= covered_start:
            sources = [(FIVE_MINUTES, start, end)]
        else:
            sources = [(HOUR, start, min(first_five, end)),
                       (FIVE_MINUTES, max(first_five, start), min(first_raw, end)),
                       (0, max(first_raw, start), end)]

        buckets, resolutions = {}, set()
        first, last = end, start - 1
        for period, lo, hi in sources:
            if hi <= lo:
                continue
            native = period or 1
            rows = self.db.execute('SELECT first,last,metrics FROM history WHERE period=? AND ts>=? AND ts<? '
                                   'AND last>=? AND first<? ORDER BY ts',
                                   (period, lo // native * native, hi, lo, hi))
            for observed_first, observed_last, encoded in rows:
                first = min(first, observed_first)
                last = max(last, observed_last)
                stamp = max(lo, observed_first) // width * width
                merge(buckets.setdefault(stamp, {}), json.loads(encoded))
                resolutions.add(period or self.interval)

        keys = {key for values in buckets.values() for key in values}
        builtins = (*BUILTINS, 'battery_watts') if 'battery_watts' in keys else BUILTINS
        disks = sorted(name[5:] for name in keys if name.startswith('disk:'))
        temperatures = sorted(name[12:] for name in keys if name.startswith('temperature:'))
        samples = []
        for stamp in range(start // width * width, end, width):
            values = buckets.get(stamp, {})
            samples.append({'ts': max(stamp, start), **{key: summary(values, key) for key in builtins},
                            'disks': {key: summary(values, 'disk:' + key) for key in disks},
                            'temperature': {key: summary(values, 'temperature:' + key) for key in temperatures}})
        gaps = self.gaps(start, end, first, last)
        return {'from': start, 'to': end, 'oldest': oldest, 'resolution_seconds': width,
                'source_resolutions_seconds': sorted(resolutions), 'samples': samples, 'gaps': gaps}

    def gaps(self, start, end, first, last):
        if first >= end:
            return [{'from': start, 'to': end}]
        gaps = []
        if first - start > 2 * self.interval:
            gaps.append((start, first))
        gaps.extend((max(start, lo), min(end, hi)) for lo, hi in self.db.execute(
            'SELECT start,end FROM history_gaps WHERE end>? AND start<? ORDER BY end', (start, end)))
        if end - last > 2 * self.interval:
            gaps.append((last + 1, end))
        merged = []
        for lo, hi in sorted(gaps):
            if merged and lo <= merged[-1]['to']:
                merged[-1]['to'] = max(hi, merged[-1]['to'])
            else:
                merged.append({'from': lo, 'to': hi})
        return merged
