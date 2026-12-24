"""Update one Compose service, retaining an image for a checked rollback."""
import asyncio
import hashlib
import json
import re
import time
from contextlib import nullcontext

from .docker import COMPOSE, IMAGE_ID, JSON_ROWS, OBJECT_NAME, confirmation, fields, validation
from .docker_compose import PROJECT
from .errors import ApiError, bad
from .files import disk_work
from .image_updates import DAY, database_kind, digest_for, image_reference
from .services import CONTAINER_ID

REPOSITORY_COMPONENT = re.compile(r'[a-z0-9]+(?:[._-][a-z0-9]+)*')
RECOVERY_GRACE = 180


def start_period(item):
    return max(0, (item['Config'].get('Healthcheck') or {}).get('StartPeriod') or 0) / 1_000_000_000


def compose_member(compose, row, item, projects):
    labels = compose.docker.labels(item)
    project, service = labels.get(COMPOSE + 'project', ''), labels.get(COMPOSE + 'service', '')
    members = projects.get(project)
    if (not members or not PROJECT.fullmatch(project) or not OBJECT_NAME.fullmatch(service)
            or labels.get(COMPOSE + 'oneoff', '').lower() == 'true'):
        raise ApiError(409, 'not_compose', 'Update this container using its original deployment method')
    if sum(labels.get(COMPOSE + 'service') == service and labels.get(COMPOSE + 'oneoff', '').lower() != 'true'
           for _, _, labels in members) != 1:
        raise ApiError(409, 'replicas', 'Services with multiple replicas cannot be updated here')
    _, inputs = compose.inputs(members)
    if inputs is None:
        raise ApiError(409, 'not_compose', 'The Compose files cannot be used by this Core')
    return project, service, inputs


class DockerUpdate:
    def __init__(self, docker, compose, state, alerts, backups, clock=time.time,
                 monotonic=time.monotonic, sleep=asyncio.sleep, hold=lambda *_: nullcontext()):
        self.hold = hold
        self.docker, self.compose, self.state, self.alerts, self.backups = docker, compose, state, alerts, backups
        self.clock, self.monotonic, self.sleep = clock, monotonic, sleep
        self.recover_after = monotonic() + RECOVERY_GRACE
        self.changed = asyncio.Event()
        state.run('CREATE TABLE IF NOT EXISTS image_update_pending (target TEXT PRIMARY KEY, record TEXT NOT NULL)')
        state.run('''CREATE TABLE IF NOT EXISTS image_rollbacks (
            source TEXT NOT NULL, target TEXT NOT NULL, tag TEXT NOT NULL, image TEXT NOT NULL, created REAL NOT NULL,
            PRIMARY KEY(source,tag))''')

    async def remember(self, target, record):
        await disk_work(self.state.run, 'INSERT OR REPLACE INTO image_update_pending VALUES (?,?)',
                        target, json.dumps(record))

    async def forget(self, target):
        await disk_work(self.state.run, 'DELETE FROM image_update_pending WHERE target=?', target)
        self.changed.set()

    async def member(self, source, name, instance):
        await self.docker.services.checked_instance(source, name, instance)
        inventory = await self.docker.inventory(source)
        target = next(((row, item) for row, item in inventory if row['name'] == name and item['Id'] == instance), None)
        if target is None:
            raise ApiError(409, 'changed', 'The container changed. Refresh the list.')
        row, item = target
        member = await disk_work(compose_member, self.compose, row, item, self.compose.projects(inventory))
        return row, item, member

    async def model(self, source, project, service, inputs, reference):
        await self.compose.checked(source, project, inputs)
        code, output = await self.compose.cli(source, project, inputs, 'config', '--format', 'json')
        if not code:
            try:
                service_row = json.loads(output)['services'][service]
                replicas = (service_row.get('scale', 1), (service_row.get('deploy') or {}).get('replicas', 1))
                if any(count != 1 for count in replicas):
                    raise ApiError(409, 'replicas', 'Services with multiple replicas cannot be updated here')
                if image_reference(service_row.get('image', '')) == reference:
                    return
            except (KeyError, ValueError, TypeError, AttributeError):
                pass
        raise ApiError(409, 'compose_image_changed', 'The Compose service no longer uses this image tag')

    async def submit(self, target, data, device):
        fields(data, 'instance confirm without_backup')
        source, name = self.docker.container(target, write=True)
        instance = validation(data.get('instance'), CONTAINER_ID, 'instance')
        if type(data.get('without_backup', False)) is not bool:
            raise bad('without_backup must be a boolean')
        if target in self.docker.services.config.protected:
            confirmation(data.get('confirm'), name)
        if await disk_work(self.state.one, 'SELECT 1 FROM image_update_pending WHERE target=?', target):
            raise ApiError(409, 'update_pending', 'The Core is still checking an interrupted update')
        _, item, (project, _, _) = await self.member(source, name, instance)
        await disk_work(self.check_backup, target, item, data)

        async def work(job):
            with self.docker.services.changing(target):
                async with self.hold(source.name, [instance]):
                    return await self.update(job, source, name, instance, data, project)

        return self.docker.submit(source, 'container.image_update', target, device, work,
                                  key=('project', project), timeout=None)

    def check_backup(self, target, item, data):
        if database_kind(item) and not data.get('without_backup'):
            last = self.backups.last_backup(target, item['Id'])
            if last is None or not 0 <= self.clock() - last < DAY:
                raise ApiError(409, 'backup_recommended', 'This database has no finished backup from the last 24 hours')

    async def image_id(self, source, reference):
        try:
            rows = await self.docker.inspect(source, 'image', [reference])
            return rows[0]['Id'] if len(rows) == 1 and IMAGE_ID.fullmatch(rows[0]['Id']) else None
        except ApiError:
            return None

    async def update(self, job, source, name, instance, data, project):
        target = job['target']
        _, item, (actual_project, service, inputs) = await self.member(source, name, instance)
        if actual_project != project:
            raise ApiError(409, 'changed', 'The Compose project changed. Refresh the list.')
        await disk_work(self.check_backup, target, item, data)
        original = item['Config']['Image']
        reference = image_reference(original)
        old = validation(item['Image'], IMAGE_ID, 'local image ID')
        if reference is None:
            raise ApiError(409, 'digest_pinned', 'This container does not use an updatable image tag')
        images = await self.docker.inspect(source, 'image', [old])
        if len(images) != 1 or not digest_for(reference, images[0]):
            raise ApiError(409, 'no_repo_digest', 'This image has no recorded registry digest')
        self.docker.jobs.progress(job, 'Validating Compose')
        await self.model(source, project, service, inputs, reference)
        await self.docker.services.checked_instance(source, name, instance)
        label = name if REPOSITORY_COMPONENT.fullmatch(name) else (
            re.sub('[^a-z0-9]+', '-', name.lower()).strip('-') + '--' + hashlib.sha256(name.encode()).hexdigest()[:12])
        tag = f"pitocore-rollback/{label}:{int(self.clock())}-{job['id'][:8]}"
        startup = start_period(item)
        record = dict(old=old, new=None, name=name, project=project, service=service, phase='pull', start_period=startup)
        await self.remember(target, record)
        await disk_work(self.state.run, 'INSERT INTO image_rollbacks VALUES (?,?,?,?,?)',
                        source.name, target, tag, old, self.clock())
        self.docker.jobs.progress(job, 'Saving rollback image')
        tagged = False
        try:
            await self.tag(source, old, tag)
            tagged = True
            await self.clean_tags(source, target, keep=tag)
            self.docker.jobs.progress(job, 'Pulling the service image')
            code, _ = await self.compose.cli(source, project, inputs, 'pull', '--policy', 'always', '--', service,
                                             tail=True)
            if code:
                raise ApiError(502, 'pull_failed', 'The service image could not be pulled')
            new = await self.image_id(source, reference)
            if not new:
                raise ApiError(502, 'pull_failed', 'The pulled image could not be identified')
            if new == old:
                await self.forget(target)
                await self.alerts.clear('image_update_failed', target)
                return 0, 'The image is unchanged. The container was not recreated.'
            await self.model(source, project, service, inputs, reference)
            await self.docker.services.checked_instance(source, name, instance)
        except ApiError:
            if not tagged:
                await disk_work(self.state.run, 'DELETE FROM image_rollbacks WHERE source=? AND tag=?', source.name, tag)
            await self.forget(target)
            raise
        record.update(new=new, phase='replace')
        await self.remember(target, record)
        failure = 'Compose could not recreate the service.'
        try:
            self.docker.jobs.progress(job, 'Recreating the service')
            await self.recreate(source, project, service, inputs)
            self.docker.jobs.progress(job, 'Checking the new container')
            healthy, failure, _ = await self.healthy(source, record, new, previous=instance)
            if healthy:
                await self.forget(target)
                await self.alerts.clear('image_update_failed', target)
                return 0, failure
        except ApiError:
            pass
        self.docker.jobs.progress(job, failure)
        record['phase'] = 'rollback'
        await self.remember(target, record)
        self.docker.jobs.progress(job, 'Restoring the previous image')
        restored, explanation = False, ''
        try:
            await self.model(source, project, service, inputs, reference)
            if await self.image_id(source, reference) != new:
                raise ApiError(409, 'changed', 'The image tag changed during the update')
            await self.tag(source, old, reference)
            await self.recreate(source, project, service, inputs)
            self.docker.jobs.progress(job, 'Checking the previous container')
            restored, explanation, _ = await self.healthy(source, record, old)
        except ApiError:
            pass
        message = 'The previous image is running again' if restored else 'The previous image could not be restored'
        await self.alerts.set('image_update_failed', target, 'error', message, {'rolled_back': bool(restored)})
        await self.forget(target)
        return 1, f'{message}.\n{explanation}'.rstrip()

    async def tag(self, source, image, reference):
        code, _ = await self.docker.command(source, 'image', 'tag', '--', image, reference)
        if code:
            raise ApiError(502, 'tag_failed', 'Docker could not tag the image')

    async def recreate(self, source, project, service, inputs):
        code, _ = await self.compose.cli(source, project, inputs, 'up', '--detach', '--no-deps', '--no-build',
                                         '--pull', 'never', '--force-recreate', '--', service, tail=True,
                                         timeout=1800)
        if code:
            raise ApiError(502, 'recreate_failed', 'Compose could not recreate the service')

    async def observed(self, source, record, timeout):
        name = record['name']
        code, output = await self.docker.run(source, 'inspect', '--type', 'container', '--format', JSON_ROWS,
                                             '--', name, timeout=timeout)
        if code:
            if output.strip().lower() in (f'error: no such object: {name}'.lower(),
                                         f'error: no such container: {name}'.lower(),
                                         f'error response from daemon: no such container: {name}'.lower(),
                                         'no such container'):
                return None
            raise ApiError(502, 'docker_failed', 'Docker could not report the container state')
        try:
            item = json.loads(output)
            if (not CONTAINER_ID.fullmatch(item['Id']) or not isinstance(item['State']['Running'], bool)
                    or not isinstance(item['Name'], str) or not isinstance(item['Image'], str)
                    or not isinstance(item['Config'], dict)):
                raise ValueError
            labels = self.docker.labels(item)
            if not isinstance(labels, dict):
                raise ValueError
        except (KeyError, TypeError, ValueError):
            raise ApiError(502, 'docker_failed', 'Docker could not report the container state') from None
        if (item['Name'] != '/' + name
                or labels.get(COMPOSE + 'project') != record['project']
                or labels.get(COMPOSE + 'service') != record['service']):
            return None
        return item

    async def healthy(self, source, record, image=None, previous=None):
        expected = (image,) if image else (record['old'], record['new'])
        began, instance = self.monotonic(), None
        end = began + record.get('start_period', 0) + 180
        while True:
            # Reserve a bounded final read to verify the state at the end of the window.
            timeout = min(20, max(1, end - self.monotonic()))
            try:
                async with asyncio.timeout(timeout):
                    item = await self.observed(source, record, timeout)
            except (ApiError, TimeoutError, OSError):
                if self.monotonic() >= end:
                    return False, 'Docker did not answer before the health deadline.', image
            else:
                if not item or item['Image'] not in expected or item['Id'] == previous:
                    return False, 'Docker reported that the expected container was missing or changed.', image
                state = item['State']
                if not state['Running']:
                    return False, 'Docker reported that the container had stopped.', item['Image']
                if instance is None:
                    instance, image = item['Id'], item['Image']
                    health = item['Config'].get('Healthcheck') or {}
                    checker = bool(health.get('Test') and health['Test'][0] != 'NONE')
                    end = began + start_period(item) + 180 if checker else self.monotonic() + 30
                    started = state.get('StartedAt')
                if item['Id'] != instance or item['Image'] != image:
                    return False, 'Docker reported that the expected container was missing or changed.', image
                if checker and (state.get('Health') or {}).get('Status') == 'healthy':
                    return True, 'The container passed its health check.', image
                if not checker and (item.get('RestartCount', 0) or started != state.get('StartedAt')):
                    return False, 'Docker reported that the container had restarted.', image
                if self.monotonic() >= end:
                    if checker:
                        return False, 'Docker reported no passing health check by the deadline.', image
                    return True, 'The container ran for 30 seconds without restarting.', image
            await self.sleep(min(2, max(0, end - self.monotonic())))

    async def clean_tags(self, source, target=None, keep=None):
        rows = await disk_work(self.state.all,
                               'SELECT * FROM image_rollbacks WHERE source=? ORDER BY created DESC, rowid DESC',
                               source.name)
        newest = set()
        for row in rows:
            if target and row['target'] != target:
                continue
            if target is None and row['target'] in self.docker.services.busy:
                continue
            first = row['target'] not in newest
            newest.add(row['target'])
            if row['tag'] == keep or keep is None and first and row['created'] > self.clock() - 14 * DAY:
                continue
            try:
                # Inspect failure is also possible while the daemon is offline. Keep the record for a retry.
                code, output = await self.docker.command(source, 'image', 'inspect', '--format', '{{.Id}}',
                                                         '--', row['tag'])
                absent = code and 'no such image' in output.lower()
                if not code and output.strip() == row['image']:
                    code, _ = await self.docker.command(source, 'image', 'rm', '--no-prune', '--', row['tag'])
                if not code or absent:
                    await disk_work(self.state.run, 'DELETE FROM image_rollbacks WHERE source=? AND tag=?',
                                    source.name, row['tag'])
            except ApiError:
                pass

    async def recover(self):
        pending = await disk_work(self.state.all, 'SELECT * FROM image_update_pending')
        if pending and (delay := self.recover_after - self.monotonic()) > 0:
            await self.sleep(delay)
            pending = await disk_work(self.state.all, 'SELECT * FROM image_update_pending')
        for row in pending:
            target, record = row['target'], json.loads(row['record'])
            if target in self.docker.services.busy:
                continue
            try:
                source, _ = self.docker.container(target)
                if not source.manage:
                    continue
                with self.docker.services.changing(target):
                    # Only observe the interrupted operation. Never pull or recreate here.
                    health, reason, image = await self.healthy(source, record)
                    if health and image == record['new'] and record['phase'] == 'replace':
                        message, result = 'The new image is running after an interrupted update', 'ok'
                    elif health and image == record['old']:
                        message, result = 'The previous image is running after an interrupted update', 'interrupted'
                    else:
                        message, result = 'An interrupted update left the container unavailable or unverified', 'interrupted'
                    await disk_work(self.state.audit, None, 'docker.container.image_update.recover', target, result)
                    await self.alerts.set('image_update_failed', target, 'info' if result == 'ok' else 'error',
                                          message if health else f'{message}. {reason}',
                                          {'interrupted': True, 'recovered': health})
                    await self.forget(target)
            except ApiError:
                continue

    async def maintain(self):
        while True:
            self.changed.clear()
            await self.recover()
            for source in self.docker.services.sources.values():
                if source.manage:
                    await self.clean_tags(source)
            rows = await disk_work(self.state.one, 'SELECT min(created) FROM image_rollbacks')
            if rows[0] is None and not await disk_work(self.state.one, 'SELECT 1 FROM image_update_pending'):
                await self.changed.wait()
            else:
                remaining = rows[0] + 14 * DAY - self.clock() if rows[0] is not None else 300
                try:
                    await asyncio.wait_for(self.changed.wait(), max(60, min(3600, remaining)))
                except TimeoutError:
                    pass
