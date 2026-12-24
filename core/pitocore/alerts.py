"""Persistent alerts and their active event snapshot."""
import asyncio
import json
import time

from .files import disk_work

KEEP = 200
RECENT = 100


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
            ''')
            self.ready = True

    def _rows(self, active, limit):
        condition = 'IS NULL' if active else 'IS NOT NULL'
        return [dict(row, data=json.loads(row['data'])) for row in self.state.db.execute(
            f'SELECT * FROM alerts WHERE ended {condition} ORDER BY ended DESC,id DESC LIMIT ?', (-1 if active else limit,))]

    def _read(self, active, limit):
        with self.state.lock:
            self._prepare()
            return self._rows(active, limit)

    def _snapshot(self):
        with self.state.lock:
            self._prepare()
            return {'active': self._rows(True, KEEP), 'recent': self._rows(False, RECENT)}

    async def active(self):
        return await asyncio.to_thread(self._read, True, KEEP)

    async def recent(self, limit):
        return await asyncio.to_thread(self._read, False, max(0, min(KEEP, limit)))

    async def snapshot(self):
        return await asyncio.to_thread(self._snapshot)

    def _change(self, loop, sql, args):
        db = self.state.db
        with self.state.lock:
            self._prepare()
            if sql is not None:
                with db:
                    if not db.execute(sql, args).rowcount:
                        return
                    db.execute('DELETE FROM alerts WHERE id IN (SELECT id FROM alerts WHERE ended IS NOT NULL '
                               'ORDER BY ended DESC,id DESC LIMIT -1 OFFSET ?)',
                               (KEEP,))
            # Queue committed snapshots in the same order as writes, even if a caller is cancelled.
            data = {'active': self._rows(True, KEEP)}
            loop.call_soon_threadsafe(self.events.publish, 'alerts', data, None, True)

    async def start(self):
        await disk_work(self._change, asyncio.get_running_loop(), None, ())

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

    async def clear(self, kind, target):
        await disk_work(self._change, asyncio.get_running_loop(),
                        'UPDATE alerts SET ended=? WHERE kind=? AND target=? AND ended IS NULL',
                        (self.clock(), kind, target))
