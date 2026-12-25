import json
import os
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

from pitocore import apps
from pitocore.docker import Docker
from pitocore.docker_compose import Compose
from pitocore.errors import ApiError
from pitocore.files import Files
from pitocore.services import Services
from test_core_auth import CoreTest


class Apps(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.source = SimpleNamespace(name='local', manage=True)
        self.docker = Docker(Mock(config=self.config, sources={'local': self.source}), Files(self.config), None, None,
                             jobs=Mock())
        self.docker.inventory = AsyncMock(return_value=[])
        self.docker.services.source_results = Services.source_results
        self.docker.submit = lambda source, kind, target, device, work, **kw: work
        self.compose = Compose(self.docker)
        self.compose.cli = AsyncMock(return_value=(0, 'never show this'))
        self.port = self.enterContext(patch('pitocore.apps.available'))
        self.answers = self.enterContext(patch('pitocore.apps.answers', return_value=True))
        self.media = self.root / 'media'
        self.media.mkdir()

    def install(self, key, **values):
        data = dict(source='local', name=key, folder=str(self.root / key))
        if 'media' in apps.CATALOG[key]['fields']:
            data['media'] = str(self.media)
        return apps.install(self.compose, key, data | values, {})

    async def test_catalog_and_secrets(self):
        self.assertEqual(len((await apps.catalog(self.compose, [self.source]))['apps']), 9)
        self.assertEqual((await apps.catalog(self.compose, []))['apps'], [])
        with patch.object(self.compose.docker.files, '_roots', ()), self.assertRaisesRegex(ApiError, 'outside'):
            await apps.catalog(self.compose, [self.source])
        for key, app in apps.CATALOG.items():
            code, result = await self.install(key)({})
            self.assertEqual(code, 0)
            self.assertNotIn('never show', result)
            self.assertIn('--wait', self.compose.cli.call_args.args)
            path = self.root / key
            env = path / '.env'
            if os.name == 'posix':
                self.assertEqual(env.stat().st_mode & 0o777, 0o600)
            yaml = (path / 'compose.yaml').read_text()
            web = next(iter(json.loads(yaml)['services'].values()))
            if app['host']:
                self.assertNotIn('ports', web)
                self.assertEqual(web['network_mode'], 'host')
                self.assertEqual(web.get('privileged', False), key == 'home-assistant')
                if key == 'syncthing':
                    self.assertEqual(web['environment']['STGUIADDRESS'], '')
            else:
                self.assertTrue(web['ports'][0].startswith('127.0.0.1:'))
            if 'media' in app['fields']:
                self.assertIn(':ro', yaml)
            for name in app['secrets']:
                value = dict(line.split('=', 1) for line in env.read_text().splitlines())[name]
                self.assertRegex(value, '^[A-Za-z0-9]{48}$')
                self.assertNotIn(value, yaml + result)

    async def test_preflight_and_cleanup(self):
        with self.assertRaises(ApiError):
            self.install('syncthing', network=True)
        with patch('pitocore.apps.shutil.disk_usage', return_value=SimpleNamespace(free=1)):
            with self.assertRaisesRegex(ApiError, 'free space'):
                await self.install('immich')({})
        self.docker.inventory.return_value = [({}, {'Config': {'Labels': {'com.docker.compose.project': 'immich'}}})]
        with self.assertRaisesRegex(ApiError, 'already has this name'):
            await self.install('immich')({})
        self.docker.inventory.return_value = []
        for field, value in [('port', True), ('folder', 'bad:mount'), ('network', 1),
                             ('timezone', 'UTC\nBAD=x'), ('name', '$bad'), ('media', str(self.root.parent))]:
            with self.assertRaises(ApiError):
                await self.install('jellyfin', **{field: value})({})
        self.answers.return_value = False
        self.assertIn('not answer', (await self.install('navidrome')({}))[1])
        self.port.side_effect = ApiError(409, 'busy', 'Busy')
        with self.assertRaises(ApiError):
            await self.install('immich')({})
        self.assertFalse((self.root / 'immich').exists())
        self.port.side_effect = None
        self.compose.cli.side_effect = [(0, ''), (1, 'private output'), (0, '')]
        with self.assertRaisesRegex(ApiError, 'health'):
            await self.install('immich')({})
        self.assertIn('stop', self.compose.cli.call_args.args)
        self.assertTrue((self.root / 'immich/.env').exists())
        with self.assertRaises(ApiError):
            await self.install('immich')({})
