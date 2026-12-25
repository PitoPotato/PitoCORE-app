"""On-demand Docker reads, instance-checked writes and detached jobs."""
import asyncio
import csv
import io
import json
import logging
import os
import re
import stat
import tempfile
from datetime import datetime
from pathlib import Path, PurePosixPath
from urllib.parse import unquote

from .config import NAME
from .errors import ApiError, bad, missing
from .jobs import OUTPUT_LIMIT, Jobs
from .services import CONTAINER_ID

JSON_ROWS = '{{json .}}'
COMPOSE = 'com.docker.compose.'
RESTART = ('no', 'on-failure', 'unless-stopped', 'always')
ACTIONS = ('start', 'stop', 'restart', 'pause', 'unpause', 'kill')
RESOURCES = {'images': 'image', 'volumes': 'volume', 'networks': 'network'}
IMAGE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_./:@-]{0,511}')
IMAGE_ID = re.compile(r'(?:sha256:)?[a-f0-9]{64}')
OBJECT_NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,200}')
ENV_NAME = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
SIZE = re.compile(r'(\d+(?:\.\d+)?) ?([kKMGTPE]?i?B)')
DISK_TTL = 300
DISK_TIMEOUT = 60
USAGE_KINDS = {'Images': 'images', 'Containers': 'containers', 'Local Volumes': 'volumes', 'Build Cache': 'build_cache'}


def validation(value, pattern, field):
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise bad(f'Invalid {field}')
    return value


def fields(data, allowed):
    if not isinstance(data, dict) or data.keys() - set(allowed.split()):
        raise bad('Unexpected Docker request fields')


def confirmation(actual, expected):
    if actual != expected:
        raise ApiError(409, 'confirm_name', 'Type the exact name to confirm')


def resource_target(kind, target):
    pattern = {'images': IMAGE_ID, 'networks': CONTAINER_ID, 'volumes': OBJECT_NAME}[kind]
    return validation(target, pattern, 'resource name or ID')


def timestamp(value):
    if not isinstance(value, str) or value.startswith('0001-'):
        return None
    try:
        return int(datetime.fromisoformat(value.replace('Z', '+00:00')).timestamp())
    except (ValueError, OSError, OverflowError):
        # Docker list format uses a numeric offset followed by a timezone abbreviation.
        try:
            return int(datetime.strptime(' '.join(value.split()[:3]), '%Y-%m-%d %H:%M:%S %z').timestamp())
        except (ValueError, OSError, OverflowError):
            return None


def byte_size(value):
    match = SIZE.match(value.strip()) if isinstance(value, str) else None
    if not match:
        return None
    number, unit = match.groups()
    power = 'BKMGTPE'.index(unit[0].upper())
    return round(float(number) * (1024 if 'i' in unit else 1000) ** power)


def size_pair(value):
    first, _, second = value.partition('/')
    return byte_size(first), byte_size(second)


def redactor(values, minimum=1):
    values = sorted({value for value in values if len(value) >= minimum}, key=len, reverse=True)
    pattern = re.compile('|'.join(map(re.escape, values))) if values else None
    return lambda text: pattern.sub('[redacted]', text) if pattern else text


class Docker:
    def __init__(self, services, files, events, state, *, jobs=None):
        self.services, self.files = services, files
        self.jobs = jobs if jobs is not None else Jobs(state, events)
        self.run = services._docker
        self.stats_cache, self.stats_until = None, 0
        self.stats_lock = asyncio.Lock()
        self.inventory_reads = {}
        self.disk_cache, self.disk_until, self.disk_tasks = {}, {}, {}
        self.disk_locks, self.disk_generation = {}, {}
        self.disk_closing = False

    def source(self, name, write=False):
        source = self.services.sources.get(name)
        if source is None:
            raise missing('This Docker source does not exist')
        if write and not source.manage:
            raise ApiError(403, 'read_only', 'This Docker source is read-only')
        return source

    def container(self, service_id, write=False):
        source, name = self.services._parse(service_id)
        if source is None:
            raise missing('This container does not exist')
        return self.source(source.name, write), name

    async def read(self, source, *args, **options):
        code, output = await self.run(source, *args, **options)
        if code:
            raise ApiError(502, 'docker_failed', f'Docker "{source.name}" cannot be read')
        return output

    async def rows(self, source, *args):
        output = await self.read(source, *args)
        try:
            rows = [json.loads(line) for line in output.split('\n') if line.strip()]
            if all(isinstance(row, dict) for row in rows):
                return rows
        except ValueError:
            pass
        raise ApiError(502, 'docker_failed', 'Docker returned invalid information')

    async def inspect(self, source, kind, ids):
        rows = []
        for index in range(0, len(ids), 16):
            rows.extend(await self.rows(source, 'inspect', '--type', kind, '--format', JSON_ROWS,
                                        '--', *ids[index:index + 16]))
        return rows

    async def inventory(self, source, *, cached=False, fresh=False):
        rows = (await self.services.container_rows(source, fresh=fresh) if cached else
                await self.services._containers(source))
        items = await self.inspect(source, 'container', [row['instance'] for row in rows])
        by_id = {item['Id']: item for item in items}
        if len(by_id) != len(rows) or any(row['instance'] not in by_id or
                                          by_id[row['instance']]['Name'] != '/' + row['name'] for row in rows):
            raise ApiError(409, 'changed', 'The container list changed. Refresh the list.')
        return [(row, by_id[row['instance']]) for row in rows]

    async def shared_inventory(self, source):
        key = source.name, self.services.generation[source.name]
        task = self.inventory_reads.get(key)
        if task is None:
            task = self.inventory_reads[key] = asyncio.create_task(self.inventory(source, cached=True))

            def finished(read):
                self.inventory_reads.pop(key, None)
                if not read.cancelled():
                    read.exception()

            task.add_done_callback(finished)
        return await asyncio.shield(task)

    async def read_sources(self, read):
        readers = {s.name: lambda s=s: read(s) for s in self.services.sources.values()}
        return await self.services.read_snapshots(readers, self.services.generation.__getitem__)

    @staticmethod
    def labels(item):
        return item.get('Config', {}).get('Labels') or {}

    def row(self, row, item):
        labels = self.labels(item)
        settings = item.get('NetworkSettings') or {}
        bindings = dict((item.get('HostConfig') or {}).get('PortBindings') or {})
        for port, values in (settings.get('Ports') or {}).items():
            if values or port not in bindings:
                bindings[port] = values
        ports = []
        for key, entries in bindings.items():
            number, _, protocol = key.partition('/')
            for binding in entries or ({},):
                ports.append(dict(host_ip=binding.get('HostIp') or None,
                                  host=int(binding['HostPort']) if binding.get('HostPort', '').isdigit() else None,
                                  container=int(number), protocol=protocol))
        state = item['State']
        health = (state.get('Health') or {}).get('Status')
        health = health if health in ('healthy', 'unhealthy') else None
        return row | dict(project=labels.get(COMPOSE + 'project'), state=state['Status'], health=health,
                          ok=state['Status'] == 'running' and health != 'unhealthy',
                          image=item['Config']['Image'], created=timestamp(item.get('Created')), ports=ports,
                          restart=(item['HostConfig'].get('RestartPolicy') or {}).get('Name') or 'no',
                          service=labels.get(COMPOSE + 'service'), networks=sorted(settings.get('Networks') or {}))

    async def containers(self):
        async def listed(source):
            return [self.row(row, item) for row, item in await self.shared_inventory(source)]

        found, errors = await self.read_sources(listed)
        return {'containers': [row for rows in found.values() for row in rows], 'errors': errors}

    async def detail(self, service_id):
        source, name = self.container(service_id)
        instance = await self.services._instance(source, name)
        item, = await self.inspect(source, 'container', [instance])
        state = item['State']
        if item['Name'] != '/' + name:
            raise missing('This container does not exist under that name')
        env = dict(value.split('=', 1) for value in item['Config'].get('Env') or [] if '=' in value)
        redact = redactor(env.values(), minimum=6)

        row = dict(id=service_id, kind='docker', source=source.name, name=name, instance=instance,
                   detail=state['Status'], **self.services._rights(service_id, source))
        return self.row(row, item) | dict(
            restart_count=item.get('RestartCount', 0),
            command=[redact(value) for value in [item['Path'], *(item.get('Args') or [])]], env_names=sorted(env),
            mounts=[dict(type=mount['Type'], source=mount['Source'], target=mount['Destination'],
                         read_only=not mount['RW'], name=mount.get('Name')) for mount in item.get('Mounts') or []],
            exit_code=state['ExitCode'], started=timestamp(state.get('StartedAt')), finished=timestamp(state.get('FinishedAt')),
            health_log=[dict(start=timestamp(entry.get('Start')), end=timestamp(entry.get('End')),
                             exit_code=entry['ExitCode'], output=redact(entry['Output']))
                        for entry in (state.get('Health') or {}).get('Log') or []])

    async def stats(self):
        async def listed(source):
            result = []
            for row in await self.rows(source, 'stats', '--no-stream', '--no-trunc', '--format', JSON_ROWS):
                if not NAME.fullmatch(row['Name']):
                    continue
                memory, memory_limit = size_pair(row['MemUsage'])
                net_in, net_out = size_pair(row['NetIO'])
                disk_read, disk_write = size_pair(row['BlockIO'])
                cpu, pids = row['CPUPerc'].rstrip('%'), row['PIDs']
                result.append(dict(id=f"docker:{source.name}:{row['Name']}",
                                   cpu=float(cpu) if re.fullmatch(r'\d+(?:\.\d+)?', cpu) else None,
                                   memory=memory, memory_limit=memory_limit, net_in=net_in, net_out=net_out,
                                   disk_read=disk_read, disk_write=disk_write, pids=int(pids) if pids.isdigit() else None))
            return result

        async with self.stats_lock:
            if self.stats_cache is None or self.services.clock() >= self.stats_until:
                found, errors = await self.services.source_results(
                    [(source.name, listed(source)) for source in self.services.sources.values()])
                self.stats_cache = {'stats': [row for rows in found.values() for row in rows], 'errors': errors}
                self.stats_until = self.services.clock() + 3
            return self.stats_cache

    async def change_container(self, service_id, method, action, data):
        source, name = self.container(service_id, write=True)
        instance = validation(data.get('instance'), CONTAINER_ID, 'instance')
        if method == 'POST':
            fields(data, 'instance confirm')
            if action not in ACTIONS:
                raise bad('Invalid container action')
        elif method == 'PATCH':
            fields(data, 'instance confirm name restart')
            if ('name' in data) == ('restart' in data):
                raise bad('Supply exactly one of name or restart')
        else:
            fields(data, 'instance confirm compose')
            if type(data.get('compose', False)) is not bool:
                raise bad('compose must be a boolean')
        if method == 'DELETE' or action != 'start' and service_id in self.services.config.protected:
            confirmation(data.get('confirm'), name)

        with self.services.changing(service_id):
            if method == 'POST':
                await self.services.docker_action(source, name, instance, action)
            elif method == 'PATCH' and 'restart' in data:
                if data['restart'] not in RESTART:
                    raise bad('Invalid restart policy')
                await self.services.docker_action(source, name, instance, 'update', '--restart', data['restart'])
            elif method == 'PATCH':
                new_name = validation(data['name'], OBJECT_NAME, 'name')
                await self.services.docker_action(source, name, instance, 'rename', arguments=(new_name,))
            else:
                await self.services.checked_instance(source, name, instance)
                item, = await self.inspect(source, 'container', [instance])
                if item['State']['Running']:
                    raise ApiError(409, 'running', 'Stop the container before deleting it')
                if self.labels(item).get(COMPOSE + 'project') and data.get('compose') is not True:
                    raise ApiError(409, 'compose_member', 'Confirm that Compose may recreate this container')
                await self.services.docker_action(source, name, instance, 'rm')

    async def usage(self, source):
        key = (source.name, 'usage')
        task = self.measure_disk(source, 'usage')
        if task and key not in self.disk_cache:
            # Keep the caller's wait bounded even if a detail scan was already running.
            try:
                await asyncio.wait_for(asyncio.shield(task), DISK_TIMEOUT + 5)
            except TimeoutError:
                pass
        usage = self.disk_cache.get(key) or {kind: {'size': None, 'reclaimable': None}
                                             for kind in USAGE_KINDS.values()}
        details = self.disk_cache.get((source.name, 'volumes'))
        if details and usage['volumes']['size'] is None:
            return usage | {'volumes': details[1]}
        return usage

    def measure_disk(self, source, kind, identities=None):
        key = (source.name, kind)
        if key in self.disk_tasks:
            return self.disk_tasks[key]
        if self.disk_closing or self.services.clock() < self.disk_until.get(key, 0):
            return None
        task = asyncio.create_task(self.scan_disk(source, key, identities, self.disk_generation.get(source.name, 0)))
        self.disk_tasks[key] = task
        return task

    async def scan_disk(self, source, key, identities, generation):
        lock = self.disk_locks.setdefault(source.name, asyncio.Lock())
        try:
            async with lock:
                if generation != self.disk_generation.get(source.name, 0):
                    return
                if key[1] == 'usage':
                    result = await self.disk_summary(source)
                else:
                    result = await self.volume_sizes(source, identities)
            if generation == self.disk_generation.get(source.name, 0):
                self.disk_cache[key] = result
        except (ApiError, OSError, ValueError, KeyError, TypeError):
            logging.getLogger(__name__).warning('Docker disk scan failed')
        finally:
            if generation == self.disk_generation.get(source.name, 0):
                self.disk_until[key] = self.services.clock() + DISK_TTL
            self.disk_tasks.pop(key, None)

    async def disk_summary(self, source):
        output = await self.read(source, 'system', 'df', '--format', JSON_ROWS, timeout=DISK_TIMEOUT)
        rows = [json.loads(line) for line in output.splitlines() if line.strip()]
        usage = {kind: {'size': None, 'reclaimable': None} for kind in USAGE_KINDS.values()}
        for row in rows:
            if row['Type'] in USAGE_KINDS:
                usage[USAGE_KINDS[row['Type']]] = {
                    'size': byte_size(row['Size']), 'reclaimable': byte_size(row['Reclaimable'])}
        return usage

    async def volume_sizes(self, source, identities):
        output = await self.read(source, 'system', 'df', '--verbose', timeout=DISK_TIMEOUT)
        sizes, table = {}, False
        total, unused, complete = 0, 0, True
        for line in output.splitlines():
            if not table:
                table = line.split() == ['VOLUME', 'NAME', 'LINKS', 'SIZE']
                continue
            if not line.strip():
                break
            columns = line.split(maxsplit=2)
            if len(columns) == 3 and columns[1].isdigit():
                name, links, value = columns
                amount = byte_size(value)
                if name in identities:
                    sizes[identities[name]] = amount
                if amount is not None:
                    total += amount
                    unused += amount if int(links) == 0 else 0
                else:
                    complete = False
        if not table:
            raise ValueError('Docker did not return a volume size table')
        return sizes, {'size': total if complete else None, 'reclaimable': unused if complete else None}

    def volumes_measuring(self, source):
        return (source.name, 'volumes') in self.disk_tasks

    def invalidate_disk(self, source, volume):
        name = source.name
        self.disk_generation[name] = self.disk_generation.get(name, 0) + 1
        for kind in ('volumes', 'usage'):
            self.disk_until.pop((name, kind), None)
        self.disk_cache.pop((name, 'usage'), None)
        if details := self.disk_cache.get((name, 'volumes')):
            self.disk_cache[name, 'volumes'] = ({k: v for k, v in details[0].items() if k[0] != volume},
                                               {'size': None, 'reclaimable': None})

    async def resources(self, source, kind, *, sizes=True):
        resource = RESOURCES[kind]
        listed, inventory = await asyncio.gather(
            self.rows(source, resource, 'ls', '--no-trunc', '--format', JSON_ROWS) if kind != 'volumes' else
            self.rows(source, resource, 'ls', '--format', JSON_ROWS), self.inventory(source))
        if kind == 'images':
            images = {}
            for row in listed:
                image_id = row['ID']
                if not IMAGE_ID.fullmatch(image_id):
                    continue
                entry = images.setdefault(image_id, dict(id=image_id, tags=[], size=byte_size(row['Size']),
                                                        created=timestamp(row.get('CreatedAt')), used_by=[]))
                if row['Repository'] != '<none>' and row['Tag'] != '<none>':
                    entry['tags'].append(row['Repository'] + ':' + row['Tag'])
            for row, item in inventory:
                if item['Image'] in images:
                    images[item['Image']]['used_by'].append(row['name'])
            return list(images.values())
        key = 'Name' if kind == 'volumes' else 'ID'
        ids = [row[key] for row in listed if (OBJECT_NAME if kind == 'volumes' else CONTAINER_ID).fullmatch(row[key])]
        items = await self.inspect(source, resource, ids)
        identities, volume_sizes = {}, {}
        if kind == 'volumes' and sizes:
            identities = {item['Name']: (item['Name'], item.get('CreatedAt'), item.get('Driver')) for item in items}
            if identities:
                self.measure_disk(source, 'volumes', identities)
            volume_sizes = self.disk_cache.get((source.name, 'volumes'), ({}, None))[0]
        result = []
        for item in items:
            name = item['Name']
            if kind == 'volumes':
                used = [row['name'] for row, container in inventory if any(
                    mount.get('Type') == 'volume' and mount.get('Name') == name
                    for mount in container.get('Mounts') or [])]
            else:
                used = [row['name'] for row, container in inventory if name in
                        ((container.get('NetworkSettings') or {}).get('Networks') or {})]
                used = sorted(set(used) | {c['Name'] for c in (item.get('Containers') or {}).values()})
            result.append(dict(id=item.get('Id', name), name=name, driver=item.get('Driver'),
                               size=volume_sizes.get(identities.get(name)),
                               created=timestamp(item.get('CreatedAt') or item.get('Created')),
                               used_by=sorted(used)))
        return result

    async def remove_resource(self, source, kind, target, data):
        fields(data, 'confirm')
        confirmation(data.get('confirm'), target)
        key = 'name' if kind == 'volumes' else 'id'
        with self.services.changing(f'docker:{source.name}:{kind}:{target}'):
            item = next((r for r in await self.resources(source, kind, sizes=False) if r[key] == target), None)
            if item is None:
                raise missing('This Docker resource does not exist')
            if item['used_by']:
                raise ApiError(409, 'in_use', 'A container uses this resource')
            options = ('--no-prune',) if kind == 'images' else ()
            targets = (item['id'],)
            if kind == 'images' and len(tags := sorted(set(item['tags']))) > 1:
                targets = [validation(tag, IMAGE, 'image tag') for tag in tags]
                current = await self.read(source, 'image', 'inspect', '--format', '{{.Id}}', '--', *targets)
                if current.splitlines() != [item['id']] * len(targets):
                    raise ApiError(409, 'changed', 'The image tags changed. Refresh the list.')
            code, output = await self.run(source, RESOURCES[kind], 'rm', *options, '--', *targets)
            if code:
                if re.search(r'in use|is using|active endpoints|is being used', output, re.IGNORECASE):
                    raise ApiError(409, 'in_use', 'A container uses this resource')
                raise ApiError(502, 'action_failed', 'The Docker resource could not be deleted')
            if kind == 'volumes':
                self.invalidate_disk(source, target)

    def no_socket(self, path):
        config = self.services.config
        sockets = [Path(unquote(source.host.removeprefix('unix://'))) for source in config.docker]
        sockets.extend((Path('/var/run/docker.sock'), Path('/run/docker.sock')))
        if hasattr(os, 'getuid'):
            sockets.append(Path('/run/user') / str(os.getuid()) / 'docker.sock')
        if runtime := os.environ.get('XDG_RUNTIME_DIR'):
            sockets.append(Path(runtime) / 'docker.sock')
        protected = [config.data_dir, *sockets]
        for socket in sockets:
            try:
                info = socket.stat()
            except FileNotFoundError:
                continue
            if stat.S_ISSOCK(info.st_mode) and info.st_nlink > 1:
                raise ApiError(403, 'denied', 'A Docker socket has hard links and cannot be excluded from this mount')
        for item in protected:
            for candidate in (item, item.resolve()):
                if candidate.is_relative_to(path):
                    raise ApiError(403, 'denied', 'This folder contains a Docker socket or private Core data')
                if os.name == 'posix':
                    for parent in candidate.parents:
                        try:
                            if path.samefile(parent):
                                raise ApiError(403, 'denied', 'This folder contains a Docker socket or private Core data')
                        except FileNotFoundError:
                            continue

    def bind_source(self, raw):
        path = self.files.resolve(raw, reveal=True)
        if not path.is_dir():
            raise bad('A bind source must be a folder')
        self.no_socket(path)
        return str(path)

    def create(self, source, data, device):
        fields(data, 'image name command env ports volumes restart network')
        image = validation(data.get('image'), IMAGE, 'image')
        name = validation(data.get('name'), OBJECT_NAME, 'container name')
        restart = data.get('restart', 'unless-stopped')
        if restart not in RESTART:
            raise bad('Invalid restart policy')
        command, env = data.get('command', []), data.get('env', {})
        if not isinstance(command, list) or any(not isinstance(arg, str) or '\0' in arg for arg in command):
            raise bad('command must be an array of strings')
        if not isinstance(env, dict):
            raise bad('env must be an object')
        for key, value in env.items():
            validation(key, ENV_NAME, 'environment name')
            if not isinstance(value, str) or any(char in value for char in '\0\r\n'):
                raise bad('Environment values must be single-line strings')
        try:
            ''.join(command + list(env.values())).encode()
        except UnicodeError:
            raise bad('Command and environment must be valid UTF-8') from None

        args = ['create', '--name', name, '--restart', restart]
        ports, volumes = data.get('ports', []), data.get('volumes', [])
        if not isinstance(ports, list) or not isinstance(volumes, list):
            raise bad('ports and volumes must be arrays')
        for port in ports:
            fields(port, 'host container protocol public')
            host, container = port.get('host'), port.get('container')
            protocol, public = port.get('protocol', 'tcp'), port.get('public', False)
            if (any(type(n) is not int or not 1 <= n <= 65535 for n in (host, container))
                    or protocol not in ('tcp', 'udp', 'sctp') or type(public) is not bool):
                raise bad('Invalid port mapping')
            address = '' if public else '127.0.0.1:'
            args += ['--publish', f'{address}{host}:{container}/{protocol}']
        mounts = []
        for volume in volumes:
            fields(volume, 'source target read_only')
            raw, target = volume.get('source'), volume.get('target')
            readonly = volume.get('read_only', False)
            if (not isinstance(raw, str) or not raw or not isinstance(target, str) or not target.startswith('/')
                    or '..' in PurePosixPath(target).parts or type(readonly) is not bool
                    or any(not char.isprintable() for char in raw + target)):
                raise bad('Invalid volume mapping')
            named = bool(OBJECT_NAME.fullmatch(raw))
            if not named:
                self.bind_source(raw)
            mounts.append((named, raw, target, readonly))
        network = data.get('network')
        if 'network' in data:
            validation(network, OBJECT_NAME, 'network')
            if network == 'host':
                raise bad('Host networking is forbidden')

        async def create_container():
            options = args.copy()
            if network is not None:
                item, = await self.inspect(source, 'network', [network])
                if item['Name'] != network or item['Driver'] == 'host' or not CONTAINER_ID.fullmatch(item['Id']):
                    raise bad('This network cannot be used')
                options += ['--network', item['Id']]
            if any(named for named, _, _, _ in mounts):
                listed = await self.rows(source, 'volume', 'ls', '--format', JSON_ROWS)
                existing = {row['Name'] for row in listed}
                candidates = sorted({raw for named, raw, _, _ in mounts if named and raw in existing})
                for volume in await self.inspect(source, 'volume', candidates):
                    if volume['Driver'] != 'local' or volume.get('Options'):
                        raise ApiError(403, 'denied', 'This volume may refer to a host mount')
                    self.no_socket(Path(volume['Mountpoint']).resolve())
            for named, raw, target, readonly in mounts:
                origin = raw if named else self.bind_source(raw)
                mount = ['type=volume' if named else 'type=bind', 'source=' + origin, 'target=' + target]
                if not named:
                    mount.append('bind-recursive=disabled')
                if readonly:
                    mount.append('readonly')
                line = io.StringIO()
                csv.writer(line, lineterminator='').writerow(mount)
                options += ['--mount', line.getvalue()]
            return await self.create_and_start(source, options, image, command, env)

        async def work(job):
            with self.services.changing(f'docker:{source.name}:{name}'):
                return await create_container()

        return self.submit(source, 'container.create', name, device, work, key=('container', name))

    async def create_and_start(self, source, options, image, command, env):
        redact = redactor(env.values())
        limit = OUTPUT_LIMIT + max((len(value.encode()) for value in env.values()), default=0)
        with tempfile.TemporaryDirectory(dir=self.services.config.data_dir) as private:
            cidfile = Path(private) / 'container.id'
            options += ['--cidfile', str(cidfile)]
            if env:
                with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', newline='\n', delete=False,
                                                 dir=private) as file:
                    file.writelines(f'{key}={value}\n' for key, value in env.items())
                options += ['--env-file', file.name]

            def created_id():
                try:
                    value = cidfile.read_text(encoding='utf-8').strip()
                except FileNotFoundError:
                    return None
                return value if CONTAINER_ID.fullmatch(value) else None

            output, started = '', False
            try:
                code, output = await self.command(source, *options, '--', image, *command, limit=limit)
                if not code:
                    instance = created_id()
                    if instance is None:
                        raise ApiError(502, 'docker_failed', 'Docker did not record the new container ID')
                    code, output = await self.command(source, 'start', '--', instance, limit=limit)
                    started = code == 0
            finally:
                if not started and (instance := created_id()):
                    try:
                        removed, cleanup = await self.command(source, 'rm', '--', instance, timeout=10, limit=limit)
                        if removed:
                            output += '\n' + cleanup
                    except ApiError as error:
                        output += '\n' + error.message
            return code, redact(output)

    async def command(self, source, *args, timeout=300, limit=OUTPUT_LIMIT, **options):
        return await self.run(source, *args, timeout=timeout, limit=limit, tail=True, group=True, **options)

    def job(self, job_id, output):
        return self.jobs.job(job_id, output, docker=True)

    def claim(self, source, key, job_id):
        self.jobs.claim(source.name, key, job_id, docker=True)

    def submit(self, source, kind, target, device, work, *, key, timeout=300, file_target=None):
        async def run(job):
            try:
                return await work(job)
            finally:
                self.services.invalidate(source.name)

        return self.jobs.submit(source.name, kind, target, device, run, key=key, timeout=timeout,
                                docker=True, file_target=file_target)

    async def close(self):
        self.disk_closing = True
        scans = (*self.disk_tasks.values(), *self.inventory_reads.values())
        for scan in scans:
            scan.cancel()
        await asyncio.gather(self.jobs.close(), *scans, return_exceptions=True)
