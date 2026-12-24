"""Read registry metadata without pulling an image."""
import asyncio
import json
import re
import time
from collections import Counter
from datetime import date

from .docker import IMAGE, IMAGE_ID
from .errors import ApiError, bad
from .files import disk_work

DIGEST = re.compile(r'sha256:[0-9a-f]{64}')
DAY = 86400
DATABASES = re.compile(
    r'(?:^|[-_.])(postgres(?:ql)?|postgis|timescaledb|mysql|percona|mariadb|mongo(?:db)?|'
    r'redis|valkey|keydb|cockroach(?:db)?|clickhouse|cassandra|influxdb|elasticsearch|opensearch|'
    r'neo4j|couchdb|etcd|mssql|oracle)(?:$|[-_.])'
)
DB_DUMPS = {'postgres': 'postgresql', 'postgresql': 'postgresql', 'postgis': 'postgresql',
            'timescaledb': 'postgresql', 'mysql': 'mysql', 'mariadb': 'mariadb'}


def image_reference(image):
    """Canonicalize aliases without confusing a registry port with a tag."""
    if not IMAGE.fullmatch(image) or '@' in image or IMAGE_ID.fullmatch(image):
        return None
    name, slash, last = image.rpartition('/')
    last, colon, tag = last.partition(':')
    path = (name + slash + last).split('/')
    first = path[0]
    if len(path) == 1 or not ('.' in first or ':' in first or first == 'localhost'):
        path.insert(0, 'docker.io')
    if path[0] in ('index.docker.io', 'registry-1.docker.io'):
        path[0] = 'docker.io'
    if path[0] == 'docker.io' and len(path) == 2:
        path.insert(1, 'library')
    return '/'.join(path) + ':' + (tag if colon else 'latest')


def database_kind(item):
    image = item['Config']['Image'].split('@', 1)[0].rsplit('/', 1)[-1].split(':', 1)[0].lower()
    if match := DATABASES.search(image):
        kind = match[1]
        return DB_DUMPS.get(kind, {'mongo': 'mongodb', 'cockroach': 'cockroachdb'}.get(kind, kind))
    variables = {entry.partition('=')[0] for entry in item['Config'].get('Env') or []}
    for variable, kind in (('POSTGRES_PASSWORD', 'postgresql'), ('MARIADB_ROOT_PASSWORD', 'mariadb'),
                           ('MYSQL_ROOT_PASSWORD', 'mysql'), ('MONGO_INITDB_ROOT_PASSWORD', 'mongodb')):
        if variable in variables or variable + '_FILE' in variables:
            return kind
    return None


def digest_for(reference, image):
    repository = reference.rsplit(':', 1)[0]
    digests = set()
    for entry in image.get('RepoDigests') or []:
        name, at, digest = entry.partition('@')
        if at and DIGEST.fullmatch(digest):
            normalized = image_reference(name)
            if normalized and normalized.rsplit(':', 1)[0] == repository:
                digests.add(digest)
    return digests


class ImageUpdates:
    def __init__(self, docker, compose, state, alerts, backups, clock=time.time):
        self.docker, self.compose, self.state, self.alerts = docker, compose, state, alerts
        self.backups, self.clock = backups, clock
        self.lock, self.changed = asyncio.Lock(), asyncio.Event()
        self.cache = None
        state.run('CREATE TABLE IF NOT EXISTS image_update_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)')
        state.run('CREATE TABLE IF NOT EXISTS image_registry (image TEXT PRIMARY KEY, result TEXT NOT NULL)')

    def setting(self, key, default=None):
        row = self.state.one('SELECT value FROM image_update_settings WHERE key=?', key)
        return row[0] if row else default

    def save(self, key, value):
        self.state.run('INSERT OR REPLACE INTO image_update_settings VALUES (?,?)', key, str(value))

    async def mode(self, data):
        if set(data) != {'mode'} or data['mode'] not in ('off', 'daily'):
            raise bad('mode must be off or daily')
        await disk_work(self.save, 'mode', data['mode'])
        self.changed.set()

    async def inventory(self):
        async def source_rows(source):
            inventory = await self.docker.inventory(source)
            images = {item['Id']: item for item in await self.docker.inspect(
                source, 'image', sorted({item['Image'] for _, item in inventory
                                         if IMAGE_ID.fullmatch(item.get('Image', ''))}))}
            projects = self.compose.projects(inventory)
            return source, inventory, images, projects

        sources = self.docker.services.sources.values()
        return await self.docker.services.source_results([(source.name, source_rows(source)) for source in sources])

    def update_problem(self, source, row, item, projects):
        from .docker_update import compose_member

        try:
            compose_member(self.compose, row, item, projects)
            return None if source.manage else 'read_only'
        except ApiError as error:
            return error.code

    def rows(self, found, cache):
        result = []
        for source, inventory, images, projects in found.values():
            for row, item in inventory:
                image = item['Config']['Image']
                reference = image_reference(image)
                metadata = images.get(item['Image'])
                current, latest = None, None
                if '@' in image and DIGEST.fullmatch(image.rpartition('@')[2]):
                    state, reason, current = 'pinned', 'digest_pinned', image.rpartition('@')[2]
                elif metadata is None:
                    state, reason = 'unknown', 'image_unavailable'
                elif not reference or not (digests := digest_for(reference, metadata)):
                    state, reason = 'local', 'no_repo_digest'
                else:
                    remote = cache.get(reference) or {}
                    latest = remote.get('digest')
                    alternatives = {entry['digest'] for entry in remote.get('manifests', [])
                                    if entry.get('os') == metadata.get('Os')
                                    and entry.get('arch') == metadata.get('Architecture')
                                    and (not metadata.get('Variant') or entry.get('variant') == metadata['Variant'])}
                    matches = digests & ({latest} | alternatives)
                    current = sorted(matches or digests)[0]
                    if latest:
                        state, reason = ('current' if matches else 'available'), None
                    else:
                        state, reason = 'unknown', remote.get('reason', 'not_checked')
                problem = self.update_problem(source, row, item, projects)
                if state in ('local', 'pinned'):
                    problem = problem or reason
                result.append(dict(id=row['id'], image=image, state=state, reason=reason, current=current,
                                   latest=latest, can_update=problem is None, problem=problem,
                                   database=database_kind(item), last_backup=self.backups.last_backup(row['id'], item['Id'])))
        return result

    async def status(self):
        await self.load()
        found, errors = await self.inventory()
        cache = self.cache
        checked, mode, rows = await disk_work(self.status_rows, found, cache)
        if cache is self.cache:
            await self.reconcile(found, rows)
        return dict(checked=checked, mode=mode, containers=rows, errors=errors)

    def status_rows(self, found, cache):
        return int(self.setting('checked', 0)) or None, self.setting('mode', 'daily'), self.rows(found, cache)

    async def reconcile(self, found, rows):
        counts = Counter(row['id'].split(':', 2)[1] for row in rows if row['state'] == 'available')
        for source in found:
            if counts[source]:
                await self.alerts.set('image_update', source, 'info', 'New container images are available',
                                      {'containers': counts[source]})
            else:
                await self.alerts.clear('image_update', source)

    async def load(self):
        if self.cache is None:
            records = await disk_work(self.state.all, 'SELECT image,result FROM image_registry')
            if self.cache is None:
                self.cache = {row['image']: json.loads(row['result']) for row in records}

    def store_registry(self, results=(), removed=()):
        with self.state.lock, self.state.db as db:
            db.executemany('INSERT OR REPLACE INTO image_registry VALUES (?,?)',
                           ((image, json.dumps(result)) for image, result in results))
            db.executemany('DELETE FROM image_registry WHERE image=?', ((image,) for image in removed))

    async def registry(self, source, reference):
        try:
            code, _ = await self.docker.run(source, 'buildx', 'version')
            if code:
                return {'reason': 'buildx_unavailable'}
        except ApiError:
            return {'reason': 'buildx_unavailable'}
        try:
            code, output = await self.docker.run(source, 'buildx', 'imagetools', 'inspect',
                                                 '--format', '{{json .Manifest}}', reference, group=True)
            if not code:
                descriptor = json.loads(output)
                digest = descriptor.get('digest', '')
                if DIGEST.fullmatch(digest):
                    return dict(digest=digest, manifests=[
                        dict(digest=child['digest'], os=platform.get('os'), arch=platform.get('architecture'),
                             variant=platform.get('variant'))
                        for child in descriptor.get('manifests') or [] if DIGEST.fullmatch(child.get('digest', ''))
                        and (platform := child.get('platform'))])
        except (ApiError, ValueError, TypeError, AttributeError):
            pass
        return {'reason': 'registry_unavailable'}

    async def check(self, job=None, daily=False):
        async with self.lock:
            if daily and await disk_work(self.setting, 'mode', 'daily') != 'daily':
                return 0, ''
            if daily:
                await disk_work(self.save, 'daily', date.fromtimestamp(self.clock()).isoformat())
            await self.load()
            found, errors = await self.inventory()
            images = {}
            for source, inventory, metadata, _ in found.values():
                for _, item in inventory:
                    reference = image_reference(item['Config']['Image'])
                    if reference and item['Image'] in metadata and digest_for(reference, metadata[item['Image']]):
                        images.setdefault(reference, source)
            items = sorted(images.items())
            for index in range(0, len(items), 2):
                if daily and await disk_work(self.setting, 'mode', 'daily') != 'daily':
                    return 0, ''
                chunk = items[index:index + 2]
                checked = await asyncio.gather(*(self.registry(source, image) for image, source in chunk))
                results = {image: result for (image, _), result in zip(chunk, checked)}
                await disk_work(self.store_registry, results.items())
                self.cache = self.cache | results
                if daily and index + 2 < len(items):
                    await asyncio.sleep(min(60, 1200 / len(items)))
            if not errors:
                removed = self.cache.keys() - images.keys()
                if removed:
                    await disk_work(self.store_registry, (), removed)
                    self.cache = {image: self.cache[image] for image in self.cache.keys() - removed}
            await disk_work(self.save, 'checked', int(self.clock()))
            await self.reconcile(found, await disk_work(self.rows, found, self.cache))
            return (1, 'Some Docker sources could not be checked') if errors else (0, 'Image check finished')

    def submit(self, device):
        return self.docker.jobs.submit(None, 'images.check', 'Docker', device, self.check,
                                       key=('images',), timeout=1800, docker=True)

    async def schedule(self):
        if not self.docker.services.sources:
            return
        await asyncio.sleep(60)
        while True:
            self.changed.clear()
            if await disk_work(self.setting, 'mode', 'daily') == 'off':
                await self.changed.wait()
                continue
            if await disk_work(self.setting, 'daily') != date.fromtimestamp(self.clock()).isoformat():
                await self.check(daily=True)
            try:
                await asyncio.wait_for(self.changed.wait(), 300)
            except TimeoutError:
                pass
