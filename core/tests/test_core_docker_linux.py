"""Opt-in tests against a Linux Docker daemon with the fixture image already loaded."""
import asyncio
import json
import os
import secrets
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

from pitocore.config import Config
from pitocore.docker import Docker
from pitocore.docker_compose import Compose
from pitocore.files import Files
from pitocore.process import run
from pitocore.services import Services
from pitocore.state import State

HOST = os.environ.get('PITOCORE_DOCKER_HOST')
IMAGE = os.environ.get('PITOCORE_DOCKER_IMAGE', 'busybox:latest')


@unittest.skipUnless(sys.platform == 'linux' and HOST, 'requires Linux and PITOCORE_DOCKER_HOST')
class LinuxDockerTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.suffix = secrets.token_hex(8)
        self.label = 'pitocore.test=' + self.suffix
        self.name = 'pitocore-test-' + self.suffix
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.config = Config.parse(dict(roots=[str(self.root)], data_dir=str(self.root / 'private'),
                                        docker=[dict(name='local', host=HOST, manage=True)]))
        self.source, = self.config.docker
        self.state = State(self.config.data_dir)
        self.addCleanup(self.state.close)
        self.create_options = ()
        self.docker = Docker(Services(self.config, self.runner), Files(self.config), self, self.state)
        self.device = {'id': None, 'name': 'Docker fixture'}
        await self.cli('image', 'inspect', '--', IMAGE)
        self.addAsyncCleanup(self.remove_fixtures)
        self.addAsyncCleanup(self.docker.close)

    def publish(self, kind, data):
        pass

    async def runner(self, *args, **options):
        if args[3] == 'create':
            args = (*args[:4], '--pull=never', '--label', self.label, *self.create_options, *args[4:])
        return await run(*args, **options)

    async def cli(self, *args):
        code, output = await run('docker', '--host', self.source.host, *args, timeout=90)
        self.assertEqual(code, 0, output)
        return output

    async def remove_fixtures(self):
        for kind, fmt, flags in (('container', '{{.ID}}', ('--all', '--no-trunc')),
                                 ('network', '{{.ID}}', ('--no-trunc',)), ('volume', '{{.Name}}', ())):
            targets = (await self.cli(kind, 'ls', *flags, '--filter', 'label=' + self.label, '--format', fmt)).splitlines()
            if targets:
                await self.cli(kind, 'rm', *(['--force'] if kind == 'container' else []), '--', *targets)
        images = await self.cli('image', 'ls', '--no-trunc', '--filter', 'label=' + self.label, '--format', '{{json .}}')
        references = []
        for row in map(json.loads, images.splitlines()):
            references.append(row['ID'] if row['Tag'] == '<none>' else row['Repository'] + ':' + row['Tag'])
        if references:
            await self.cli('image', 'rm', '--no-prune', '--', *references)

    async def finish(self, job):
        async with asyncio.timeout(90):
            while True:
                row = self.docker.job(job['id'], True)
                if row['state'] != 'running':
                    return row
                await asyncio.sleep(0.1)

    async def test_compose_labels_warning_and_down_preserve_volumes(self):
        compose = Compose(self.docker)
        folder = self.root / 'project'
        folder.mkdir()
        files = [folder / f'compose-{index}.yaml' for index in range(5)]
        labels = {'pitocore.test': self.suffix}
        model = {'services': {'app': {'image': IMAGE, 'pull_policy': 'never',
                                     'command': ['sleep', '300'], 'labels': labels, 'volumes': ['data:/data']}},
                 'networks': {'default': {'labels': labels}}, 'volumes': {'data': {'labels': labels}}}
        files[0].write_text(json.dumps(model), encoding='utf-8')
        for index, file in enumerate(files[1:], 1):
            file.write_text(json.dumps({'services': {'app': {'environment': {'FIXTURE_ORDER': str(index)}}}}),
                            encoding='utf-8')
        env = folder / 'fixture.env'
        env.write_text('FIXTURE_INTEGRATION=synthetic\n', encoding='utf-8')
        args = ['compose', '--project-name', self.name, '--project-directory', str(folder), '--env-file', str(env)]
        for file in files:
            args.extend(('--file', str(file)))
        await self.cli(*args, 'up', '--detach')
        overview = await compose.overview()
        project = next(row for row in overview['projects'] if row['name'] == self.name)
        self.assertTrue(project['can_up'])
        self.assertEqual(project['files'], list(map(str, files)))
        self.assertEqual(project['containers'], 1)
        members = compose.projects(await self.docker.inventory(self.source))[self.name]
        self.assertTrue(all(labels.get('pitocore.test') == self.suffix for _, _, labels in members))
        _, inputs = compose.inputs(members)
        self.assertEqual(inputs[2], [env])
        detail = await self.docker.detail(members[0][0]['id'])
        self.assertIn('FIXTURE_ORDER', detail['env_names'])
        await self.docker.stats()
        self.assertIn('build_cache', await self.docker.usage(self.source))
        for kind, name in (('volumes', self.name + '_data'), ('networks', self.name + '_default')):
            row = next(row for row in await self.docker.resources(self.source, kind) if row['name'] == name)
            self.assertIn(detail['name'], row['used_by'])
        files[-1].write_text(json.dumps({'services': {'app': {'environment': {
            'FIXTURE_ORDER': '${PITOCORE_TEST_UNSET_' + self.suffix + '}'}}}}), encoding='utf-8')
        failed = await self.finish(compose.submit(self.source, self.name, 'up', {}, self.device))
        self.assertEqual(failed['state'], 'failed')
        self.assertIn('variable is not set', failed['output'])
        files[-1].unlink()
        finished = await self.finish(compose.submit(self.source, self.name, 'down', {'confirm': self.name}, self.device))
        self.assertEqual(finished['state'], 'done', finished['output'])
        volumes = await self.cli('volume', 'ls', '--filter', 'label=' + self.label, '--format', '{{.Name}}')
        self.assertIn(self.name + '_data', volumes.splitlines())

    async def test_default_env_is_preserved_and_label_only_actions_work_without_files(self):
        compose = Compose(self.docker)
        variable = 'PITOCORE_TEST_WHO_' + self.suffix
        labels = {'pitocore.test': self.suffix}
        folder = self.root / 'project'
        folder.mkdir()
        file = folder / 'compose.yaml'
        file.write_text(json.dumps({
            'services': {'app': {'image': IMAGE, 'pull_policy': 'never', 'command': ['sleep', '300'], 'labels': labels,
                                 'environment': {'WHO': '${' + variable + ':-fallback}'}}},
            'networks': {'default': {'labels': labels}},
        }), encoding='utf-8')
        env = folder / '.env'
        env.write_text(variable + '=fixture-default-env\n', encoding='utf-8')

        async def member():
            (_, item, metadata), = compose.projects(await self.docker.inventory(self.source))[self.name]
            self.assertEqual(metadata['pitocore.test'], self.suffix)
            value = next(value for value in item['Config']['Env'] if value.startswith('WHO='))
            self.assertEqual(value, 'WHO=fixture-default-env')
            self.assertFalse(metadata.get('com.docker.compose.project.environment_file'))
            return item

        created = await self.finish(compose.create(self.source, {'file': str(file), 'name': self.name}, self.device))
        self.assertEqual(created['state'], 'done', created['output'])
        before = await member()
        updated = await self.finish(compose.submit(self.source, self.name, 'up', {}, self.device))
        self.assertEqual(updated['state'], 'done', updated['output'])
        self.assertEqual((await member())['Id'], before['Id'])
        file.unlink()
        env.unlink()
        for action, running in (('stop', False), ('start', True), ('restart', True)):
            job = await self.finish(compose.submit(self.source, self.name, action, {}, self.device))
            self.assertEqual(job['state'], 'done', job['output'])
            self.assertEqual((await member())['State']['Running'], running)
        job = await self.finish(compose.submit(self.source, self.name, 'down', {'confirm': self.name}, self.device))
        self.assertEqual(job['state'], 'done', job['output'])
        self.assertFalse((await self.cli('container', 'ls', '-aq', '--filter', 'label=' + self.label)).strip())

    async def test_delete_image_with_two_tags(self):
        archive = self.root / 'fixture.tar'
        with tarfile.open(archive, 'w'):
            pass
        first, second = self.name + ':one', self.name + ':two'
        await self.cli('image', 'import', '--change', 'LABEL ' + self.label, '--', str(archive), first)
        await self.cli('image', 'tag', '--', first, second)
        resources = await self.docker.resources(self.source, 'images')
        image = next(row for row in resources if first in row['tags'])
        self.assertCountEqual(image['tags'], [first, second])
        await self.docker.remove_resource(self.source, 'images', image['id'], {'confirm': image['id']})
        self.assertFalse((await self.cli('image', 'ls', '-q', '--filter', 'label=' + self.label)).strip())

    async def test_failed_start_removes_only_the_new_container(self):
        blocker = (await self.cli('run', '--pull=never', '--detach', '--label', self.label, '--name',
                                  self.name + '-blocker', '--publish', '127.0.0.1::80',
                                  '--', IMAGE, 'sleep', '300')).strip()
        item, = await self.docker.inspect(self.source, 'container', [blocker])
        port = int(item['NetworkSettings']['Ports']['80/tcp'][0]['HostPort'])
        volume = self.name + '-data'
        await self.cli('volume', 'create', '--label', self.label, '--', volume)
        self.create_options = ('--mount', f'type=volume,source={volume},target=/data')
        failed = await self.finish(self.docker.create(self.source, dict(
            name=self.name + '-fail', image=IMAGE, command=['sleep', '300'], env={'FIXTURE_VALUE': 'fixture-env-value'},
            ports=[dict(host=port, container=80)]), self.device))
        self.assertEqual(failed['state'], 'failed')
        self.assertRegex(failed['output'].lower(), r'port is already allocated|address already in use')
        self.assertNotIn('fixture-env-value', failed['output'])
        remaining = await self.cli('container', 'ls', '-a', '--no-trunc', '--filter', 'label=' + self.label,
                                   '--format', '{{.ID}}')
        self.assertEqual(remaining.splitlines(), [blocker])
        remaining = await self.cli('volume', 'ls', '-q', '--filter', 'label=' + self.label)
        self.assertEqual(remaining.splitlines(), [volume])
