"""Containers of every configured Docker daemon, and chosen systemd user services, as one list.

Ids look like `docker:<source>:<container name>` and `systemd:user:<unit>`.
"""
import asyncio
import json
import re
import time
from contextlib import contextmanager

from .config import NAME, SELF
from .errors import ApiError, bad, missing
from .process import run

ACTIONS = ('start', 'stop', 'restart')
CONTAINER_ID = re.compile(r'[0-9a-f]{64}')
LOG_LIMIT = 1024 * 1024
LIST_LIMIT = 1000
READ_ATTEMPTS = 3
CONTAINER_EVENTS = ('create', 'destroy', 'die', 'health_status', 'pause', 'rename', 'restart', 'start', 'stop', 'unpause')
EVENT_JOIN = 0.5
EVENT_RETRY = 1
EVENT_FORMAT = '{{.Action}}|{{.Actor.ID}}|{{.TimeNano}}|{{index .Actor.Attributes "signal"}}'


class Services:
    container_event = None
    def __init__(self, config, runner=run, clock=time.monotonic):
        self.config, self.run = config, runner
        self.sources = {d.name: d for d in config.docker}
        self.busy = set()
        self.clock = clock
        self.cache = {}
        self.refresh = {name: asyncio.Lock() for name in (*self.sources, None)}
        self.generation = dict.fromkeys(self.sources, 0)
        self.units_generation = 0
        self.on_change = None
        self.event_errors = {}
        self.streaming = set()
        self.on_stop = None

    def _docker(self, source, *args, **options):
        return self.run('docker', '--host', source.host, *args, **options)

    def _rights(self, service_id, source=None):
        return {'can_control': bool(source and source.manage or
                                    service_id in self.config.control and service_id != 'systemd:user:' + SELF),
                'protected': service_id in self.config.protected}

    async def _containers(self, source):
        code, out = await self._docker(source, 'ps', '-a', '--no-trunc', '--format', '{{json .}}')
        if code:
            raise ApiError(502, 'docker_failed', f'Docker "{source.name}" cannot be read')
        found = []
        for line in filter(None, out.splitlines()):
            row = json.loads(line)
            if not NAME.fullmatch(row['Names']) or not CONTAINER_ID.fullmatch(row['ID']):
                continue
            labels = dict(x.split('=', 1) for x in row.get('Labels', '').split(',') if '=' in x)
            status, state = row['Status'], row['State']
            health = next((h for h in ('unhealthy', 'healthy') if f'({h})' in status), None)
            service_id = f'docker:{source.name}:{row["Names"]}'
            found.append(dict(
                id=service_id, kind='docker', source=source.name, name=row['Names'], instance=row['ID'],
                project=labels.get('com.docker.compose.project'), state=state, detail=status, health=health,
                ok=state == 'running' and health != 'unhealthy', **self._rights(service_id, source)))
        return found

    async def _units(self):
        if not self.config.units:
            return []
        fields = 'Id,LoadState,ActiveState,SubState,Description,InvocationID'
        code, out = await self.run('systemctl', '--user', 'show', '-p', fields, '--', *self.config.units)
        if code:
            raise ApiError(502, 'systemd_failed', 'The systemd user services cannot be read')
        found = []
        for block in out.strip().split('\n\n'):
            row = dict(line.split('=', 1) for line in block.splitlines() if '=' in line)
            if row.get('LoadState') != 'loaded':
                continue
            service_id = f'systemd:user:{row["Id"]}'
            found.append(dict(
                id=service_id, kind='systemd', source='user', name=row['Id'], instance=row.get('InvocationID', ''),
                project=None, state=row['ActiveState'], detail=f'{row["Description"]} ({row["SubState"]})',
                health=None, ok=row['ActiveState'] == 'active', **self._rights(service_id)))
        return found

    @staticmethod
    async def source_results(jobs):
        results = await asyncio.gather(*(job for _, job in jobs), return_exceptions=True)
        return Services._source_results((name, result) for (name, _), result in zip(jobs, results))

    @staticmethod
    def _source_results(results):
        found, errors = {}, []
        for name, result in results:
            if isinstance(result, ApiError):
                errors.append({'source': name, 'message': result.message})
            elif isinstance(result, (ValueError, KeyError, TypeError)):
                errors.append({'source': name, 'message': 'This service source returned invalid information'})
            elif isinstance(result, BaseException):
                raise result
            else:
                found[name] = result
        return found, errors

    async def read_snapshots(self, readers, generation):
        # Each reader makes one attempt. Keep the budget here so retries cannot multiply.
        results, seen = {}, {}
        attempts = dict.fromkeys(readers, 0)
        while names := [name for name in readers if attempts[name] < READ_ATTEMPTS
                        and seen.get(name) != generation(name)]:
            for name in names:
                attempts[name] += 1
                seen[name] = generation(name)
            batch = await asyncio.gather(*(readers[name]() for name in names), return_exceptions=True)
            results.update(zip(names, batch))
        return self._source_results((name, results[name]) for name in readers)

    @staticmethod
    def _service_list(services, errors):
        services.sort(key=lambda s: (s['ok'], s['project'] or '', s['name']))
        return {'services': services[:LIST_LIMIT], 'errors': errors, 'more': len(services) > LIST_LIMIT}

    def _stream_errors(self, errors):
        failed = {error['source'] for error in errors}
        return errors + [dict(source=name, message=message) for name, message in self.event_errors.items()
                         if name not in failed]

    async def _cached(self, slot, read, generation, ttl, use_last=False, fresh=False):
        async with self.refresh[slot]:
            previous = generation()
            entry = self.cache.get(slot)
            if not fresh and entry is not None and (use_last or self.clock() < entry[0]):
                result = entry[1]
            else:
                try:
                    result = await read()
                except (ApiError, ValueError, KeyError, TypeError) as error:
                    result = error
                if previous == generation():
                    self.cache[slot] = self.clock() + ttl(result), result
            if isinstance(result, Exception):
                raise result
            return result

    async def container_rows(self, source, *, use_last=False, fresh=False):
        name = source.name
        return await self._cached(name, lambda: self._containers(source), lambda: self.generation[name],
                                  lambda rows: 60 if name in self.streaming and not isinstance(rows, Exception) else 2,
                                  use_last, fresh)

    async def list(self, *, use_last=False):
        readers = {s.name: lambda s=s: self.container_rows(s, use_last=use_last) for s in self.config.docker}
        readers['systemd'] = lambda: self._cached(None, self._units, lambda: self.units_generation, lambda _: 2)
        found, errors = await self.read_snapshots(readers, lambda name: self.generation.get(name, self.units_generation))
        return self._service_list([row for rows in found.values() for row in rows], self._stream_errors(errors))

    async def watch_docker(self, source):
        filters = ['--filter', 'type=container']
        for event in (*CONTAINER_EVENTS, 'kill'):
            filters.extend(('--filter', 'event=' + event))

        def on_line(line):
            action = line.partition('|')[0].partition(':')[0]
            if self.container_event and action in ('start', 'destroy', 'stop', 'kill', 'die'):
                self.container_event(source.name, line)
            if action in CONTAINER_EVENTS or action == 'kill':
                self.invalidate(source.name)

        loop = asyncio.get_running_loop()
        delay = EVENT_RETRY
        while True:
            started = loop.time()
            stream = asyncio.create_task(self._docker(
                source, 'events', *filters, '--since', str(int(time.time())), '--format', EVENT_FORMAT,
                timeout=None, limit=4096, on_line=on_line))
            try:
                # The CLI has no ready message. A stream that stays open can be checked with one list refresh.
                done, _ = await asyncio.wait((stream,), timeout=EVENT_JOIN)
                if not done:
                    self.streaming.add(source.name)
                    self.event_errors.pop(source.name, None)
                    self.invalidate(source.name)
                await stream
            except (ApiError, OSError):
                pass
            finally:
                self.streaming.discard(source.name)
                stream.cancel()
                await asyncio.gather(stream, return_exceptions=True)
            if source.name not in self.event_errors:
                self.event_errors[source.name] = f'Docker "{source.name}" event stream is unavailable'
                self.invalidate(source.name)
            if loop.time() - started >= 30:
                delay = EVENT_RETRY
            await asyncio.sleep(delay)
            delay = min(delay * 2, 30)

    def _parse(self, service_id):
        kind, _, rest = service_id.partition(':')
        source, _, name = rest.partition(':')
        if NAME.fullmatch(name):
            if kind == 'docker' and source in self.sources:
                return self.sources[source], name
            if kind == 'systemd' and source == 'user' and name in self.config.units:
                return None, name
        raise missing('This service does not exist')

    async def _instance(self, source, name):
        code, out = await self._docker(source, 'inspect', '--type', 'container', '--format',
                                       '{{.Id}} {{.Name}}', '--', name)
        instance, _, actual = out.strip().partition(' ')
        if code or actual != '/' + name or not CONTAINER_ID.fullmatch(instance):
            raise missing('This container does not exist any more')
        return instance

    async def checked_instance(self, source, name, instance):
        current = await self._instance(source, name)
        if current != instance:
            raise ApiError(409, 'changed', 'The container changed. Refresh the list.')
        return current

    def invalidate(self, source):
        if source is None:
            self.units_generation += 1
            self.cache.pop(None, None)
        elif source in self.generation:
            self.generation[source] += 1
            self.cache.pop(source, None)
            if self.on_change is not None:
                self.on_change(source)

    @contextmanager
    def changing(self, service_id):
        if service_id in self.busy:
            raise ApiError(409, 'busy', 'Another action on this service is still running')
        self.busy.add(service_id)
        try:
            yield
        finally:
            self.busy.discard(service_id)
            kind, _, rest = service_id.partition(':')
            self.invalidate(rest.partition(':')[0] if kind == 'docker' else None)

    async def docker_action(self, source, name, instance, *command, arguments=()):
        current = await self.checked_instance(source, name, instance)
        code, _ = await self._docker(source, *command, '--', current, *arguments, timeout=60)
        if code:
            await self.checked_instance(source, name, instance)
            raise ApiError(502, 'action_failed', 'The action failed. Look at the log of the service.')
        if command == ('stop',) and self.on_stop is not None:
            await self.on_stop(source.name, (current,))

    async def logs(self, service_id, lines, timestamps=True, since=None):
        source, name = self._parse(service_id)
        lines = str(max(1, min(lines, 2000)))
        if source:
            instance = await self._instance(source, name)
            flags = ['--timestamps'] if timestamps else []
            if since is not None:
                flags.extend(('--since', f'{since}s'))
            code, out = await self._docker(source, 'logs', *flags, '--tail', lines, '--', instance,
                                           limit=LOG_LIMIT, tail=True)
        else:
            code, out = await self.run('journalctl', '--user', '--no-pager', '-o', 'short-iso', '-n', lines,
                                       '-u', name, limit=LOG_LIMIT, tail=True)
        if code:
            raise ApiError(502, 'logs_failed', 'The log cannot be read')
        return out.encode()[-LOG_LIMIT:].decode(errors='ignore')

    async def act(self, service_id, action, instance, confirm=None):
        """`instance` is what the person saw: a container that was recreated since then is refused."""
        if action not in ACTIONS:
            raise bad('This action does not exist')
        source, name = self._parse(service_id)
        rights = self._rights(service_id, source)
        if not rights['can_control']:
            raise ApiError(403, 'read_only', 'This service is read-only in the settings of the machine')
        if rights['protected'] and action != 'start' and confirm != name:
            raise ApiError(409, 'confirm_name', 'Type the name of the service to confirm')
        with self.changing(service_id):
            if source:
                await self.docker_action(source, name, instance, action)
            else:
                code, out = await self.run('systemctl', '--user', 'show', '-p', 'Id', '--value', '--', name)
                if code or out.strip() != name:
                    raise missing('This service does not exist under its configured name')
                code, _ = await self.run('systemctl', '--user', action, '--', name, timeout=60)
                if code:
                    raise ApiError(502, 'action_failed', 'The action failed. Look at the log of the service.')
