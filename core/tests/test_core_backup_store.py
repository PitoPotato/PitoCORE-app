import asyncio
import base64
import hashlib
import io
import json
import os
import shutil
import sys
import threading
from contextlib import AsyncExitStack
from dataclasses import replace
from unittest import skipUnless
from unittest.mock import patch

from yarl import URL

from pitocore.backup_store import CONFIG_LIMIT, DAY, V2
from pitocore.backup_remote import relay
from pitocore.http import CORE
from pitocore.process import run
from test_core_auth import CoreTest


class StoreFixture(CoreTest):
    def settings(self):
        return replace(super().settings(), backup_store=self.root / 'store', backup_store_min_free_gb=0)

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.store = self.client.server.app[CORE].backup_store
        device = await self.register()
        self.session = await self.sign_in(device)
        await self.unlock(device, self.session)

    async def add(self, name):
        return await self.request('POST', '/backup-store/clients', 201, headers=self.session, json={'name': name})

    @staticmethod
    def basic_auth(client):
        token = base64.b64encode(f"{client['id']}:{client['secret']}".encode()).decode()
        return {'Authorization': 'Basic ' + token}

    async def rest(self, client, method, suffix, expected=200, **options):
        path = '/api/v1/backup-store/' + client['id'] + '/' + suffix
        headers = self.basic_auth(client) | options.pop('headers', {})
        async with self.client.request(method, URL(path, encoded=True), headers=headers, **options) as result:
            self.assertEqual(result.status, expected, (method, suffix))
            return result.headers, await result.read()

    async def init(self, client):
        await self.rest(client, 'POST', '?create=true')
        await self.rest(client, 'POST', 'config', data=b'config')


class BackupStoreTests(StoreFixture):
    async def test_protocol_hash_range_size_and_retention(self):
        client = await self.add('Sender A')
        await self.init(client)
        await self.rest(client, 'POST', 'config', 409, data=b'replacement')
        _, config = await self.rest(client, 'GET', 'config')
        self.assertEqual(config, b'config')
        blob = b'0123456789' * 1024
        name = hashlib.sha256(blob).hexdigest()
        path = 'data/' + name
        await self.rest(client, 'POST', path, 400, data=b'wrong')
        await self.rest(client, 'HEAD', path, 404)
        try:
            await self.rest(client, 'POST', path, data=blob)
            await self.rest(client, 'POST', path, data=blob)
            headers, body = await self.rest(client, 'HEAD', path)
            self.assertEqual((int(headers['Content-Length']), body), (len(blob), b''))
            headers, part = await self.rest(client, 'GET', path, 206, headers={'Range': 'bytes=9-12'})
            self.assertEqual(headers['Content-Range'], f'bytes 9-12/{len(blob)}')
            self.assertEqual(part, blob[9:13])
            _, part = await self.rest(client, 'GET', path, 206, headers={'Range': 'bytes=-3'})
            self.assertEqual(part, blob[-3:])
            await self.rest(client, 'GET', path, 416, headers={'Range': 'bytes=99999-'})
            headers, rows = await self.rest(client, 'GET', 'data/')
            self.assertEqual(headers['Content-Type'], V2)
            self.assertIn(name.encode(), rows)
        finally:
            self.assertEqual(list(self.config.backup_store.glob('*/.uploads/*.part')), [])

        await self.rest(client, 'POST', 'locks/' + name, data=blob)
        await self.rest(client, 'DELETE', 'locks/' + name)
        await self.rest(client, 'DELETE', path)
        await self.rest(client, 'GET', path, 404)
        await self.rest(client, 'DELETE', '', 403)
        status = await self.request('GET', '/backup-store', headers=self.session)
        self.assertEqual(status['size'], len(blob) + len(config))
        self.assertEqual(status['clients'], [dict(id=client['id'], name='Sender A', last_contact=self.now, revoked=False)])
        self.now += 30 * DAY - 1
        self.store.expire()
        self.assertEqual(self.store.status()['size'], status['size'])
        self.now += 1
        self.store.expire()
        self.assertEqual(self.store.status()['size'], len(config))

    async def test_hostile_paths_isolation_and_revoke(self):
        client, other = await self.add('Sender A'), await self.add('Sender B')
        await self.init(client)
        await self.init(other)
        for path in ('../config', '%2e%2e/config', 'data/%2fetc', 'data/CON', 'data/name%3ax',
                     'data/' + 'a' * 64 + '%20', 'unknown/' + 'a' * 64):
            await self.rest(client, 'GET', path, 404)
        await self.request('GET', f"/backup-store/{other['id']}/config", 401, headers=self.basic_auth(client))
        await self.request('GET', f"/backup-store/{client['id']}/config", 401, headers=self.session)
        await self.request('GET', '/backup-store', 401, headers=self.basic_auth(client))
        await self.rest(client, 'GET', 'config', 403, headers={'Origin': 'null'})
        await self.request('DELETE', f"/backup-store/clients/{client['id']}", 400,
                           headers=self.session, json={'confirm': 'Sender B'})
        await self.request('DELETE', f"/backup-store/clients/{client['id']}", 204,
                           headers=self.session, json={'confirm': 'Sender A'})
        await self.rest(client, 'GET', 'config', 401)
        await self.rest(other, 'GET', 'config')
        status = await self.request('GET', '/backup-store', headers=self.session)
        self.assertEqual(status['size'], 12)
        self.assertTrue(status['clients'][0]['revoked'])
        self.assertNotIn(client['secret'], repr(self.state.audits(100)))
        self.assertIn('backup_store', (await self.request('GET', '/machine', headers=self.session))['core']['features'])

    async def test_disk_floor_size_limit_and_concurrent_name(self):
        client = await self.add('Sender A')
        await self.init(client)
        blob = b'test blob'
        name = hashlib.sha256(blob).hexdigest()
        path = 'index/' + name
        await asyncio.gather(*(self.rest(client, 'POST', path, data=blob) for _ in range(4)))
        self.store.minimum = shutil.disk_usage(self.config.backup_store).total
        await self.rest(client, 'POST', 'keys/' + name, 507, data=blob)
        await self.rest(client, 'GET', path)
        await self.rest(client, 'DELETE', path)
        self.store.minimum = 0
        await self.rest(client, 'POST', 'config', 413, data=io.BytesIO(b'x' * (CONFIG_LIMIT + 1)))
        taken = self.config.backup_store / client['id'] / 'keys' / name
        taken.write_bytes(b'taken')
        await self.rest(client, 'POST', 'keys/' + name, 409, data=blob)
        self.assertEqual(taken.read_bytes(), b'taken')

    async def test_stream_a_pack_in_bounded_writes_and_flush_once(self):
        client = await self.add('Sender A')
        await self.init(client)
        chunk = b'z' * (128 * 1024)
        count = 128
        digest = hashlib.sha256()
        for _ in range(count):
            digest.update(chunk)
        name = digest.hexdigest()
        main = threading.get_ident()
        writes, flushes = [], []
        write, fsync = self.store.write, os.fsync

        def record_write(stream, hashed, data):
            writes.append((threading.get_ident(), len(data)))
            return write(stream, hashed, data)

        def record_fsync(fd):
            flushes.append(threading.get_ident())
            return fsync(fd)

        async def stream():
            for _ in range(count):
                yield chunk

        with patch.object(self.store, 'write', record_write), patch('pitocore.backup_store.os.fsync', record_fsync):
            await self.rest(client, 'POST', 'data/' + name, data=stream())
        self.assertEqual(sum(length for _, length in writes), len(chunk) * count)
        self.assertTrue(all(thread != main and length <= 256 * 1024 for thread, length in writes))
        self.assertEqual(len(flushes), 1)
        self.assertNotEqual(flushes[0], main)

    async def test_cut_upload_and_rate_budgets(self):
        client = await self.add('Sender A')
        await self.init(client)
        name = 'a' * 64
        address = self.client.server.make_url('/')
        _, writer = await asyncio.open_connection(address.host, address.port)
        writer.write((f"POST /api/v1/backup-store/{client['id']}/index/{name} HTTP/1.1\r\n"
                      f"Host: fixture\r\nAuthorization: {self.basic_auth(client)['Authorization']}\r\n"
                      'Content-Length: 2000\r\n\r\nunfinished').encode())
        await writer.drain()
        for _ in range(100):
            if list(self.config.backup_store.glob('*/.uploads/*.part')):
                break
            await asyncio.sleep(.01)
        else:
            self.fail('The request never reached staging')
        writer.close()
        await writer.wait_closed()
        for _ in range(100):
            if not list(self.config.backup_store.glob('*/.uploads/*.part')):
                break
            await asyncio.sleep(.01)
        self.assertEqual(list(self.config.backup_store.glob('*/.uploads/*.part')), [])
        await self.rest(client, 'GET', 'index/' + name, 404)
        self.store.failure_budget = self.store.delayed = 16
        self.client.server.app[CORE].public_active = 8
        await self.request('GET', f"/backup-store/{client['id']}/config", 429)
        await self.rest(client, 'GET', 'config')
        other = await self.add('Sender B')
        self.store.active[other['id']] = 16
        await self.rest(other, 'GET', 'config', 429)

    async def test_store_path_checks_and_hard_links(self):
        client = await self.add('Sender A')
        await self.init(client)
        path = self.config.backup_store / client['id'] / 'config'
        os.link(path, self.root / 'hardlink')
        await self.rest(client, 'GET', 'config', 503)
        (self.root / 'hardlink').unlink()
        (self.config.backup_store / '.pitocore-backup-store').unlink()
        await self.rest(client, 'GET', 'config', 503)
        with patch.object(self.store, 'folder', self.config.data_dir / 'nested'), self.assertRaisesRegex(
                Exception, 'cannot be used safely'):
            self.store.root(initialize=True)


@skipUnless(sys.platform == 'linux' and shutil.which('restic'), 'requires real restic on Linux')
class LinuxResticStoreTests(StoreFixture):
    async def test_init_backup_forget_prune_check_restore_and_isolation(self):
        source = self.root / 'source'
        source.mkdir()
        sample = source / 'sample'
        sample.write_bytes(b'fixture data')
        clients = [await self.add('Sender A'), await self.add('Sender B')]
        for client in clients:
            url = self.client.server.make_url(f"/api/v1/backup-store/{client['id']}/")
            env = {k: v for k, v in os.environ.items() if not k.startswith('RESTIC_')}
            env.update(RESTIC_REST_USERNAME=client['id'], RESTIC_REST_PASSWORD=client['secret'],
                       RESTIC_PASSWORD='fixture-repository-password')

            async with AsyncExitStack() as stack:
                location = f'rest:{url}'
                if client == clients[1]:
                    origin = str(self.client.server.make_url('/')).rstrip('/')
                    location, _ = await stack.enter_async_context(relay(origin, client['id']))

                async def restic(*args):
                    code, output = await run('restic', '--no-cache', '-r', location, *args, env=env, timeout=90)
                    self.assertEqual(code, 0, args[0])
                    return output

                await restic('init')
                sample.write_bytes(b'old fixture data')
                await restic('backup', str(source), '--tag', 'old')
                sample.write_bytes(b'new fixture data with a different length')
                await restic('backup', str(source), '--tag', 'kept')
                old, = json.loads(await restic('snapshots', '--json', '--tag', 'old'))
                await restic('forget', old['id'])
                await restic('prune')
                await restic('check', '--read-data')
                target = self.root / ('restore-' + client['id'])
                await restic('restore', 'latest', '--target', str(target))
                self.assertEqual((target / sample.relative_to('/')).read_bytes(), sample.read_bytes())
                self.assertTrue(list((self.config.backup_store / client['id'] / 'holding').glob('*/snapshots/*')))
        await self.request('GET', f"/backup-store/{clients[1]['id']}/config", 401, headers=self.basic_auth(clients[0]))
