"""Opt-in automatic fixes. Watch owns the fault decisions, Jobs owns execution."""
import asyncio
import json
import logging
import os

import psutil

from .errors import ApiError, bad
from .files import disk_work
from .remedy_trash import Trash
from .remedy_events import Evidence
from .trash import mount_id
from .watch import CONTAINER

ACTOR = {'id': None, 'name': 'remedy'}
TOOLS = {'build_cache': 'builder', 'dangling_images': 'image'}
DEFAULT = dict(enabled=False, limit=85, build_cache=False, dangling_images=False, trash=False, unknown=[])
LOG = logging.getLogger(__name__)


def volume(path):
    # Docker's folder is closed to other users. O_PATH finds its mount without reading it.
    fd = os.open(path, os.O_PATH | os.O_DIRECTORY)
    try:
        return mount_id(fd)
    finally:
        os.close(fd)


def validate(data, sources):
    if (not isinstance(data, dict) or data.keys() != DEFAULT.keys()
            or type(data['limit']) is not int or not 50 <= data['limit'] <= 99
            or any(type(data[k]) is not bool for k in ('enabled', *TOOLS, 'trash'))
            or data['enabled'] and not any(data[k] for k in (*TOOLS, 'trash'))
            or not isinstance(data['unknown'], list)
            or not all(isinstance(k, str) and k in sources and sources[k].manage for k in data['unknown'])
            or len(set(data['unknown'])) != len(data['unknown'])):
        raise bad('Invalid disk rule')


def action(row, item, settings, intentional):
    state = item['State']
    if (not row['can_control'] or row['id'] in settings['ignore'] or row['instance'] in settings['ignore']
            or row['instance'] in intentional or state.get('Restarting')):
        return None
    if state['Status'] == 'running' and (state.get('Health') or {}).get('Status') == 'unhealthy':
        return 'restart'
    if state['Status'] == 'exited':
        return 'start'
    return None


class Remedies:
    def __init__(self, watch, files, store):
        self.watch, self.state, self.docker = watch, watch.state, watch.docker
        self.services, self.jobs = self.docker.services, self.docker.jobs
        self.clock, self.alerts = self.state.clock, watch.alerts
        self.trash = Trash(self.state, files, store)
        self.evidence = Evidence(self.state, self.docker)
        row = self.state.one("SELECT value FROM meta WHERE key='remedies'")
        self.data = json.loads(row[0]) if row else dict(disk=DEFAULT.copy(), rules={}, ran=None, result=None)
        self.rules = self.data['rules']
        self.high, self.stable, self.last_sample = {}, {}, None
        self.writes = asyncio.Lock()

    async def save(self):
        async with self.writes:
            await disk_work(self.state.run, "INSERT OR REPLACE INTO meta VALUES ('remedies',?)", json.dumps(self.data))

    def recent(self, rule):
        return [t for t in rule['times'] if t > self.clock() - 3600]

    async def describe(self):
        services = {r['id']: r for r in (await self.services.list())['services'] if r['kind'] == 'docker'}
        containers = []
        for key in sorted(set(services) | self.rules.keys()):
            row = services.get(key, {})
            rule = self.rules.get(key, {})
            containers.append(dict(id=key, missing=not row, protected=row.get('protected', False),
                                   can_control=row.get('can_control', False), enabled=bool(rule),
                                   last=rule.get('last'), failed=rule.get('failed', False),
                                   left=3 - len(self.recent(rule)) if rule else 3))
        return dict(disk=self.data['disk'], last=self.data['result'], containers=containers)

    async def configure(self, change):
        if change.keys() == {'disk'}:
            validate(change['disk'], self.services.sources)
            self.data['disk'] = change['disk']
            self.high.clear()
        else:
            target, enabled = change.get('id'), change.get('enabled')
            if (change.keys() - {'id', 'enabled', 'confirm'} or not isinstance(target, str)
                    or not target.startswith('docker:') or not CONTAINER.fullmatch(target)
                    or type(enabled) is not bool or not isinstance(change.get('confirm', ''), str)):
                raise bad('Invalid container rule')
            if enabled:
                source, name = self.docker.container(target)
                rights = self.services._rights(target, source)
                if not rights['can_control']:
                    raise ApiError(403, 'read_only', 'This container is read-only')
                if rights['protected'] and change.get('confirm') != name:
                    raise ApiError(409, 'confirm_name', 'Type the name of the container to confirm')
                await self.services._instance(source, name)
                history = self.data.setdefault('disabled', {}).pop(target, [])
                rule = self.rules.setdefault(target, dict(times=history, failed=False))
                rule['confirmed'] = rights['protected']
            else:
                old = self.rules.pop(target, None)
                if old and self.recent(old):
                    self.data.setdefault('disabled', {})[target] = self.recent(old)
                self.stable.pop(target, None)
        await self.save()
        if 'disk' not in change and not enabled:
            await self.alerts.clear('remedy_failed', target)
        self.watch.pending.set()

    def busy(self, row, owner=None):
        return (self.watch.job_stops[row['source'], row['instance']] or
                any(key[0] == row['source'] and job != owner for key, job in self.jobs.targets.items()))

    async def result(self, target, rule, result):
        name = target.split(':')[-1]
        data = dict(attempt=rule['attempt'], result=result, fault=rule['fault'])
        if rule.get('alert'):
            data['alert'] = rule['alert']
        rule.pop('pending', None)
        rule['last'] = data | dict(ts=self.clock())
        if result == 'failed' and rule['attempt'] >= 3:
            rule['failed'] = True
        await self.save()
        level = 'info' if result in ('running', 'manual') else 'warning'
        message = f'{name} was stopped on purpose.' if result == 'manual' else f'{name}: automatic fix {result}'
        await self.alerts.event('remedy_container', target, level, message, data)
        if rule['failed'] and self.rules.get(target) is rule:
            await self.alerts.set('remedy_failed', target, 'error', f'Automatic fixes stopped for {name}', {})

    async def observe(self, inventory, desired, settings, intentional, loops):
        revisit = []
        for row, item in inventory:
            target, instance = row['id'], row['instance']
            rule = self.rules.get(target)
            if not rule:
                continue
            state = item['State']
            if state['Status'] == 'running':
                self.evidence.running(row, item)
            if instance in loops:
                self.stable.pop(target, None)
                revisit.append(30)
                continue
            if self.busy(row) or target in self.services.busy:
                revisit.append(10)
                continue
            if rule['failed'] or 'pending' in rule:
                running = state['Status'] == 'running' and (state.get('Health') or {}).get('Status') != 'unhealthy'
                signature = instance, state.get('StartedAt'), item.get('RestartCount')
                if running:
                    before = self.stable.get(target)
                    if not before or before[0] != signature:
                        self.stable[target] = signature, self.watch.clock()
                    left = 60 - (self.watch.clock() - self.stable[target][1])
                    if left > 0:
                        revisit.append(left)
                        continue
                    if rule['failed']:
                        rule['failed'] = False
                        await self.alerts.clear('remedy_failed', target)
                        await self.save()
                    else:
                        await self.result(target, rule, 'running' if rule['pending'] == instance else 'changed')
                    continue
                self.stable.pop(target, None)
                if 'pending' in rule:
                    if (rule['pending'] == instance and state['Status'] == 'exited' and
                            (instance in intentional or await self.evidence.check(row, item) == 'manual')):
                        await self.result(target, rule, 'manual')
                        continue
                    await self.result(target, rule, 'failed' if rule['pending'] == instance else 'changed')
                if rule['failed']:
                    continue
            fault = next((kind for kind, key in desired if key == target), None)
            command = action(row, item, settings, intentional)
            if not command or row['protected'] and not rule['confirmed']:
                continue
            if command == 'start':
                if not fault and (target, instance) in self.watch.stopping:
                    continue
                verdict = await self.evidence.check(row, item)
                if verdict != 'crash':
                    if (rule.get('last') or {}).get('result') != verdict:
                        rule['last'] = dict(result=verdict, ts=self.clock())
                        await self.save()
                    continue
                fault = fault or 'container_stopped'
            if not fault:
                continue
            times = self.recent(rule)
            if len(times) >= 3:
                rule['failed'] = True
                await self.save()
                await self.alerts.set('remedy_failed', target, 'error',
                                      f"Automatic fixes stopped for {row['name']}", {})
                continue
            if times:
                left = times[0] + (120 if len(times) == 1 else 600) - self.clock()
                if left > 0:
                    revisit.append(left)
                    continue
            source = self.services.sources[row['source']]
            try:
                self.docker.submit(source, 'remedy.' + command, row['name'], ACTOR,
                                   self.attempt(source, row, rule, command, fault), key=('container', row['name']))
            except ApiError:
                revisit.append(10)
        return min(revisit, default=None)

    def attempt(self, source, row, rule, command, fault):
        target, instance, name = row['id'], row['instance'], row['name']

        async def work(job):
            try:
                with self.services.changing(target):
                    fresh = next(((r, item) for r, item in await self.docker.inventory(source)
                                  if r['id'] == target and r['instance'] == instance), None)
                    settings = await self.watch.settings()
                    stops = await disk_work(self.watch._intentional, source.name)
                    if (not fresh or action(*fresh, settings, stops) != command or self.busy(row, job['id'])
                            or self.rules.get(target) is not rule or fresh[0]['protected'] and not rule['confirmed']):
                        return 1, 'Conditions changed'
                    rule['alert'] = next((r['id'] for r in await self.alerts.active()
                                          if r['target'] == target and r['kind'] == fault), None)
                    if command == 'start' and self.evidence.verdict(
                            self.evidence.get(source.name, instance), fresh[1]) != 'crash':
                        return 1, 'Conditions changed'
                    if not rule['alert'] and command != 'start':
                        return 1, 'Fault cleared'
                    times = self.recent(rule) + [self.clock()]
                    rule.update(times=times, attempt=len(times), pending=instance, fault=fault)
                    self.stable.pop(target, None)
                    await self.save()
                    try:
                        await self.services.checked_instance(source, name, instance)
                        if self.rules.get(target) is not rule or self.busy(row, job['id']):
                            await self.result(target, rule, 'changed')
                            return 1, 'Conditions changed'
                        if command == 'restart':
                            self.evidence.own.add((source.name, instance))
                        try:
                            code, _ = await self.services._docker(source, command, '--', instance, timeout=60)
                        finally:
                            self.evidence.own.discard((source.name, instance))
                    except (ApiError, OSError, TimeoutError):
                        code = 1
                    if code:
                        await self.result(target, rule, 'failed')
                    return code, ''
            finally:
                self.watch.pending.set()
        return work

    async def location(self, source):
        if source.host.startswith('unix://'):
            try:
                root = (await self.docker.read(source, 'info', '--format', '{{.DockerRootDir}}')).strip()
                if os.path.isabs(root):
                    return await disk_work(volume, root)
            except (ApiError, OSError, ValueError):
                pass
        return None

    async def preview(self):
        sources = []
        for source in self.services.sources.values():
            if not source.manage:
                continue
            row = dict(name=source.name, known=await self.location(source) is not None,
                       build_cache=None, dangling_images=None)
            try:
                images = await self.docker.resources(source, 'images')
                old = [i for i in images if not i['tags'] and not i['used_by'] and i['created']
                       and i['created'] < self.clock() - 7 * 86400]
                row['dangling_images'] = dict(count=len(old), bytes=sum(i['size'] or 0 for i in old))
                # Docker's summary cannot break down reclaimable bytes by age.
                row['build_cache'] = (await self.docker.disk_summary(source))['build_cache']['reclaimable']
            except (ApiError, OSError, ValueError, KeyError):
                LOG.warning('Automatic cleanup estimate unavailable')
            sources.append(row)
        return dict(sources=sources, trash=await disk_work(self.trash.scan))

    async def sample(self, sample):
        rule = self.data['disk']
        if not rule['enabled'] or 'ts' in sample and self.last_sample == sample['ts']:
            return
        self.last_sample = sample.get('ts')
        high = {d['mount']: d.get('device') for d in sample['disks'] if d['percent'] > rule['limit']}
        previous, self.high = self.high, high
        if self.data['ran'] is not None and self.clock() - self.data['ran'] < 21600:
            return
        for path, device in high.items():
            if path in previous and device == previous[path]:
                try:
                    self.jobs.submit(None, 'remedy.disk', 'disk', ACTOR, self.clean(path, rule), key=('remedy.disk',))
                except ApiError:
                    pass
                break

    def clean(self, path, rule):
        async def work(job):
            mount = await disk_work(volume, path)
            before = usage = await disk_work(psutil.disk_usage, path)
            if before.percent <= rule['limit'] or rule is not self.data['disk']:
                return 0, ''
            self.data['ran'] = self.clock()
            await self.save()
            failed = False
            try:
                for step in (*TOOLS, 'trash'):
                    if not rule[step]:
                        continue
                    sources = [None] if step == 'trash' else list(self.services.sources.values())
                    for source in sources:
                        if rule is not self.data['disk'] or usage.percent <= rule['limit'] - 5:
                            return int(failed), ''
                        if source:
                            if not source.manage or any(key[0] == source.name and owner != job['id']
                                                        for key, owner in self.jobs.targets.items()):
                                continue
                            location = await self.location(source)
                            if location != mount and not (location is None and source.name in rule['unknown']):
                                continue
                        if rule is not self.data['disk'] or await disk_work(volume, path) != mount:
                            return 1, 'Disk changed'
                        result = 'failed'
                        try:
                            if source:
                                self.docker.claim(source, ('prune', step), job['id'])
                                code, _ = await self.docker.command(source, TOOLS[step], 'prune', '--force',
                                                                    '--filter', 'until=168h')
                                self.docker.invalidate_disk(source, False)
                            else:
                                await disk_work(self.trash.scan, mount, True)
                                code = 0
                            result = 'failed' if code else 'ok'
                        except (ApiError, OSError, TimeoutError):
                            LOG.warning('Automatic disk cleanup step failed')
                        finally:
                            await disk_work(self.state.audit, ACTOR, 'remedy.' + step, source and source.name, result)
                        failed |= result != 'ok'
                        usage = await disk_work(psutil.disk_usage, path)
                return int(failed), ''
            finally:
                data = dict(freed=max(0, usage.free - before.free), before=before.percent, after=usage.percent)
                self.data['result'] = data | dict(ts=self.clock())
                await self.save()
                await self.alerts.event('remedy_disk', 'machine', 'info', 'Automatic disk cleanup finished', data)
        return work
