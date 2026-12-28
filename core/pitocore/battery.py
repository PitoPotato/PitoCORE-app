"""Track confirmed outages, daily battery health and automatic power-off."""
import asyncio
import json
import logging
import sys
import time
from datetime import datetime
from pathlib import Path

import psutil

from .errors import ApiError, bad
from .files import disk_work
from .power import read_power
from .process import run

LOW_ALERTS = ('battery_low', 'battery_critical')
DEFAULT_SHUTDOWN = {'enabled': False, 'percent': 15, 'delay': 120}
OUTAGE_FIELDS = ('id', 'began', 'began_exact', 'ended', 'ended_exact', 'seen',
                 'start_percent', 'end_percent', 'machine_off', 'cancelled')
OUTAGE_FLAGS = ('began_exact', 'ended_exact', 'machine_off', 'cancelled')
LOG = logging.getLogger(__name__)


def boot_marker():
    if sys.platform == 'linux':
        try:
            return Path('/proc/sys/kernel/random/boot_id').read_text('ascii').strip()
        except (OSError, UnicodeError):
            pass
    try:
        return str(round(psutil.boot_time()))
    except (OSError, psutil.Error):
        return None


async def can_power_off():
    try:
        code, output = await run('busctl', '--system', '--allow-interactive-authorization=no', 'call',
                                 'org.freedesktop.login1', '/org/freedesktop/login1',
                                 'org.freedesktop.login1.Manager', 'CanPowerOff', timeout=3, limit=4096)
    except (ApiError, OSError, TimeoutError):
        return False
    return code == 0 and output.strip() == 's "yes"'


async def power_off():
    code, _ = await run('systemctl', '--no-ask-password', 'poweroff', timeout=10, limit=4096)
    return code == 0


class Battery:
    def __init__(self, state, alerts, *, reader=read_power, clock=time.monotonic,
                 boot=boot_marker, linux=sys.platform == 'linux', probe=None, action=None):
        self.state, self.alerts, self.reader, self.clock = state, alerts, reader, clock
        self.boot, self.linux = boot, linux
        self.probe, self.action = probe or can_power_off, action or power_off
        self.lock = asyncio.Lock()
        self.outage = self.off = self.on = None
        self.first = True
        self.on_mains = None
        self.active = {}
        self.at = self.due = None
        self.available = False
        self.available_until = float('-inf')

    def _prepare(self):
        with self.state.lock:
            self.state.db.executescript('''
                CREATE TABLE IF NOT EXISTS outages (
                    id INTEGER PRIMARY KEY, began REAL NOT NULL, began_exact INTEGER NOT NULL,
                    ended REAL, ended_exact INTEGER NOT NULL DEFAULT 0, seen REAL NOT NULL,
                    start_percent REAL, end_percent REAL, machine_off INTEGER NOT NULL DEFAULT 0,
                    cancelled INTEGER NOT NULL DEFAULT 0, boot TEXT, attempted INTEGER NOT NULL DEFAULT 0
                );
                CREATE UNIQUE INDEX IF NOT EXISTS one_open_outage ON outages((1)) WHERE ended IS NULL;
                CREATE TABLE IF NOT EXISTS battery_health (
                    day TEXT PRIMARY KEY, health REAL, full_wh REAL, cycles INTEGER
                );
            ''')
            row = self.state.one('SELECT * FROM outages WHERE ended IS NULL')
            settings = self.state.one("SELECT value FROM meta WHERE key='battery_shutdown'")
            return dict(row) if row else None, json.loads(settings[0]) if settings else DEFAULT_SHUTDOWN.copy()

    async def start(self, settings):
        self.outage, self.shutdown = await disk_work(self._prepare)
        self.boot_id = await disk_work(self.boot)
        self.saved = self.last_off = self.clock()
        self.settings = settings
        self.active = {row['kind']: row['data'] for row in await self.alerts.active()
                       if row['target'] == 'machine' and row['kind'] in ('power', *LOW_ALERTS, 'battery_shutdown')}
        if 'power' in self.active and (not self.outage or self.active['power'].get('began') != self.outage['began']):
            await self._clear('power')
        await self._clear('battery_shutdown')
        if not self.outage:
            for kind in LOW_ALERTS:
                await self._clear(kind)

    async def _set(self, kind, level, message, data):
        if self.active.get(kind) != data:
            await self.alerts.set(kind, 'machine', level, message, data)
            self.active[kind] = data

    async def _clear(self, kind, **kwargs):
        if kind in self.active:
            await self.alerts.clear(kind, 'machine', **kwargs)
            self.active.pop(kind)

    async def alert_settings(self, settings):
        async with self.lock:
            self.settings = settings
            await self._power_alert()
            await self._low_alerts(self.on_mains)

    async def _power_alert(self):
        if self.outage and self.settings['power']:
            await self._set('power', 'warning', 'Running on battery',
                            {'began': self.outage['began'], 'percent': self.outage['end_percent']})
        else:
            await self._clear('power')

    async def _low_alerts(self, mains):
        percent = self.outage['end_percent'] if self.outage else None
        for kind in LOW_ALERTS:
            limit = self.settings[kind]
            if not self.outage or limit is None or mains is True:
                await self._clear(kind)
            elif mains is False and percent is not None:
                if kind in self.active:
                    if percent >= limit + 5:
                        await self._clear(kind)
                elif percent <= limit:
                    await self._set(kind, 'error' if kind == 'battery_critical' else 'warning',
                                    'Battery reached its alert limit', {'value': percent, 'limit': limit})

    def _open(self, began, exact, seen, start, end):
        with self.state.write():
            db = self.state.db
            identifier = db.execute('''
                INSERT INTO outages(began,began_exact,seen,start_percent,end_percent,boot) VALUES (?,?,?,?,?,?)
            ''', (began, exact, seen, start, end, self.boot_id)).lastrowid
            db.execute('DELETE FROM outages WHERE id IN (SELECT id FROM outages ORDER BY id DESC LIMIT -1 OFFSET 1000)')
            return dict(db.execute('SELECT * FROM outages WHERE id=?', (identifier,)).fetchone())

    async def _save(self):
        await disk_work(self.state.run, '''
            UPDATE outages SET ended=?, ended_exact=?, seen=?, end_percent=? WHERE id=?
        ''', *(self.outage[key] for key in ('ended', 'ended_exact', 'seen', 'end_percent', 'id')))
        self.saved = self.clock()

    async def _close(self, now, exact):
        row = self.outage
        ended = max(row['seen'], now)
        row.update(ended=ended, ended_exact=exact and ended == now)
        await self._save()
        self.outage = None
        data = {key: row[key] for key in ('began', 'ended', 'start_percent', 'end_percent')}
        data.update(exact=bool(row['began_exact'] and row['ended_exact']),
                    seconds=ended - row['began'], machine_off=bool(row['machine_off']))
        await self._clear('power', data=data, ended=ended)

    async def tick(self):
        async with self.lock:
            mains, battery = await asyncio.to_thread(self.reader, quick=True)
            percent = battery['percent'] if battery else None
            now, steady = self.state.clock(), self.clock()
            self.on_mains = mains
            if mains is not None:
                await self._observe(mains, percent, now, steady)
            await self._count_down(mains, percent, now, steady)

    async def _observe(self, mains, percent, now, steady):
        if self.first and self.outage and self.outage['boot'] and self.boot_id != self.outage['boot']:
            if self.boot_id is not None and not self.outage['machine_off']:
                await disk_work(self.state.run, 'UPDATE outages SET machine_off=1 WHERE id=?', self.outage['id'])
                self.outage['machine_off'] = True
        if mains:
            self.off = None
            if self.outage:
                if self.first:
                    await self._close(now, False)
                else:
                    if self.on is None:
                        self.on = now, steady, steady - self.last_off <= 60
                    if steady - self.on[1] >= 60:
                        await self._close(self.on[0], self.on[2])
        else:
            self.on = None
            self.last_off = steady
            if self.outage:
                self.outage.update(seen=max(now, self.outage['seen']), end_percent=percent)
                if steady - self.saved >= 30:
                    await self._save()
            elif self.off is None:
                self.off = now, steady, percent, not self.first
            elif steady - self.off[1] >= 10:
                began, _, start, exact = self.off
                self.outage = await disk_work(self._open, began, exact, max(now, began), start, percent)
                self.saved = steady
        self.first = False
        await self._power_alert()
        await self._low_alerts(mains)

    async def run(self):
        while True:
            await asyncio.sleep(5)
            try:
                await self.tick()
            except Exception as error:
                LOG.warning('Battery sampling failed: %s', type(error).__name__)

    async def _available(self):
        if self.linux and self.clock() >= self.available_until:
            self.available = await self.probe()
            self.available_until = self.clock() + 180
        return self.available

    def _counting(self, mains, percent):
        return (self.linux and self.shutdown['enabled'] and self.outage is not None
                and not (self.outage['cancelled'] or self.outage['attempted'])
                and mains is not True and (percent is None or 0 <= percent <= self.shutdown['percent']))

    async def _stop_countdown(self):
        self.at = self.due = None
        await self._clear('battery_shutdown')

    async def _count_down(self, mains, percent, now, steady):
        if not self._counting(mains, percent):
            await self._stop_countdown()
        elif self.due is None:
            if mains is False and percent is not None and await self._available():
                self.at, self.due = now + self.shutdown['delay'], steady + self.shutdown['delay']
                await self._set('battery_shutdown', 'error', 'Battery shutdown scheduled',
                                {'at': self.at, 'percent': percent})
        elif steady >= self.due:
            await self._stop_countdown()
            if mains is not False or percent is None:
                return
            # Persist the attempt first so a restart cannot issue the same request twice.
            identifier = self.outage['id']
            await disk_work(self.state.run, 'UPDATE outages SET attempted=1 WHERE id=?', identifier)
            self.outage['attempted'] = True
            mains, battery = await asyncio.to_thread(self.reader, quick=True)
            checked = battery['percent'] if battery else None
            if mains is not False or checked is None or not 0 <= checked <= self.shutdown['percent']:
                await disk_work(self.state.run, 'UPDATE outages SET attempted=0 WHERE id=?', identifier)
                self.outage['attempted'] = False
                return
            try:
                success = await self.action()
            except (ApiError, OSError, TimeoutError):
                success = False
            if not success:
                await self.alerts.event('battery_shutdown_failed', 'machine', 'error',
                                        'Battery shutdown failed', {'percent': checked})
        elif mains is False and percent is not None:
            await self._set('battery_shutdown', 'error', 'Battery shutdown scheduled',
                            {'at': self.at, 'percent': percent})

    async def configure(self, settings):
        if (set(settings) != set(DEFAULT_SHUTDOWN) or type(settings['enabled']) is not bool or
                type(settings['percent']) is not int or not 5 <= settings['percent'] <= 50 or
                type(settings['delay']) is not int or not 60 <= settings['delay'] <= 600):
            raise bad('Expected enabled, percent from 5 to 50 and delay from 60 to 600 seconds')
        async with self.lock:
            available = await self._available()
            if settings['enabled'] and not available:
                raise ApiError(409, 'unsupported', 'Automatic battery shutdown is unavailable')
            if settings != self.shutdown:
                await disk_work(self.state.run, "INSERT OR REPLACE INTO meta VALUES ('battery_shutdown',?)",
                                json.dumps(settings))
                self.shutdown = settings
                await self._stop_countdown()
            return self.shutdown | {'at': self.at, 'available': available}

    async def cancel(self):
        async with self.lock:
            if self.due is None:
                raise ApiError(409, 'not_counting_down', 'No battery shutdown is counting down')
            await disk_work(self.state.run, 'UPDATE outages SET cancelled=1 WHERE id=?', self.outage['id'])
            self.outage['cancelled'] = True
            await self._stop_countdown()

    async def health(self, sample):
        if battery := sample.get('battery'):
            await disk_work(self.state.run, '''
                INSERT INTO battery_health VALUES (?,?,?,?)
                ON CONFLICT(day) DO UPDATE SET health=excluded.health, full_wh=excluded.full_wh, cycles=excluded.cycles
                WHERE health IS NOT excluded.health OR full_wh IS NOT excluded.full_wh OR cycles IS NOT excluded.cycles
            ''', datetime.fromtimestamp(sample['ts']).date().isoformat(),
                *(battery.get(key) for key in ('health', 'full_wh', 'cycles')))

    def _history(self):
        rows = self.state.all('SELECT * FROM outages ORDER BY id DESC')
        health = self.state.all('SELECT * FROM battery_health ORDER BY day DESC LIMIT 730')
        now = self.state.clock()
        today = datetime.fromtimestamp(now)
        month = today.year * 12 + today.month - 1
        months = {f'{m // 12:04d}-{m % 12 + 1:02d}': {'count': 0, 'seconds': 0, 'longest': 0}
                  for m in range(month - 11, month + 1)}
        for row in rows:
            started = datetime.fromtimestamp(row['began']).strftime('%Y-%m')
            if started in months:
                duration = max(0, (row['ended'] if row['ended'] is not None else max(now, row['seen'])) - row['began'])
                entry = months[started]
                entry['count'] += 1
                entry['seconds'] += duration
                entry['longest'] = max(entry['longest'], duration)
        return ([{key: bool(row[key]) if key in OUTAGE_FLAGS else row[key] for key in OUTAGE_FIELDS}
                 for row in rows[:100]],
                [dict(month=key, **value) for key, value in months.items()], [dict(row) for row in reversed(health)])

    async def describe(self, sample):
        async with self.lock:
            outages, months, health = await disk_work(self._history)
            available = await self._available()
            return dict(battery=sample.get('battery'), on_mains=self.on_mains,
                        outages=outages, months=months, health=health,
                        shutdown=self.shutdown | {'at': self.at, 'available': available})
