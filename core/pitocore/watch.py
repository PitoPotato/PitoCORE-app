"""Drive persistent alerts from shared samples and configured Docker event streams."""
import asyncio
import hashlib
import json
import logging
import math
import re
import time
from collections import Counter
from contextlib import asynccontextmanager

from .errors import ApiError, bad
from .files import disk_work
from .services import EVENT_JOIN

DEFAULTS = dict(disk=90, cpu=90, ram=90, temperature=85, minutes=5, ignore=[])
LIMITS = ('disk', 'cpu', 'ram', 'temperature')
CONTAINER_KINDS = ('container_stopped', 'container_unhealthy')
STOP_DELAY = 30
CONTAINER = re.compile(r'(?:docker:[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}:[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}|[a-f0-9]{64})')
LOG = logging.getLogger(__name__)


class Watch:
    def __init__(self, state, alerts, docker=None, clock=time.monotonic):
        self.state, self.alerts, self.docker, self.clock = state, alerts, docker, clock
        self.since, self.stopping, self.restarts = {}, {}, {}
        self.job_stops = Counter()
        self.pending = asyncio.Event()
        self.sample_lock = asyncio.Lock()
        self.current = None

    def _settings(self, changes=None):
        with self.state.lock, self.state.db as db:
            db.execute('CREATE TABLE IF NOT EXISTS alert_settings (id INTEGER PRIMARY KEY, value TEXT NOT NULL)')
            row = db.execute('SELECT value FROM alert_settings WHERE id=1').fetchone()
            settings = DEFAULTS | (json.loads(row[0]) if row else {})
            if changes is not None:
                settings.update(changes)
                db.execute('INSERT OR REPLACE INTO alert_settings VALUES (1,?)', (json.dumps(settings),))
            return settings

    async def settings(self):
        return await asyncio.to_thread(self._settings)

    async def configure(self, changes):
        if not changes or set(changes) - set(DEFAULTS):
            raise bad('Expected alert settings')
        for key in (*LIMITS, 'minutes'):
            if key not in changes:
                continue
            value = changes[key]
            if key != 'minutes' and value is None:
                continue
            ceiling = {'temperature': 200, 'minutes': 1440}.get(key, 100)
            if type(value) not in (int, float) or not 0 <= value <= ceiling:
                raise bad(f'{key} must be between 0 and {ceiling}')
        if 'ignore' in changes:
            ignore = changes['ignore']
            if not isinstance(ignore, list) or len(ignore) > 1000 or any(
                    not isinstance(item, str) or not CONTAINER.fullmatch(item) for item in ignore):
                raise bad('ignore must contain container ids')
            changes = changes | {'ignore': list(dict.fromkeys(ignore))}
        async with self.sample_lock:
            settings = await disk_work(self._settings, changes)
            for key in tuple(self.since):
                if key[0] in changes or 'minutes' in changes:
                    self.since.pop(key)
            await self._sample(self.current or {}, settings)
        self.pending.set()
        return settings

    async def sample(self, current):
        async with self.sample_lock:
            self.current = current
            await self._sample(current, await self.settings())

    async def _sample(self, current, settings):
        values = {('cpu', 'machine'): current.get('cpu'), ('ram', 'machine'): current.get('ram', {}).get('percent'),
                  ('temperature', 'machine'): max((t['celsius'] for t in (current.get('temperature') or [])
                                                   if math.isfinite(t['celsius'])), default=None)}
        for disk in current.get('disks', []):
            target = hashlib.sha256(disk['mount'].encode('utf-8', 'surrogateescape')).hexdigest()[:16]
            values['disk', target] = disk['percent']
        active = {(row['kind'], row['target']) for row in await self.alerts.active() if row['kind'] in LIMITS}
        now = self.clock()
        for key in values.keys() | active | self.since.keys():
            kind, target = key
            limit, value = settings[kind], values.get(key)
            if limit is None or key not in values or value is not None and value <= limit - 5:
                self.since.pop(key, None)
                if key in active:
                    await self.alerts.clear(kind, target)
            elif value is None or not math.isfinite(value) or value <= limit:
                self.since.pop(key, None)
            elif key not in active:
                first = self.since.setdefault(key, now)
                duration = 0 if kind == 'disk' else settings['minutes'] * 60
                if now - first >= duration:
                    await self.alerts.set(kind, target, 'warning', f'{kind.capitalize()} is above its alert limit',
                                          {'limit': limit})
                    self.since.pop(key, None)

    def _intentional(self, source, seen=None, stopped=()):
        with self.state.lock, self.state.db as db:
            db.execute('''CREATE TABLE IF NOT EXISTS alert_stops (
                source TEXT NOT NULL, instance TEXT NOT NULL, PRIMARY KEY(source,instance)) WITHOUT ROWID''')
            db.executemany('INSERT OR IGNORE INTO alert_stops VALUES (?,?)', ((source, item) for item in stopped))
            rows = {row[0] for row in db.execute('SELECT instance FROM alert_stops WHERE source=?', (source,))}
            if seen is not None:
                db.executemany('DELETE FROM alert_stops WHERE source=? AND instance=?',
                               ((source, item) for item in rows - seen))
                rows &= seen
            return rows

    async def stopped(self, source, instances):
        await disk_work(self._intentional, source, None, instances)
        self.pending.set()

    @asynccontextmanager
    async def intentional_stop(self, source, instances):
        """Suppress stopped alerts for the listed Docker instances during a job."""
        keys = {(source, instance) for instance in instances}
        self.job_stops.update(keys)
        self.pending.set()
        try:
            yield
        finally:
            try:
                # A job that leaves an instance stopped still stopped it intentionally.
                await self.stopped(source, [instance for _, instance in keys])
            finally:
                for key in keys:
                    self.job_stops[key] -= 1
                    if not self.job_stops[key]:
                        del self.job_stops[key]
                self.pending.set()

    async def containers(self, source, inventory, settings):
        prefix = 'docker:' + source + ':'
        intentional = await disk_work(self._intentional, source,
                                      {row['instance'] for row, item in inventory if
                                       item['State'].get('Status') not in ('running', 'restarting')})
        desired = set()
        waiting = set()
        now = self.clock()
        present = set()
        revisit = []
        for row, item in inventory:
            target, instance = row['id'], row['instance']
            if target in settings['ignore'] or instance in settings['ignore']:
                continue
            state = item['State']
            phase = state.get('Status')
            key = target, instance
            present.add(key)
            count = item.get('RestartCount', 0)
            before, last = self.restarts.get(key, (count, None))
            last = now if count > before else None if count < before else last
            self.restarts[key] = count, last
            looping = phase == 'running' and last is not None and now - last < STOP_DELAY
            if looping:
                revisit.append(last + STOP_DELAY)
            exited = (phase in ('exited', 'dead') and instance not in intentional and
                      (state.get('StartedAt') or '').split('-', 1)[0] not in ('', '0001') and
                      (state.get('ExitCode') != 0 or
                       (item.get('HostConfig', {}).get('RestartPolicy') or {}).get('Name') not in (None, '', 'no')))
            if not self.job_stops[source, instance] and (phase == 'restarting' or looping or exited):
                if now - self.stopping.setdefault(key, now) >= STOP_DELAY:
                    desired.add(('container_stopped', target))
                else:
                    waiting.add(key)
            if phase == 'running' and (state.get('Health') or {}).get('Status') == 'unhealthy':
                desired.add(('container_unhealthy', target))
        retained = waiting | {(row['id'], row['instance']) for row, _ in inventory
                              if ('container_stopped', row['id']) in desired}
        self.stopping = {key: since for key, since in self.stopping.items()
                         if not key[0].startswith(prefix) or key in retained}
        self.restarts = {key: count for key, count in self.restarts.items()
                         if not key[0].startswith(prefix) or key in present}
        active = {(row['kind'], row['target']) for row in await self.alerts.active()
                  if row['kind'] in CONTAINER_KINDS and row['target'].startswith(prefix)}
        for kind, target in active - desired:
            await self.alerts.clear(kind, target)
        for kind, target in desired - active:
            message = 'The container is unhealthy' if kind == 'container_unhealthy' else 'The container stopped or keeps restarting'
            await self.alerts.set(kind, target, 'warning', message, {})
        revisit.extend(self.stopping[key] + STOP_DELAY for key in waiting)
        return min(revisit, default=None)

    async def run(self, publish, interested):
        services = self.docker.services
        if not services.sources:
            return

        def changed():
            services.invalidate()
            self.pending.set()

        tasks = [asyncio.create_task(services.watch_docker(source, changed)) for source in services.sources.values()]
        changed()
        deadline = None
        try:
            while True:
                try:
                    await asyncio.wait_for(self.pending.wait(), None if deadline is None else max(0, deadline - self.clock()))
                    await asyncio.sleep(EVENT_JOIN)
                except TimeoutError:
                    pass
                self.pending.clear()
                settings = await self.settings()
                deadline = None
                inventories = await asyncio.gather(*(self.docker.inventory(source) for source in services.sources.values()),
                                                   return_exceptions=True)
                for source, inventory in zip(services.sources, inventories):
                    if isinstance(inventory, BaseException):
                        continue  # Keep alerts across an unavailable source.
                    due = await self.containers(source, inventory, settings)
                    if due is not None:
                        deadline = due if deadline is None else min(deadline, due)
                if interested.is_set():
                    try:
                        publish(await services.list())
                    except (ApiError, OSError) as error:
                        LOG.warning('Docker event snapshot failed: %s', type(error).__name__)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
