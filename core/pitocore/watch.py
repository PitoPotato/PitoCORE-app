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
from datetime import datetime, timedelta

from .errors import ApiError, bad
from .files import disk_work
from .services import EVENT_JOIN

LIMITS = ('disk', 'cpu', 'ram', 'temperature')
BATTERY = ('battery_low', 'battery_critical')
DEFAULTS = dict(disk=90, cpu=90, ram=90, temperature=85, minutes=5, ignore=[],
                clear=dict.fromkeys(LIMITS), power=True, battery_low=20, battery_critical=10,
                containers=['started', 'stopped', 'restarted', 'paused', 'removed'],
                required=[], mute_until=None, report_hour=None)
CONTAINER_KINDS = {'container_stopped': 'The container stopped or keeps restarting',
                   'container_unhealthy': 'The container is unhealthy',
                   'container_required': 'A required container is missing, stopped or unhealthy'}
STOP_DELAY = 30
CONTAINER = re.compile(r'(?:docker:[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}:[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}|[a-f0-9]{64})')
LOG = logging.getLogger(__name__)


class Watch:
    remedies = None

    def __init__(self, state, alerts, docker=None, clock=time.monotonic):
        self.state, self.alerts, self.docker, self.clock = state, alerts, docker, clock
        self.since, self.stopping, self.restarts = {}, {}, {}
        self.job_stops = Counter()
        self.settled, self.changing, self.failed, self.counts = {}, {}, {}, {}
        self.pending = asyncio.Event()
        self.dirty = set()
        self.sample_lock = asyncio.Lock()
        self.current = None
        self.mute_changed = asyncio.Event()
        self.muted = False
        self.started = state.clock()
        self.problem = None

    def _settings(self, changes=None):
        with self.state.lock, self.state.db as db:
            db.execute('CREATE TABLE IF NOT EXISTS alert_settings (id INTEGER PRIMARY KEY, value TEXT NOT NULL)')
            row = db.execute('SELECT value FROM alert_settings WHERE id=1').fetchone()
            settings = DEFAULTS | (json.loads(row[0]) if row else {})
            if changes is not None:
                settings.update(changes)
                for key in LIMITS:
                    low, high = settings['clear'][key], settings[key]
                    if low is not None and (type(low) not in (int, float) or high is None or not 0 <= low < high):
                        if 'clear' in changes:
                            raise bad(f'clear.{key} must be below its limit')
                        # An old client can disable or lower the limit without sending clear.
                        settings['clear'][key] = None
                db.execute('INSERT OR REPLACE INTO alert_settings VALUES (1,?)', (json.dumps(settings),))
            if (settings['mute_until'] or 0) <= self.state.clock():
                settings['mute_until'] = None
            return settings

    async def settings(self):
        return await asyncio.to_thread(self._settings)

    async def configure(self, changes):
        if not changes or set(changes) - set(DEFAULTS):
            raise bad('Expected alert settings')
        for key in (*LIMITS, *BATTERY, 'minutes'):
            if key not in changes:
                continue
            value = changes[key]
            if key != 'minutes' and value is None:
                continue
            ceiling = {'temperature': 200, 'minutes': 1440}.get(key, 100)
            if type(value) not in (int, float) or not 0 <= value <= ceiling:
                raise bad(f'{key} must be between 0 and {ceiling}')
        if 'clear' in changes and (not isinstance(changes['clear'], dict) or set(changes['clear']) != set(LIMITS)):
            raise bad('Expected recovery values for all four resources')
        if 'power' in changes and type(changes['power']) is not bool:
            raise bad('power must be a boolean')
        hour, until = changes.get('report_hour'), changes.get('mute_until')
        if hour is not None and (type(hour) is not int or not 0 <= hour <= 23):
            raise bad('report_hour must be an hour from 0 to 23')
        if until is not None and (type(until) not in (int, float) or not 0 <= until <= self.state.clock() + 30 * 86400):
            raise bad('mute_until must be a Unix time at most 30 days ahead')
        for key in ('ignore', 'required', 'containers'):
            if key not in changes:
                continue
            items = changes[key]
            if not isinstance(items, list) or len(items) > 1000:
                raise bad(f'Expected a list of at most 1000 items for {key}')
            for item in items:
                if key == 'containers':
                    if item not in DEFAULTS['containers']:
                        raise bad('Unknown container change')
                elif not isinstance(item, str) or not CONTAINER.fullmatch(item) or (
                        key == 'required' and not item.startswith('docker:')):
                    raise bad(f'Invalid container id in {key}')
            changes = changes | {key: list(dict.fromkeys(items))}
        async with self.sample_lock:
            settings = await disk_work(self._settings, changes)
            for key in tuple(self.since):
                if key[0] in changes or 'minutes' in changes:
                    self.since.pop(key)
            if self.current is not None:
                await self._sample(self.current, settings)
            if 'mute_until' in changes:
                self.muted = settings['mute_until'] is not None
                await self.alerts.start()
                self.mute_changed.set()
        self.rescan()
        return settings

    def monitor(self, interval):
        last = (self.current or {}).get('ts')
        stale = last is None or self.state.clock() - last > max(180, interval * 3)
        sources = self.docker.services.sources if self.docker else self.counts
        return dict(started=self.started, last_sample=last, interval=interval,
                    sources=[dict(source=s, ok=s in self.counts and s not in self.failed) for s in sources],
                    problem=self.problem or ('stale' if stale else None))

    def _record(self, ts, uptime, day):
        with self.state.lock, self.state.db as db:
            row = db.execute("SELECT value FROM meta WHERE key='monitor'").fetchone()
            boot, last, sent = json.loads(row[0]) if row else (None, None, None)
            current = ts - uptime if uptime is not None else None
            # Allow for rounded uptime and a minute of clock skew across a reboot.
            reboot = (current is not None and boot is not None and current > boot + 2
                      and current >= last - 60)
            report = day is not None and day != sent
            db.execute("INSERT OR REPLACE INTO meta VALUES ('monitor',?)", (json.dumps([current, ts, day or sent]),))
            return last if reboot else None, report

    async def _daily(self, sample, hour, history):
        ts = sample['ts']
        day = None
        if hour is not None and history is not None:
            local = datetime.fromtimestamp(ts)
            due = local.replace(hour=hour, minute=0, second=0, microsecond=0)
            if due > local:
                due -= timedelta(days=1)
            sources = self.docker.services.sources if self.docker else ()
            if ts - due.timestamp() < 10800 and all(s in self.counts or s in self.failed for s in sources):
                day = due.date().isoformat()
        last, report = await disk_work(self._record, ts, sample.get('uptime_seconds'), day)
        if last is not None:
            await self.alerts.event('machine_started', 'machine', 'info', 'Machine started', {'last_sample': last})
        if report:
            disks = sample.get('disks') or []
            main = next((d for d in disks if d['mount'] == '/' or d['device'] == 'C:'), disks[0] if disks else {})
            data = await asyncio.to_thread(history.daily, int(ts), main.get('device'))
            count = await asyncio.to_thread(self.state.one, 'SELECT count(*) FROM alert_counts WHERE ts>? AND ts<=?',
                                           ts - 86400, self.state.clock())
            data.update(alerts=count[0], running=sum(v[0] for v in self.counts.values()),
                        total=sum(v[1] for v in self.counts.values()))
            await self.alerts.event('report', 'machine', 'info', 'Daily report', data)

    async def sample(self, current, history=None):
        async with self.sample_lock:
            self.current = current
            settings = await self.settings()
            if self.muted and settings['mute_until'] is None:
                await self.alerts.start()
            self.muted = settings['mute_until'] is not None
            await self._sample(current, settings)
            if self.remedies:
                try:
                    await self.remedies.sample(current)
                except Exception as error:
                    LOG.warning('Remedy sampling failed: %s', type(error).__name__)
            if 'ts' in current:
                await self._daily(current, settings['report_hour'], history)

    async def expire_mute(self):
        while True:
            self.mute_changed.clear()
            until = (await self.settings())['mute_until']
            if until is None:
                await self.mute_changed.wait()
                continue
            try:
                await asyncio.wait_for(self.mute_changed.wait(), max(0, until - self.state.clock()))
            except TimeoutError:
                await self.alerts.start()

    async def _sample(self, current, settings):
        values = {('cpu', 'machine'): current.get('cpu'), ('ram', 'machine'): current.get('ram', {}).get('percent'),
                  ('temperature', 'machine'): max((t['celsius'] for t in (current.get('temperature') or [])
                                                   if math.isfinite(t['celsius'])), default=None)}
        labels = {}
        for disk in current.get('disks', []):
            target = hashlib.sha256(disk['mount'].encode('utf-8', 'surrogateescape')).hexdigest()[:16]
            values['disk', target] = disk['percent']
            mount = disk['mount']
            if mount == '/' or re.fullmatch(r'[A-Za-z]:\\', mount):
                labels[target] = mount.rstrip('\\')
        rows = await self.alerts.active()
        active = {(row['kind'], row['target']) for row in rows if row['kind'] in LIMITS}
        await self._power(current, settings, {row['kind'] for row in rows})
        now = self.clock()
        for key in values.keys() | active | self.since.keys():
            kind, target = key
            limit, value = settings[kind], values.get(key)
            low = settings['clear'][kind]
            if limit is None or key not in values or value is not None and value <= (limit - 5 if low is None else low):
                self.since.pop(key, None)
                if key in active:
                    await self.alerts.clear(kind, target, muted=settings['mute_until'] is not None)
            elif value is None or not math.isfinite(value) or value <= limit:
                self.since.pop(key, None)
            elif key not in active:
                first = self.since.setdefault(key, now)
                duration = 0 if kind == 'disk' else settings['minutes'] * 60
                if now - first >= duration:
                    data = {'value': value, 'limit': limit}
                    if target in labels:
                        data['mount'] = labels[target]
                    await self.alerts.set(kind, target, 'warning', f'{kind.capitalize()} is above its alert limit', data)
                    self.since.pop(key, None)

    async def _power(self, current, settings, active):
        mains = current.get('on_mains')
        value = (current.get('battery') or {}).get('percent')
        for kind in ('power', *BATTERY):
            limit = settings[kind]
            if limit is None or limit is False or mains is True:
                on = False
            elif mains is None:
                continue
            elif kind == 'power':
                on = True
            elif value is None or not math.isfinite(value):
                continue
            else:
                on = value < limit + 5 if kind in active else value <= limit
            if on and kind not in active:
                level = 'error' if kind == 'battery_critical' else 'warning'
                message = 'Running on battery' if kind == 'power' else 'Battery reached its alert limit'
                data = {} if kind == 'power' else {'value': value, 'limit': limit}
                await self.alerts.set(kind, 'machine', level, message, data)
            elif not on and kind in active:
                await self.alerts.clear(kind, 'machine')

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
        self.rescan()

    @asynccontextmanager
    async def intentional_stop(self, source, instances):
        """Suppress stopped alerts for the listed Docker instances during a job."""
        keys = {(source, instance) for instance in instances}
        self.job_stops.update(keys)
        self.rescan()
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
                self.rescan()

    def _inventory(self, source, current=None):
        with self.state.lock, self.state.db as db:
            db.execute('CREATE TABLE IF NOT EXISTS alert_inventory (source TEXT PRIMARY KEY, value TEXT NOT NULL)')
            if current is not None:
                db.execute('INSERT OR REPLACE INTO alert_inventory VALUES (?,?)', (source, json.dumps(current)))
                return current
            row = db.execute('SELECT value FROM alert_inventory WHERE source=?', (source,)).fetchone()
            return json.loads(row[0]) if row else None

    async def _settle(self, source, current, settings, now, faults):
        if source not in self.settled:
            self.settled[source] = await disk_work(self._inventory, source)
        old = self.settled[source]
        if old:
            for target, after in current.items():
                before = old.get(target)
                if before and before[0] == after[0]:
                    # Keep the last automatic notice time across samples and core restarts.
                    after.extend(before[4:])
                    if after[1] in ('restarting', 'crash') and after[3] > before[3]:
                        # Compare the count when the container actually returns to running.
                        after[3] = before[3]
        if current == old:
            self.changing.pop(source, None)
            return
        if old is not None:
            previous, due = self.changing.get(source, (None, None))
            if current != previous:
                self.changing[source] = current, now + 10
                return now + 10
            if now < due:
                return due
            changes = []
            for target in sorted(old.keys() | current.keys()):
                before, after = old.get(target), current.get(target)
                if before == after or target in settings['ignore'] or (after or before)[0] in settings['ignore']:
                    continue
                prior = before[1] if before else None
                if after is None:
                    action = 'removed'
                elif after[1] == 'running':
                    automatic = before and after[0] == before[0] and after[3] > before[3]
                    action = 'restarted' if automatic or prior in ('running', 'restarting') else 'started'
                    if automatic and action in settings['containers']:
                        ts = self.state.clock()
                        if ('container_stopped', target) in faults or (len(after) > 4 and ts - after[4] < 3600):
                            continue
                        after[4:] = [ts]
                elif after[1] == 'paused' and prior != 'paused':
                    action = 'paused'
                elif after[1] == 'exited' and prior in ('running', 'paused', 'restarting'):
                    action = 'stopped'
                else:
                    continue
                if action in settings['containers']:
                    changes.append((action, target))
            if len(changes) > 5:
                await self.alerts.event('container_changed', source, 'info', 'Multiple container changes',
                                        {'count': len(changes)})
            else:
                for action, target in changes:
                    kind = 'container_stopped_ok' if action == 'stopped' else 'container_' + action
                    await self.alerts.event(kind, target, 'info', f'Container {action}', {})
        self.settled[source] = await disk_work(self._inventory, source, current)
        self.changing.pop(source, None)

    async def containers(self, source, inventory, settings):
        now = self.clock()
        if isinstance(inventory, BaseException):
            self.changing.pop(source, None)
            due = self.failed.setdefault(source, now) + 60
            if now < due:
                return due
            await self.alerts.set('docker_unavailable', source, 'error', 'Docker source is unavailable', {})
            return now + 60
        if source in self.failed or source not in self.counts:
            self.failed.pop(source, None)
            await self.alerts.clear('docker_unavailable', source)
        prefix = 'docker:' + source + ':'
        active = {(row['kind'], row['target']) for row in await self.alerts.active()
                  if row['kind'] in CONTAINER_KINDS and row['target'].startswith(prefix)}
        intentional = await disk_work(self._intentional, source,
                                      {row['instance'] for row, item in inventory if
                                       item['State'].get('Status') not in ('running', 'restarting')})
        desired = set()
        loops = set()
        waiting = set()
        current = {}
        required = {target for target in settings['required'] if target.startswith(prefix)}
        present = set()
        revisit = []
        for row, item in inventory:
            target, instance = row['id'], row['instance']
            state = item['State']
            phase = state.get('Status')
            unhealthy = (state.get('Health') or {}).get('Status') == 'unhealthy'
            exited = (phase in ('exited', 'dead') and instance not in intentional and
                      (state.get('StartedAt') or '').split('-', 1)[0] not in ('', '0001') and
                      (state.get('ExitCode') != 0 or
                       (item.get('HostConfig', {}).get('RestartPolicy') or {}).get('Name') not in (None, '', 'no')))
            crash = exited and not self.job_stops[source, instance]
            current[target] = [instance, 'crash' if crash else phase, state.get('StartedAt'), item.get('RestartCount', 0)]
            if phase == 'restarting':
                loops.add(instance)
            if target in required:
                count = item.get('RestartCount', 0)
                previous, last = self.restarts.get((target, instance), (count, None))
                last = now if count > previous else last
                self.restarts[target, instance] = count, last
                present.add((target, instance))
                if last is not None and now - last < STOP_DELAY:
                    loops.add(instance)
                if phase == 'running' and not unhealthy:
                    required.remove(target)
                continue
            if target in settings['ignore'] or instance in settings['ignore']:
                continue
            key = target, instance
            present.add(key)
            count = item.get('RestartCount', 0)
            before, last = self.restarts.get(key, (count, None))
            last = now if count > before else None if count < before else last
            self.restarts[key] = count, last
            looping = phase == 'running' and last is not None and now - last < STOP_DELAY
            if looping:
                loops.add(instance)
                revisit.append(last + STOP_DELAY)
            if not self.job_stops[source, instance] and (phase == 'restarting' or looping or exited):
                if ('container_stopped', target) in active or now - self.stopping.setdefault(key, now) >= STOP_DELAY:
                    desired.add(('container_stopped', target))
                else:
                    waiting.add(key)
            if phase == 'running' and unhealthy:
                desired.add(('container_unhealthy', target))
        self.counts[source] = sum(item[1] == 'running' for item in current.values()), len(current)
        due = await self._settle(source, current, settings, now, active | desired)
        if due is not None:
            revisit.append(due)
        for target in required:
            key = target, None
            if ('container_required', target) in active or now - self.stopping.setdefault(key, now) >= STOP_DELAY:
                desired.add(('container_required', target))
            else:
                waiting.add(key)
        retained = waiting | {(row['id'], row['instance']) for row, _ in inventory
                              if ('container_stopped', row['id']) in desired}
        retained.update((target, None) for target in required)
        self.stopping = {key: since for key, since in self.stopping.items()
                         if not key[0].startswith(prefix) or key in retained}
        self.restarts = {key: count for key, count in self.restarts.items()
                         if not key[0].startswith(prefix) or key in present}
        for kind, target in active - desired:
            await self.alerts.clear(kind, target)
        for kind, target in desired - active:
            await self.alerts.set(kind, target, 'warning', CONTAINER_KINDS[kind], {})
        revisit.extend(self.stopping[key] + STOP_DELAY for key in waiting)
        if self.remedies:
            try:
                delay = await self.remedies.observe(inventory, desired, settings, intentional, loops)
                if delay is not None:
                    revisit.append(now + delay)
            except Exception as error:
                LOG.warning('Remedy observation failed: %s', type(error).__name__)
                revisit.append(now + 60)
        return min(revisit, default=None)

    def rescan(self, source=None):
        if source is None:
            self.dirty.update(self.docker.services.sources if self.docker else ())
        else:
            self.dirty.add(source)
        self.pending.set()

    async def run(self, publish, interested):
        services = self.docker.services
        if not services.sources:
            return

        services.on_change = self.rescan
        tasks = [asyncio.create_task(services.watch_docker(source)) for source in services.sources.values()]
        self.rescan()
        deadlines = {}
        skipped = Counter()
        try:
            while True:
                deadline = min(deadlines.values(), default=None)
                delay = None if deadline is None else max(0, deadline - self.clock())
                if delay != 0:
                    try:
                        await asyncio.wait_for(self.pending.wait(), delay)
                        await asyncio.sleep(EVENT_JOIN if delay is None else min(EVENT_JOIN, max(0, deadline - self.clock())))
                    except TimeoutError:
                        pass
                self.pending.clear()
                dirty, self.dirty = self.dirty, set()
                expired = {name for name, at in deadlines.items() if at <= self.clock()}
                names = sorted(dirty | expired)
                settings = await self.settings()
                generations = services.generation.copy()
                inventories = await asyncio.gather(*(self.docker.inventory(services.sources[name], cached=True,
                                                                           fresh=name in expired and name not in dirty)
                                                     for name in names),
                                                   return_exceptions=True)
                for source, inventory in zip(names, inventories):
                    deadlines.pop(source, None)
                    if generations[source] != services.generation[source]:
                        self.rescan(source)
                        skipped[source] += 1
                        if skipped[source] < 3:
                            continue
                    skipped.pop(source, None)
                    due = await self.containers(source, inventory, settings)
                    if due is not None:
                        deadlines[source] = due
                if interested.is_set():
                    try:
                        publish(await services.list(use_last=True))
                    except (ApiError, OSError) as error:
                        LOG.warning('Docker event snapshot failed: %s', type(error).__name__)
        finally:
            services.on_change = None
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
