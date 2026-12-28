import asyncio
import base64
import hashlib
import io
import json
import os
import stat
import sys
import tempfile
import unittest
import uuid
import warnings
import zipfile
from contextlib import contextmanager
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock, patch

from aiohttp import web
from aiohttp.test_utils import TestServer
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils

from pitocore import app_update as windows, updater
from pitocore.http import CORE
from pitocore.updates import NAMES, Updates, add_release, parse_manifest
from test_core_auth import CoreTest
from test_core_updates import release


def archive(extra=(), *, omit=None):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, 'w') as package:
        for name in (*windows.REQUIRED, 'new.dll'):
            if name != omit:
                package.writestr(name, b'new')
        with warnings.catch_warnings():
            warnings.simplefilter('ignore', UserWarning)
            for name, data in extra:
                package.writestr(name, data)
    return stream.getvalue()


class Desktop:
    version = '1.0.0'
    hidden = False
    opened = False
    unsaved = False
    unready = False
    held = False
    detachment_blocked = False

    def __init__(self, folder):
        self.exe = folder / windows.EXE
        self.launches = []
        self.stopped = []
        self.requests = 0

    def registry(self, new=None):
        if new:
            assert new[0] == self.exe
            self.version = new[1]
        return self.exe, self.version

    def local(self, _):
        return True

    def running(self):
        return self.opened

    def check_detach(self):
        if self.detachment_blocked:
            raise windows.AppError('app_start')

    def close_window(self, exe, remember):
        assert exe == self.exe
        self.requests += 1
        remember(self.hidden)
        self.opened = self.unsaved
        return 'original'

    @contextmanager
    def reserve(self):
        if self.held or self.opened:
            raise windows.AppError('app_busy')
        self.held = True
        try:
            yield
        finally:
            self.held = False

    def launch(self, exe, hidden, ready, register):
        assert not self.held and exe == self.exe
        self.launches.append((exe.read_bytes(), hidden, ready))
        if register:
            register([17, 23])
            # The real app writes its DisplayVersion before signalling readiness.
            self.version = '2.0.0'
        self.opened = True
        if ready and not self.unready:
            ready.touch()
        return 'candidate'

    def stop_candidate(self, exe, identity):
        assert exe == self.exe and identity == [17, 23]
        self.stopped.append(identity)
        self.opened = False

    def exited(self, handle):
        return handle == 'original' and not self.opened

    def release(self, _):
        pass


class AppUpdateTests(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.core = self.client.server.app[CORE]
        self.updates = self.core.updates
        self.updates.windows = True
        self.enterContext(patch.object(self.updates, 'installation_problem', AsyncMock(return_value=None)))
        self.app = self.updates.app
        self.folder = self.root / 'fixture app'
        self.folder.mkdir()
        self.desktop = Desktop(self.folder)
        self.app.desktop = self.desktop
        self.clock = 1000
        self.updates.clock = lambda: self.clock
        self.app.sleep = self.advance
        self.write_old()
        signer = ec.generate_private_key(ec.SECP256R1())
        self.signer = signer
        point = signer.public_key().public_bytes(serialization.Encoding.X962,
                                                 serialization.PublicFormat.UncompressedPoint)[1:]
        self.enterContext(patch('pitocore.updates.PUBLIC_POINT', base64.b64encode(point).decode()))

    async def advance(self, seconds):
        self.clock += seconds

    def write_old(self):
        (self.folder / 'data').mkdir(exist_ok=True)
        for name in (*windows.REQUIRED, 'unrelated.dll', 'data/obsolete.txt'):
            (self.folder / name).write_bytes(b'old')

    def assert_old(self):
        for name in (*windows.REQUIRED, 'unrelated.dll', 'data/obsolete.txt'):
            self.assertEqual((self.folder / name).read_bytes(), b'old', name)
        self.assertFalse((self.folder / 'new.dll').exists())
        self.assertEqual(self.desktop.version, '1.0.0')

    def assert_new(self):
        for name in (*windows.REQUIRED, 'new.dll'):
            self.assertEqual((self.folder / name).read_bytes(), b'new', name)
        self.assertEqual((self.folder / 'unrelated.dll').read_bytes(), b'old')
        self.assertFalse((self.folder / 'data/obsolete.txt').exists())
        self.assertEqual(self.desktop.version, '2.0.0')

    def assert_clean(self):
        self.assertEqual(list(self.folder.parent.glob(windows.STAGE + '*')), [])
        self.assertFalse(self.folder.with_name(self.folder.name + windows.PREVIOUS).exists())
        journal = json.loads(self.app.path.read_text('utf-8'))
        self.assertNotIn('transaction', journal)

    def package(self, version='2.0.0', content=None, *, signed=True, core=False):
        content = archive() if content is None else content
        name = NAMES['windows']
        data = dict(version=version, notes='Fixture notes', files={'windows': dict(
            name=name, size=len(content), sha256=hashlib.sha256(content).hexdigest())})
        if core:
            data['files']['core'] = dict(name=NAMES['core'].format(version=version), size=4,
                                         sha256=hashlib.sha256(b'core').hexdigest())
        manifest = json.dumps(data).encode()
        r, s = utils.decode_dss_signature(self.signer.sign(manifest, ec.ECDSA(hashes.SHA256())))
        signature = r.to_bytes(32, 'big') + s.to_bytes(32, 'big') if signed else bytes(64)
        return name, content, manifest, signature

    def publish(self, version='2.0.0', *, signed=True, core=False):
        name, content, manifest, signature = self.package(version, signed=signed, core=core)
        source = self.root / ('release-' + version)
        source.mkdir()
        (source / name).write_bytes(content)
        (source / 'release.json').write_bytes(manifest)
        (source / 'release.sig').write_bytes(signature)
        if core:
            (source / NAMES['core'].format(version=version)).write_bytes(b'core')
        add_release(self.updates.root, source)
        return self.updates.root / version / name

    async def identity(self, permissions=('view', 'control', 'terminal'), *, unlocked=True):
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        device = await self.register(permissions)
        headers = await self.sign_in(device)
        if unlocked:
            await self.unlock(device, headers)
        return device, headers

    async def update(self, headers, expected=202, version='2.0.0'):
        return await self.request('POST', '/updates/app', expected, headers=headers, json={'version': version})

    async def finish(self):
        task = self.core.jobs.tasks.get(self.app.job)
        if task is not None:
            await task
        return await self.app.status()

    def fake_core_update(self):
        self.enterContext(patch.object(self.updates, '_windows_install', return_value={'fixture': True}))
        self.enterContext(patch.object(self.updates, '_platform_problem', return_value='fixture'))
        return self.enterContext(patch.object(self.updates, '_launch', AsyncMock()))

    async def upgrade(self, headers, expected=202, **values):
        return await self.request('POST', '/updates/core', expected, headers=headers,
                                  json={'version': '2.0.0', **values})

    async def resume(self, version='2.0.0'):
        with patch('pitocore.updates.VERSION', version):
            await self.updates.resume_app()

    async def test_combined_request_resumes_once_after_restart_and_audits_device(self):
        self.publish(core=True)
        launch = self.fake_core_update()
        device, headers = await self.identity()
        self.assertEqual(await self.upgrade(headers, app=True), {'state': 'updating', 'version': '2.0.0'})
        launch.assert_awaited_once_with('apply')
        queue = self.app._load()
        self.assertEqual((queue['state'], queue['version'], queue['device']),
                         ('queued', '2.0.0', {'id': device, 'name': 'Test device'}))
        self.assertEqual(updater.status(self.updates.folder)['attempt'], queue['attempt'])
        status = (await self.request('GET', '/updates', headers=headers))['windows_app']
        self.assertEqual((status['state'], status['step'], status['finished'], status['can_update']),
                         ('queued', None, None, True))
        self.assertNotIn('device', status)
        self.assertEqual((await self.update(headers, 409))['error']['code'], 'update_running')

        self.auth.sessions.clear()
        self.updates = Updates(self.config, self.core.alerts, self.core.jobs, events=self.core.events)
        self.updates.windows = True
        self.app = self.updates.app
        self.app.desktop = self.desktop
        await self.app.recover()
        updater.record(self.updates.folder, 'updating', 'restart')
        await self.resume()
        self.assertTrue(self.app.queued)
        with updater.job_gate(self.updates.folder, exclusive=True):
            updater.record(self.updates.folder, 'done', 'finished')
            await self.resume()
            self.assertTrue(self.app.queued)

        other = self.core.jobs.submit(None, 'fixture', 'other', None, AsyncMock(return_value=(0, '')), key=('other',))
        await self.core.jobs.tasks[other['id']]
        await asyncio.gather(self.resume(), self.resume())
        self.assertEqual(self.app._load()['state'], 'updating')
        self.assertEqual((await self.finish())['state'], 'done')
        await self.app.recover()
        await self.resume()
        row, = (row for row in self.state.audits(20) if row['action'] == 'updates.app')
        self.assertEqual((row['device_id'], row['device'], row['target'], row['result']),
                         (device, 'Test device', '2.0.0', 'ok'))
        self.assert_new()

    async def test_combined_request_flag_and_eligibility(self):
        self.fake_core_update()
        _, headers = await self.identity()
        for value in (None, 'true', 1, [], {}):
            with self.subTest(value=value):
                self.assertEqual((await self.upgrade(headers, 400, app=value))['error']['code'], 'bad_request')
        self.assertEqual((await self.upgrade(headers, 409, app=True))['error']['code'], 'release_changed')
        self.assertFalse(self.app.path.exists())
        self.publish(core=True)
        for values, system, installed in (({}, True, '1.0.0'), ({'app': False}, True, '1.0.0'),
                                          ({'app': True}, False, '1.0.0'), ({'app': True}, True, '2.0.0'),
                                          ({'app': True}, True, None)):
            with self.subTest(values=values, windows=system, installed=installed):
                self.updates.windows = system
                row = (self.desktop.exe, installed) if installed is not None else None
                with patch.object(self.desktop, 'registry', return_value=row):
                    await self.upgrade(headers, **values)
                self.assertFalse(self.app.path.exists())
                updater.record(self.updates.folder, 'failed', 'finished')

        self.updates.windows = True
        with patch('pitocore.updates.shutil.copyfile', side_effect=OSError('staging failed')):
            await self.upgrade(headers, 503, app=True)
        self.assertFalse(self.app.path.exists())

    async def test_queue_expires_or_fails_with_the_core_attempt(self):
        self.fake_core_update()
        self.publish(core=True)
        _, headers = await self.identity()
        for outcome in ('failed', 'rolled_back', 'expired', 'other_attempt', 'wrong_version'):
            with self.subTest(outcome=outcome):
                await self.upgrade(headers, app=True)
                if outcome == 'expired':
                    wall = self.app.state['queued'] + windows.QUEUE_SECONDS + 1
                    with patch.object(self.updates, 'wall', return_value=wall):
                        await self.resume()
                else:
                    if outcome == 'other_attempt':
                        updater.record(self.updates.folder, 'updating', 'queued', attempt='another')
                    status = outcome if outcome in ('failed', 'rolled_back') else 'done'
                    updater.record(self.updates.folder, status, 'finished')
                    await self.resume('3.0.0' if outcome == 'wrong_version' else '2.0.0')
                status = self.app._load()
                self.assertEqual((status['state'], status['error']), ('failed', 'core_failed'))
                self.assertNotIn('device', status)
                self.assertIsNone(self.app.job)
                updater.record(self.updates.folder, 'failed', 'finished')

    async def test_queue_rechecks_pairing_and_both_permissions(self):
        self.fake_core_update()
        self.publish(core=True)
        device, headers = await self.identity()
        full = ('view', 'control', 'terminal')
        for permissions in (('view', 'terminal'), ('view', 'control'), None):
            with self.subTest(permissions=permissions):
                await self.upgrade(headers, app=True)
                updater.record(self.updates.folder, 'done', 'finished')
                if permissions is None:
                    self.state.revoke(device)
                else:
                    self.state.allow(device, permissions)
                await self.resume()
                self.assertEqual(self.app._load()['error'], 'app_denied')
                self.assertIsNone(self.app.job)
                if permissions is not None:
                    self.state.allow(device, full)

    async def test_queued_app_does_not_block_another_core_upgrade(self):
        self.fake_core_update()
        self.publish(core=True)
        _, headers = await self.identity()
        await self.upgrade(headers, app=True)
        updater.record(self.updates.folder, 'done', 'finished')
        self.publish('3.0.0', core=True)
        with patch('pitocore.updates.VERSION', '2.0.0'):
            await self.upgrade(headers, version='3.0.0')
        await self.resume()
        self.assertEqual(self.app._load()['error'], 'core_failed')
        self.assertIsNone(self.app.job)

    async def test_queue_requires_exact_offer_and_available_app(self):
        self.fake_core_update()
        source = self.root / 'core-only'
        release(source, '2.0.0', kinds=('core',))
        add_release(self.updates.root, source)
        _, headers = await self.identity()
        await self.upgrade(headers, app=True)
        updater.record(self.updates.folder, 'done', 'finished')
        self.publish('3.0.0')
        await self.resume()
        self.assertEqual(self.app._load()['error'], 'app_download')

        await self.upgrade(headers, app=True)
        updater.record(self.updates.folder, 'done', 'finished')
        self.desktop.exe.unlink()
        await self.resume()
        self.assertEqual(self.app._load()['error'], 'app_busy')
        self.assertIsNone(self.app.job)

    async def test_queue_refreshes_unknown_public_offer_once(self):
        self.fake_core_update()
        source = self.root / 'core-only'
        release(source, '2.0.0', kinds=('core',))
        add_release(self.updates.root, source)
        _, headers = await self.identity()
        await self.upgrade(headers, app=True)
        updater.record(self.updates.folder, 'done', 'finished')
        self.updates.source = 'https://example.invalid'
        _, payload, manifest, signature = self.package()

        async def package(choice, target):
            self.assertEqual(choice[1], 'public')
            target.write_bytes(payload)

        with patch.object(self.updates, '_fetch_release', AsyncMock(return_value=(
            parse_manifest(manifest), manifest, signature))) as fetch, patch.object(self.app, '_package', package):
            await asyncio.gather(self.resume(), self.resume())
            self.assertEqual((await self.finish())['state'], 'done')
            await self.resume()
            fetch.assert_awaited_once()

    async def test_closed_update_and_audit(self):
        _, headers = await self.identity()
        self.assertIsNone((await self.request('GET', '/updates', headers=headers))['windows_app']['available'])
        self.publish()
        device, headers = await self.identity()
        self.assertEqual(await self.update(headers), {'state': 'updating', 'version': '2.0.0'})
        status = await self.finish()
        self.assertEqual((status['state'], status['step'], status['error'], status['available']), ('done', None, None, None))
        self.assertNotIn(str(self.folder), json.dumps(status))
        self.assertEqual(self.desktop.launches, [])
        self.assert_new()
        self.assert_clean()
        row, = (row for row in self.state.audits(20) if row['action'] == 'updates.app')
        self.assertEqual((row['device_id'], row['target'], row['result']), (device, '2.0.0', 'ok'))
        events = [event['data'] for _, _, event in self.core.events.history if event['type'] == 'updates']
        self.assertGreaterEqual(sum(event['app_state'] == 'updating' for event in events), 3)
        self.assertEqual((events[-1]['app_state'], events[-1]['app_finished']), ('done', status['finished']))

    async def test_open_hidden_app_closes_and_restarts(self):
        self.publish()
        self.desktop.opened = self.desktop.hidden = True
        _, headers = await self.identity()
        await self.update(headers)
        self.assertEqual((await self.finish())['state'], 'done')
        self.assertEqual(self.desktop.requests, 1)
        [(content, hidden, ready)] = self.desktop.launches
        self.assertEqual((content, hidden), (b'new', True))
        self.assertEqual(ready, self.folder.with_name(self.folder.name + windows.PREVIOUS) / 'ready')
        self.assert_new()
        self.assert_clean()

    async def test_unsaved_app_and_unready_replacement(self):
        self.publish()
        _, headers = await self.identity()
        self.desktop.opened = self.desktop.unsaved = True
        await self.update(headers)
        status = await self.finish()
        self.assertEqual((status['state'], status['error']), ('failed', 'app_unsaved'))
        self.assertEqual(self.desktop.launches, [])
        self.assertEqual(self.desktop.stopped, [])
        self.assert_old()
        self.assert_clean()

        self.desktop.unsaved = False
        self.desktop.unready = True
        await self.update(headers)
        status = await self.finish()
        self.assertEqual((status['state'], status['error']), ('rolled_back', 'app_start'))
        self.assertEqual([value[:2] for value in self.desktop.launches], [(b'new', False), (b'old', False)])
        self.assertEqual(self.desktop.stopped, [[17, 23]])
        self.assert_old()
        self.assert_clean()

    async def test_job_policy_blocks_update_before_quit(self):
        self.publish()
        _, headers = await self.identity()
        self.desktop.opened = self.desktop.detachment_blocked = True
        await self.update(headers)
        status = await self.finish()
        self.assertEqual((status['state'], status['error'], status['running']), ('failed', 'app_start', True))
        self.assertEqual(self.desktop.requests, 0)
        self.assertEqual(self.desktop.launches, [])
        self.assert_old()
        self.assert_clean()

    async def test_versions_permissions_and_linux(self):
        self.publish('0.9.0')
        self.publish('1.0.0')
        _, headers = await self.identity()
        status = (await self.request('GET', '/updates', headers=headers))['windows_app']
        self.assertIsNone(status['available'])
        for version in ('0.9.0', '1.0.0'):
            self.assertEqual((await self.update(headers, 409, version))['error']['code'], 'release_changed')
        self.publish()
        self.assertEqual((await self.update(headers, 409, '3.0.0'))['error']['code'], 'release_changed')
        await self.request('POST', '/updates/app', 400, headers=headers, json={'version': '2.0.0', 'url': 'fixture'})
        for permissions in (('view', 'control'), ('view', 'terminal')):
            _, limited = await self.identity(permissions)
            self.assertEqual((await self.update(limited, 403))['error']['code'], 'not_permitted')
        _, locked = await self.identity(unlocked=False)
        self.assertEqual((await self.update(locked, 403))['error']['code'], 'locked')
        self.updates.windows = False
        self.assertIsNone((await self.request('GET', '/updates', headers=headers))['windows_app'])
        self.assertEqual((await self.update(headers, 409))['error']['code'], 'update_unsupported')

    async def test_local_signature_and_hash(self):
        self.publish('1.1.0', signed=False)
        _, headers = await self.identity()
        await self.update(headers, version='1.1.0')
        self.assertEqual((await self.finish())['error'], 'app_signature')
        package = self.publish()
        package.write_bytes(b'x' * package.stat().st_size)
        await self.update(headers)
        self.assertEqual((await self.finish())['error'], 'app_download')
        self.assert_old()
        self.assert_clean()

    async def test_public_only_metadata_signature_stream_and_local_tie(self):
        content, calls = {}, []

        async def serve(request):
            calls.append(request.path)
            if request.path not in content:
                raise web.HTTPNotFound()
            if request.path.startswith('/download/'):
                response = web.StreamResponse()
                await response.prepare(request)
                await response.write(content[request.path])
                return response
            return web.Response(body=content[request.path])

        source_app = web.Application()
        source_app.router.add_get('/{path:.*}', serve)
        server = TestServer(source_app)
        await server.start_server()
        self.addAsyncCleanup(server.close)
        config = replace(self.config, update_source=str(server.make_url('/')).rstrip('/'))
        releases = Updates(config, self.core.alerts, self.core.jobs, loopback=True, events=self.core.events)
        releases.windows = True
        self.core.updates = self.updates = releases
        self.app = releases.app
        self.app.desktop = self.desktop
        self.enterContext(patch.object(releases, 'installation_problem', AsyncMock(return_value=None)))
        name, payload, manifest, sig = self.package()
        zip_path = '/download/v2.0.0/' + name
        content.update({'/latest/download/release.json': manifest, '/latest/download/release.sig': bytes(64),
                        zip_path: payload})
        await releases.refresh(requested=True)
        self.assertIsNone(releases.public_release)
        _, headers = await self.identity()
        self.assertEqual((await self.update(headers, 409))['error']['code'], 'release_changed')
        self.assertNotIn(zip_path, calls)
        content['/latest/download/release.sig'] = sig
        await releases.refresh(requested=True)
        self.assertIsNone(releases.public)
        self.assertEqual((await self.app.status())['available'], '2.0.0')
        metadata = releases.public_release
        releases.public_release = (*metadata[:2], bytes(64))
        await self.update(headers)
        self.assertEqual((await self.finish())['error'], 'app_signature')
        self.assertNotIn(zip_path, calls)
        releases.public_release = metadata
        content[zip_path] = payload + b'x'
        await self.update(headers)
        self.assertEqual((await self.finish())['error'], 'app_download')
        content[zip_path] = payload
        await self.update(headers)
        self.assertEqual((await self.finish())['state'], 'done')
        self.assertEqual(calls.count(zip_path), 2)
        self.assert_new()
        self.desktop.version = '1.0.0'
        self.publish()
        await releases.scan(requested=True)
        self.assertEqual(self.app.offer('1.0.0')[1], 'local')

    async def test_core_and_app_exclude_each_other(self):
        self.publish()
        _, headers = await self.identity()
        with updater.job_gate(self.updates.folder, exclusive=True):
            self.assertEqual((await self.update(headers, 409))['error']['code'], 'jobs_running')
        self.updates.folder.mkdir(exist_ok=True)
        updater.record(self.updates.folder, 'updating', 'queued')
        self.assertEqual((await self.update(headers, 409))['error']['code'], 'jobs_running')
        updater.record(self.updates.folder, 'done', None)

        proceed = asyncio.Event()
        package = self.app._package

        async def paused(*args):
            await proceed.wait()
            await package(*args)

        with patch.object(self.app, '_package', paused):
            await self.update(headers)
            try:
                error = await self.request('POST', '/updates/core', 409, headers=headers, json={'version': '2.0.0'})
                self.assertEqual(error['error']['code'], 'jobs_running')
                self.assertEqual((await self.update(headers, 409))['error']['code'], 'update_running')
                with self.assertRaises(BlockingIOError), updater.job_gate(self.updates.folder, exclusive=True):
                    self.fail('A core worker acquired the update lock')
            finally:
                proceed.set()
                await self.finish()

    async def test_other_updater_stage_and_previous_are_left_alone(self):
        self.publish()
        _, headers = await self.identity()
        for foreign in (self.folder.with_name(self.folder.name + windows.PREVIOUS),
                        self.folder.parent / (windows.STAGE + 'someone_else')):
            with self.subTest(foreign=foreign.name):
                foreign.mkdir()
                marker = foreign / 'fixture'
                marker.write_text('leave it', encoding='utf-8')
                await self.update(headers)
                self.assertEqual((await self.finish())['error'], 'app_busy')
                self.assertEqual(marker.read_text('utf-8'), 'leave it')
                marker.unlink()
                foreign.rmdir()
                self.assert_old()

    async def test_failure_at_each_move_undoes_the_swap(self):
        self.publish()
        _, headers = await self.identity()
        move = windows.move
        for at in range(1, 9):
            with self.subTest(move=at):
                calls = 0

                def fail(source, target):
                    nonlocal calls
                    calls += 1
                    if calls == at:
                        raise OSError('fixture move failed')
                    move(source, target)

                with patch.object(windows, 'move', fail):
                    await self.update(headers)
                    result = await self.finish()
                    self.assertEqual((result['state'], result['error']), ('rolled_back', 'app_files'))
                self.assertGreaterEqual(calls, at)
                self.assert_old()
                self.assert_clean()

    async def test_crash_after_each_move_and_during_undo_recovers_twice(self):
        class Crash(BaseException):
            pass

        move = windows.move
        for at in range(9):
            with self.subTest(move=at):
                stage = self.root / (windows.STAGE + 'recovery')
                stage.mkdir()
                package = stage / 'fixture.zip'
                package.write_bytes(archive())
                windows.unzip(package, stage / 'incoming')
                tx = dict(exe=str(self.desktop.exe), stage=stage.name, old_version='1.0.0', version='2.0.0')
                await self.app.record('updating', 'install', transaction=tx)
                calls = 0

                def crash(source, target):
                    nonlocal calls
                    if calls == at:
                        raise Crash
                    move(source, target)
                    calls += 1

                with patch.object(windows, 'move', crash), self.desktop.reserve():
                    if at == 8:
                        self.app._install(tx)
                    else:
                        with self.assertRaises(Crash):
                            self.app._install(tx)

                recovered = windows.AppUpdate(self.updates, desktop=self.desktop)
                if at == 8:
                    calls = 0
                    at = 2
                    with patch.object(windows, 'move', crash), self.assertRaises(Crash):
                        await recovered.recover()
                    recovered = windows.AppUpdate(self.updates, desktop=self.desktop)
                for _ in range(2):
                    await recovered.recover()
                    self.assertEqual((recovered.state['state'], recovered.state['error']), ('failed', 'interrupted'))
                    self.assert_old()
                    self.assert_clean()


class ArchiveTests(unittest.TestCase):
    def test_unsafe_members_missing_files_and_limits(self):
        link = zipfile.ZipInfo('data/link')
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        device = zipfile.ZipInfo('data/device')
        device.create_system = 3
        device.external_attr = (stat.S_IFCHR | 0o600) << 16
        reparse = zipfile.ZipInfo('data/reparse')
        reparse.external_attr = 0x400
        rejected = ('../escape.dll', 'data\\..\\escape', '/root.dll', 'C:/root.dll', 'data/file:stream',
                    'data//empty', 'data/.', 'data/file.', 'data/file ', 'data/space?/item', 'data/\u00e9',
                    'data/NUL.txt', 'data/Com1.txt', 'data/LPT0.x', 'other/place', 'other/', 'data/subdir.dll/x/../',
                    'script.exe', 'pitocore.exe', 'PITOCORE.EXE', 'data/APP.SO', 'Data/other', 'data/app.so/child')
        cases = [(name, archive(((name, b'x'),))) for name in rejected]
        cases += [(item.filename, archive(((item, b'x'),))) for item in (link, device, reparse)]
        cases += [('directory data', archive((('data/sub/', b'payload'),))), ('missing', archive(omit='data/app.so')),
                  ('bad zip', b'garbage')]
        encrypted = bytearray(archive())
        encrypted[encrypted.index(b'PK\x01\x02') + 8] |= 1  # Central directory encryption flag.
        cases.append(('encrypted', encrypted))
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            package = root / 'test.zip'
            for index, (name, payload) in enumerate(cases):
                with self.subTest(name=name):
                    package.write_bytes(payload)
                    with self.assertRaisesRegex(windows.AppError, 'package is invalid'):
                        windows.unzip(package, root / str(index))
            package.write_bytes(archive())
            for limit in ('ARCHIVE_LIMIT', 'ENTRY_LIMIT'):
                with self.subTest(limit=limit), patch.object(windows, limit, 4), self.assertRaises(windows.AppError):
                    windows.unzip(package, root / limit)
            package.write_bytes(archive((('data/sub/', b''), ('data/sub/nice + file.dat', b'x'))))
            windows.unzip(package, root / 'valid')
            self.assertEqual((root / 'valid/data/sub/nice + file.dat').read_bytes(), b'x')


HELPER = r'''
import ctypes as c
import sys
from ctypes import wintypes as w

def native(dll, name, result, *args):
    fn = getattr(c.WinDLL(dll, use_last_error=True), name)
    fn.argtypes, fn.restype = args, result
    return fn

create = native('kernel32', 'CreateMutexW', w.HANDLE, w.LPVOID, w.BOOL, w.LPCWSTR)
window = native('user32', 'CreateWindowExW', w.HWND, w.DWORD, w.LPCWSTR, w.LPCWSTR, w.DWORD,
                c.c_int, c.c_int, c.c_int, c.c_int, w.HWND, w.HMENU, w.HINSTANCE, w.LPVOID)
message = native('user32', 'RegisterWindowMessageW', w.UINT, w.LPCWSTR)(sys.argv[2])
get = native('user32', 'GetMessageW', w.BOOL, c.POINTER(w.MSG), w.HWND, w.UINT, w.UINT)
mutex = create(None, False, sys.argv[1])
hwnd = window(0, 'Static', sys.argv[3], 0, 0, 0, 40, 40, None, None, None, None)
if not (mutex and hwnd and message):
    raise c.WinError(c.get_last_error())
print('ready', flush=True)
row = w.MSG()
while get(c.byref(row), None, 0, 0) > 0:
    if row.message == message:
        sys.exit(0)
sys.exit(1)
'''


@unittest.skipUnless(sys.platform == 'win32', 'Uses Windows desktop primitives')
class NativeDesktopTests(unittest.IsolatedAsyncioTestCase):
    async def test_detached_helper_gets_ready_environment(self):
        import _winapi as win
        from ctypes import wintypes as w

        prefix = 'PitoTest-' + uuid.uuid4().hex
        desktop = windows.WindowsDesktop(key=prefix, mutex=prefix, message=prefix, title=prefix)
        executable = Path(sys._base_executable)
        with tempfile.TemporaryDirectory() as temporary:
            ready = Path(temporary) / 'fixture ready'
            code = 'import os,sys; sys.exit(0 if os.environ.get("PITO_UPDATE_READY") == sys.argv[1] else 4)'
            args = [str(executable), '-I', '-c', code, str(ready)]
            env = dict(os.environ, PITO_UPDATE_READY=str(ready))
            with desktop.suspended(executable, args, env, ready) as (process, thread, _):
                resume = desktop.native('kernel32', 'ResumeThread', w.DWORD, w.HANDLE)
                self.assertEqual(resume(thread), 1)
                state = await asyncio.to_thread(win.WaitForSingleObject, process, 5000)
                self.assertEqual(state, win.WAIT_OBJECT_0)
                self.assertEqual(win.GetExitCodeProcess(process), 0)
            desktop.release(process)

    async def test_private_mutex_and_quit_message(self):
        prefix = 'PitoTest-' + uuid.uuid4().hex
        desktop = windows.WindowsDesktop(key=prefix, mutex=prefix + '-mutex', message=prefix + '-message',
                                         title=prefix + '-window')
        executable = Path(sys._base_executable)
        helper = await asyncio.create_subprocess_exec(str(executable), '-I', '-u', '-c', HELPER,
                                                      desktop.mutex, desktop.message, desktop.title,
                                                      stdout=asyncio.subprocess.PIPE)
        try:
            self.assertEqual(await asyncio.wait_for(helper.stdout.readline(), 5), b'ready\r\n')
            self.assertTrue(desktop.running())
            with self.assertRaises(windows.AppError), desktop.reserve():
                self.fail('A second mutex handle was accepted')
            hidden = []
            with self.assertRaises(windows.AppError):
                desktop.close_window(executable.with_name('unrelated.exe'), hidden.append)
            self.assertEqual(hidden, [])
            handle = desktop.close_window(executable, hidden.append)
            self.assertTrue(handle)
            self.assertGreater(desktop.created(handle), 0)
            desktop.release(handle)
            self.assertEqual(hidden, [True])
            self.assertEqual(await asyncio.wait_for(helper.wait(), 5), 0)
            self.assertFalse(desktop.running())
            with desktop.reserve():
                self.assertTrue(desktop.running())
            self.assertFalse(desktop.running())
        finally:
            if helper.returncode is None:
                helper.kill()
                await helper.wait()
