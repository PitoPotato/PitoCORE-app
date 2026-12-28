"""Persistent alerts and their active event snapshot."""
import asyncio
import json
import time

from .errors import ApiError
from .files import disk_work

KEEP = 500
RECENT = 200
CHANGES = ('container_started', 'container_stopped_ok', 'container_restarted', 'container_paused', 'container_removed',
           'container_changed')


def retained(limit):
    # Reserve half the window for incidents and other events. Fill unused places by recency.
    return f'''WITH reserved AS (
        SELECT id FROM alerts WHERE ended IS NOT NULL AND kind NOT IN {CHANGES}
        ORDER BY ended DESC,id DESC LIMIT {limit // 2}
    ) SELECT id FROM alerts WHERE ended IS NOT NULL
      ORDER BY id IN reserved DESC, ended DESC,id DESC LIMIT {limit}'''


class Alerts:
    def __init__(self, state, events, clock=time.time):
        self.state, self.events, self.clock = state, events, clock
        self.ready = False

    def _prepare(self):
        if not self.ready:
            self.state.db.executescript('''
                CREATE TABLE IF NOT EXISTS alerts (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, target TEXT NOT NULL,
                    level TEXT NOT NULL CHECK (level IN ('info','warning','error')), message TEXT NOT NULL,
                    data TEXT NOT NULL, since REAL NOT NULL, ended REAL
                );
                CREATE UNIQUE INDEX IF NOT EXISTS alerts_active ON alerts(kind,target) WHERE ended IS NULL;
                CREATE TABLE IF NOT EXISTS alert_settings (id INTEGER PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS alert_tests (device TEXT PRIMARY KEY, ts REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS alert_counts (ts REAL NOT NULL);
                CREATE INDEX IF NOT EXISTS alert_count_time ON alert_counts(ts);
                INSERT INTO alert_counts SELECT since FROM alerts WHERE (ended IS NULL OR ended!=since)
                    AND NOT EXISTS (SELECT 1 FROM sqlite_master WHERE name='alert_count');
                CREATE TRIGGER IF NOT EXISTS alert_count AFTER INSERT ON alerts WHEN NEW.ended IS NULL BEGIN
                    INSERT INTO alert_counts VALUES (NEW.since);
                    DELETE FROM alert_counts WHERE ts<=NEW.since-86400;
                END;
            ''')
            self.ready = True

    def _rows(self, active, limit):
        condition = 'ended IS NULL' if active else f'id IN ({retained(limit)})'
        return [dict(row, data=json.loads(row['data'])) for row in self.state.db.execute(
            f'SELECT * FROM alerts WHERE {condition} ORDER BY ended DESC,id DESC')]

    def _live(self):
        row = self.state.db.execute('SELECT value FROM alert_settings WHERE id=1').fetchone()
        until = json.loads(row[0]).get('mute_until') if row else None
        latest = self.state.db.execute('SELECT max(id) FROM alerts WHERE ended IS NOT NULL').fetchone()[0]
        return {'active': self._rows(True, KEEP), 'latest': latest,
                'mute_until': until if until and until > self.clock() else None}

    def _read(self, active, limit):
        with self.state.lock:
            self._prepare()
            return self._rows(active, limit)

    def _snapshot(self):
        with self.state.lock:
            self._prepare()
            return self._live() | {'recent': self._rows(False, RECENT)}

    async def active(self):
        return await asyncio.to_thread(self._read, True, KEEP)

    async def recent(self, limit):
        return await asyncio.to_thread(self._read, False, max(0, min(KEEP, limit)))

    async def snapshot(self):
        return await asyncio.to_thread(self._snapshot)

    def _change(self, loop, sql, args, device=None):
        db = self.state.db
        with self.state.lock:
            self._prepare()
            if sql is not None:
                with db:
                    if device is not None:
                        now = self.clock()
                        db.execute('DELETE FROM alert_tests WHERE ts<=?', (now - 10,))
                        if not db.execute('INSERT OR IGNORE INTO alert_tests VALUES (?,?)', (device, now)).rowcount:
                            raise ApiError(429, 'busy', 'Wait ten seconds before another test')
                    result = db.execute(sql, args)
                    if not result.rowcount:
                        return
                    db.execute(f'DELETE FROM alerts WHERE ended IS NOT NULL AND id NOT IN ({retained(KEEP)})')
            # Queue committed snapshots in the same order as writes, even if a caller is cancelled.
            data = self._live()
            loop.call_soon_threadsafe(self.events.publish, 'alerts', data, None, True)
            if sql is not None:
                return result.lastrowid

    async def start(self):
        await disk_work(self._change, asyncio.get_running_loop(), None, ())

    async def event(self, kind, target, level, message, data, *, device=None):
        if not isinstance(data, dict):
            raise ValueError('Event data must be an object')
        now = self.clock()
        return await disk_work(self._change, asyncio.get_running_loop(),
                               'INSERT INTO alerts(kind,target,level,message,data,since,ended) VALUES (?,?,?,?,?,?,?)',
                               (kind, target, level, message, json.dumps(data, allow_nan=False), now, now), device)

    async def set(self, kind, target, level, message, data):
        if not isinstance(data, dict):
            raise ValueError('Alert data must be an object')
        values = (kind, target, level, message, json.dumps(data, sort_keys=True, allow_nan=False))
        await disk_work(self._change, asyncio.get_running_loop(), '''
            INSERT INTO alerts(kind,target,level,message,data,since)
            SELECT ?,?,?,?,?,? WHERE NOT EXISTS (
                SELECT 1 FROM alerts WHERE kind=? AND target=? AND level=? AND message=? AND data=? AND ended IS NULL
            )
            ON CONFLICT(kind,target) WHERE ended IS NULL DO UPDATE
            SET level=excluded.level,message=excluded.message,data=excluded.data
        ''', (*values, self.clock(), *values))

    async def clear(self, kind, target, *, muted=False, data=None, ended=None):
        value = json.dumps(data, sort_keys=True, allow_nan=False) if data is not None else None
        await disk_work(self._change, asyncio.get_running_loop(),
                        "UPDATE alerts SET ended=?, data=CASE WHEN ? THEN json_set(COALESCE(?,data),'$.muted',json('true')) "
                        "ELSE COALESCE(?,data) END WHERE kind=? AND target=? AND ended IS NULL",
                        (self.clock() if ended is None else ended, muted, value, value, kind, target))
