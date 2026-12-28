import asyncio
import base64
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from dataclasses import replace
from pathlib import Path
from unittest import TestCase, skipUnless
from unittest.mock import AsyncMock, MagicMock, patch

from aiohttp import web
from aiohttp.test_utils import TestServer
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils

from pitocore import updater
from pitocore.config import Config, UPDATE_SOURCE
from pitocore.errors import ApiError
from pitocore.http import CORE
from pitocore.updates import CHECK_COOLDOWN, NAMES, PUBLIC_INTERVAL, PUBLIC_JITTER, Updates, add_release, releases
from test_core_auth import CoreTest


def release(folder, version='9.0.0', kinds=('core', 'android', 'windows')):
    folder.mkdir()
    data = {'version': version, 'notes': 'Test', 'files': {}}
    for kind in kinds:
        name = NAMES[kind].format(version=version)
        content = kind.encode()
        (folder / name).write_bytes(content)
        data['files'][kind] = dict(name=name, size=len(content), sha256=hashlib.sha256(content).hexdigest())
    (folder / 'release.json').write_text(json.dumps(data), encoding='utf-8')
    (folder / 'release.sig').write_bytes(bytes(64))
    return data


class ReleaseTests(TestCase):
    def test_public_source_settings(self):
        self.assertEqual(Config.parse({}).update_source, UPDATE_SOURCE)
        self.assertEqual(Config.parse({'update_source': ''}).update_source, '')
        self.assertEqual(Config.parse({'update_source': 'https://example.invalid/releases/'}).update_source,
                         'https://example.invalid/releases')
        for url in ('http://127.0.0.1/release', 'https://user@example.invalid', 'https://example.invalid/?',
                    'https://example.invalid/#', 'https://example.invalid:wrong', 'https://example.invalid/\t'):
            with self.subTest(url=url), self.assertRaisesRegex(ValueError, 'update_source'):
                Config.parse({'update_source': url})

    def test_publish_and_retain_versions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for index in (9, 11, 10, 12):
                folder = root / str(index)
                release(folder, f'1.{index}.0')
                add_release(root / 'releases', folder)
            self.assertEqual([data['version'] for _, data, _, _ in releases(root / 'releases')],
                             ['1.12.0', '1.11.0', '1.10.0'])

    def test_bad_metadata_and_partial_copy_never_publish(self):
        for issue in ('hash', 'size', 'path', 'copy'):
            with self.subTest(issue=issue), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                folder = root / 'inbox'
                data = release(folder)
                item = data['files']['android']
                if issue == 'hash':
                    (folder / item['name']).write_bytes(b'changed')
                elif issue == 'size':
                    item['size'] += 1
                elif issue == 'path':
                    item['name'] = '../' + item['name']
                (folder / 'release.json').write_text(json.dumps(data), encoding='utf-8')
                actual_copy = shutil.copyfile

                def broken_copy(src, dst):
                    if src.suffix == '.apk':
                        dst.write_bytes(b'incomplete')
                        raise OSError('copy stopped')
                    actual_copy(src, dst)

                with patch('pitocore.updates.shutil.copyfile', side_effect=broken_copy if issue == 'copy' else actual_copy):
                    with self.assertRaises((ValueError, OSError)):
                        add_release(root / 'releases', folder)
                self.assertEqual(releases(root / 'releases'), [])
                self.assertEqual(list((root / 'releases').glob('*')), [])


class UpdateRouteTests(CoreTest):
    async def test_installation_check_is_shared_expires_and_rechecks_after_failure(self):
        updates = self.client.server.app[CORE].updates
        now = 0
        updates.clock = lambda: now
        with patch.object(updates, 'problem', AsyncMock(return_value=None)) as probe:
            await asyncio.gather(updates.get(), updates.get())
            self.assertEqual(probe.await_count, 1)
            now = 599
            await updates.get()
            self.assertEqual(probe.await_count, 1)
            now = 600
            await updates.get()
            self.assertEqual(probe.await_count, 2)
            with patch.object(updates, 'recover', AsyncMock(return_value={'state': 'rolled_back', 'finished': 1})):
                await asyncio.gather(updates.get(), updates.get())
            self.assertEqual(probe.await_count, 3)
            with self.assertRaises(ApiError):
                await updates.start('9.0.0', 'fixture')
            self.assertEqual(probe.await_count, 4)

    async def test_release_download_uses_view_and_ranges(self):
        release(self.root / 'inbox')
        add_release(self.config.data_dir / 'releases', self.root / 'inbox')
        session = await self.sign_in(await self.register(('view',)))
        updates = await self.request('GET', '/updates', headers=session)
        self.assertEqual(updates['core']['available'], '9.0.0')
        self.assertEqual(updates['app']['android']['size'], 7)
        response = await self.client.get('/api/v1/updates/app/android?version=9.0.0',
                                         headers=session | {'Range': 'bytes=1-3'})
        self.assertEqual(response.status, 206)
        self.assertEqual(await response.read(), b'ndr')
        self.assertEqual((await self.request('GET', '/alerts', headers=session))['active'][0]['kind'], 'core_update')

    async def test_core_update_unlock_permissions_and_single_launch(self):
        release(self.root / 'inbox')
        add_release(self.config.data_dir / 'releases', self.root / 'inbox')
        updates = self.client.server.app[CORE].updates
        updates.windows = False
        target = {'version': '9.0.0'}
        for permissions in (('view', 'control'), ('view', 'control', 'terminal')):
            self.state.run("DELETE FROM pairings WHERE status='approved'")
            device = await self.register(permissions)
            session = await self.sign_in(device)
            await self.request('POST', '/updates/core', 403, headers=session, json=target)
            await self.unlock(device, session)
            if 'terminal' not in permissions:
                await self.request('POST', '/updates/core', 403, headers=session, json=target)
        with patch.object(updates, '_platform_problem', return_value=None), patch.object(updates, 'run', new_callable=AsyncMock) as run:
            run.side_effect = lambda *args, **opts: (0, str(os.getpid())) if args[0] == 'systemctl' else (0, '')
            await self.request('POST', '/updates/core', 202, headers=session, json=target)
            await self.request('POST', '/updates/core', 409, headers=session, json=target)
            commands = [call.args for call in run.await_args_list if call.args[0] == 'systemd-run']
            self.assertEqual(len(commands), 1)
            self.assertIn('--collect', commands[0])
            # Debian 12 has systemd 252, which does not know this option.
            self.assertFalse([part for part in commands[0] if part.startswith('--expand-environment')])
            self.assertEqual(commands[0][-1], 'apply')
            self.assertEqual(self.state.audits(1)[0]['result'], 'update_running')


class PublicReleaseTests(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.signing = ec.generate_private_key(ec.SECP256R1())
        point = self.signing.public_key().public_bytes(serialization.Encoding.X962,
                                                      serialization.PublicFormat.UncompressedPoint)[1:]
        self.enterContext(patch('pitocore.updates.PUBLIC_POINT', base64.b64encode(point).decode()))
        self.calls = []
        self.contents = {}
        self.wait = asyncio.Event()
        app = web.Application()
        app.router.add_get('/{path:.*}', self.serve)
        self.source = TestServer(app)
        await self.source.start_server()
        self.addAsyncCleanup(self.source.close)
        core = self.client.server.app[CORE]
        config = replace(self.config, update_source=str(self.source.make_url('/')).rstrip('/'))
        with self.assertRaisesRegex(ValueError, 'update_source'):
            Updates(config, core.alerts, core.jobs)
        self.updates = core.updates = Updates(config, core.alerts, core.jobs, loopback=True,
                                              clock=lambda: self.now)
        self.updates.windows = False
        self.enterContext(patch.object(self.updates, 'problem', AsyncMock(return_value='venv_required')))
        self.headers = await self.sign_in(await self.register(('view',)))

    async def serve(self, request):
        self.calls.append(request.path)
        self.assertIsNone(request.headers.get('Authorization'))
        self.assertIsNone(request.headers.get('Cookie'))
        value = self.contents.get(request.path)
        if value == 'slow':
            await self.wait.wait()
            return web.Response(status=500)
        if value == 'redirect':
            raise web.HTTPFound(self.source.make_url('/redirected'))
        if value is None:
            return web.Response(status=404)
        return web.Response(body=value)

    def publish(self, v='2.0.0'):
        folder = self.root / v
        data = release(folder, v)
        manifest = (folder / 'release.json').read_bytes()
        r, s = utils.decode_dss_signature(self.signing.sign(manifest, ec.ECDSA(hashes.SHA256())))
        self.contents['/latest/download/release.json'] = manifest
        self.contents['/latest/download/release.sig'] = r.to_bytes(32, 'big') + s.to_bytes(32, 'big')
        name = data['files']['core']['name']
        self.wheel = f'/download/v{v}/{name}'
        self.contents[self.wheel] = (folder / name).read_bytes()

    async def check(self, expected=200):
        return await self.request('POST', '/updates/check', expected, headers=self.headers)

    async def test_check_permission_cache_rate_and_only_local_apps(self):
        self.publish()
        await self.request('POST', '/updates/check', 401)
        cached = await self.request('GET', '/updates', headers=self.headers)
        self.assertIsNone(cached['core']['source'])
        self.assertEqual(self.calls, [])
        checked = await self.check()
        self.assertEqual(checked['core']['source'], 'public')
        self.assertEqual(checked['core']['available'], '2.0.0')
        self.assertEqual(checked['app'], {'android': None, 'windows': None})
        self.assertIsNone(checked['release'])
        self.assertEqual(await self.request('GET', '/updates', headers=self.headers), checked)
        self.assertEqual((await self.check(429))['error']['code'], 'busy')
        self.assertEqual(self.calls, ['/latest/download/release.json', '/latest/download/release.sig'])

    async def test_local_newer_public_newer_and_equal(self):
        self.publish()
        for local, source in [('1.0.0', 'public'), ('2.0.0', 'local'), ('3.0.0', 'local')]:
            with self.subTest(local=local):
                inbox = self.root / ('local-' + local)
                release(inbox, local)
                add_release(self.updates.root, inbox)
                result = await self.check()
                self.assertEqual(result['core']['source'], source)
                self.assertEqual(result['core']['available'], max(local, '2.0.0'))
                self.assertEqual(result['app']['android']['version'], local)
                self.now += CHECK_COOLDOWN

    async def test_bad_signature_clears_offer_and_logs_once_before_parsing(self):
        self.publish()
        await self.check()
        self.contents['/latest/download/release.json'] = b'invalid JSON'
        for signature in (bytes(64), bytes(65)):
            with self.subTest(size=len(signature)):
                self.contents['/latest/download/release.sig'] = signature
                self.now += CHECK_COOLDOWN
                with patch('pitocore.updates.parse_manifest') as parse, patch('pitocore.updates.LOG.warning') as log:
                    self.assertIsNone((await self.check())['core']['source'])
                    parse.assert_not_called()
                    self.assertEqual(log.call_count, int(len(signature) == 64))

    async def test_404_and_source_off(self):
        self.publish()
        await self.check()
        self.contents.clear()
        self.now += CHECK_COOLDOWN
        self.assertIsNone((await self.check())['core']['source'])
        self.updates.source = ''
        self.calls.clear()
        self.now += CHECK_COOLDOWN
        self.updates.public_due = self.now
        await self.updates.refresh()
        self.assertIsNone((await self.check())['core']['source'])
        self.assertEqual(self.calls, [])

    async def test_http_redirect_is_refused_and_normal_schedule_retries(self):
        self.publish()
        await self.check()
        self.contents['/latest/download/release.json'] = 'redirect'
        self.now = self.updates.public_due
        await self.updates.refresh()
        self.assertLessEqual(self.now + PUBLIC_INTERVAL, self.updates.public_due)
        self.assertLessEqual(self.updates.public_due, self.now + PUBLIC_INTERVAL + PUBLIC_JITTER)
        self.assertEqual(self.calls.count('/latest/download/release.json'), 2)
        self.assertNotIn('/redirected', self.calls)
        self.assertEqual((await self.updates.get())['core']['source'], 'public')
        self.now += PUBLIC_INTERVAL - 1
        await self.updates.refresh()
        self.assertEqual(self.calls.count('/latest/download/release.json'), 2)

    async def test_slow_check_keeps_cache_and_does_not_block_get(self):
        self.publish()
        await self.check()
        self.contents['/latest/download/release.json'] = 'slow'
        self.now += CHECK_COOLDOWN
        with patch('pitocore.updates.CHECK_TIMEOUT', 0.3):
            checking = asyncio.create_task(self.check())
            try:
                async with asyncio.timeout(2):
                    while len(self.calls) < 3:
                        await asyncio.sleep(0.01)
                self.assertEqual((await self.updates.get())['core']['source'], 'public')
                self.assertFalse(checking.done())
                self.assertEqual((await checking)['core']['source'], 'public')
            finally:
                self.wait.set()

    async def test_only_a_bounded_verified_wheel_is_staged(self):
        self.publish()
        await self.check()
        with patch.object(self.updates, 'problem', AsyncMock(return_value=None)), \
                patch.object(self.updates, '_launch', AsyncMock()) as launch:
            for payload in (b'cor', b'core-extra', b'xxxx'):
                self.contents[self.wheel] = payload
                with self.subTest(payload=payload), self.assertRaisesRegex(ApiError, 'could not be staged'):
                    await self.updates.start('2.0.0', 'fixture')
                self.assertEqual(list(self.updates.folder.iterdir()), [])
            launch.assert_not_called()
            self.contents[self.wheel] = b'core'
            await self.updates.start('2.0.0', 'fixture')
            launch.assert_awaited_once_with('apply')
        self.assertEqual((self.updates.folder / Path(self.wheel).name).read_bytes(), b'core')
        self.assertFalse(self.updates.root.exists())


class WorkerTests(TestCase):
    def test_worker_outcomes_and_database_backup(self):
        from sqlite3 import connect
        from contextlib import closing

        for scenario in ('success', 'install fails', 'start fails', 'starts and dies', 'killed', 'rollback fails'):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                env, folder = root / 'venv', root / 'updates'
                env.mkdir()
                folder.mkdir()
                (env / 'fixture').write_text('old')
                wheel = folder / 'test.whl'
                wheel.write_bytes(b'wheel')
                with closing(connect(root / 'pitocore.db')) as db, db:
                    db.execute('CREATE TABLE fixture (value TEXT)')
                    db.execute("INSERT INTO fixture VALUES ('kept')")
                job = dict(env=str(env), wheel=wheel.name, size=5, sha256=hashlib.sha256(b'wheel').hexdigest(),
                           config=str(root / 'config.toml'), version='9.0.0', pid=5)

                def fake_command(args, error, **kwargs):
                    if 'install' in args:
                        (env / 'fixture').write_text('new')
                        if scenario == 'killed':
                            raise SystemExit(9)
                        if scenario in ('install fails', 'rollback fails'):
                            raise ValueError(error)
                    if 'restart' in args and (env / 'fixture').read_text() == 'new' and scenario == 'start fails':
                        raise ValueError(error)
                    if 'stop' in args and scenario == 'rollback fails':
                        raise ValueError(error)

                def fake_health(*args):
                    if scenario == 'starts and dies' and (env / 'fixture').read_text() == 'new':
                        raise RuntimeError('The core stopped during its startup check')

                with patch.object(updater, 'execute', side_effect=fake_command), patch.object(updater, 'health', side_effect=fake_health), patch.object(updater, 'process', return_value=(5, 'fixture')):
                    if scenario == 'killed':
                        with self.assertRaises(SystemExit):
                            updater.apply(folder, job)
                        self.assertEqual(updater.status(folder)['state'], 'updating')
                        updater.rollback(folder, job, 'The updater was interrupted')
                    else:
                        updater.apply(folder, job)
                state = 'done' if scenario == 'success' else 'failed' if scenario == 'rollback fails' else 'rolled_back'
                self.assertEqual(updater.status(folder)['state'], state)
                self.assertEqual((env / 'fixture').read_text(), 'new' if state in ('done', 'failed') else 'old')
                with closing(connect(root / 'pitocore-before-update.db')) as db:
                    self.assertEqual(db.execute('SELECT value FROM fixture').fetchone()[0], 'kept')

    @skipUnless(sys.platform == 'linux', 'Linux updater uses flock and systemd command stand-ins')
    def test_standalone_worker_runs_with_fake_pip_and_systemctl(self):
        from contextlib import closing
        from sqlite3 import connect

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env, folder = root / 'venv', root / 'updates'
            commands = root / 'commands'
            commands.mkdir()
            (env / 'bin').mkdir(parents=True)
            folder.mkdir()
            for path, body in ((env / 'bin/python', '#!/bin/sh\nexit 1\n'),
                               (commands / 'systemctl', '#!/bin/sh\necho MainPID=0\necho InvocationID=fixture\n')):
                path.write_text(body)
                path.chmod(0o700)
            wheel = folder / 'fixture.whl'
            wheel.write_bytes(b'wheel')
            with closing(connect(root / 'pitocore.db')) as db:
                db.execute('CREATE TABLE fixture (id INTEGER)')
            updater.write(folder / 'job.json', dict(env=str(env), wheel=wheel.name, size=5,
                          sha256=hashlib.sha256(b'wheel').hexdigest(), config=str(root / 'config.toml'),
                          version='9.0.0', pid=5, port=1, machine='fixture'))
            updater.record(folder, 'updating', 'queued')
            # Refuse restart in the stand-in so the worker never tries to talk to a live server.
            with (commands / 'systemctl').open('a') as script:
                script.write('if [ "$2" = restart ]; then exit 1; fi\n')
            subprocess.run([sys.executable, '-I', updater.__file__, str(folder), 'apply'],
                           env=os.environ | {'PATH': str(commands)}, timeout=10, check=True)
            self.assertEqual(updater.status(folder)['error'], 'The wheel could not be installed. Rollback failed.')

            wheel.write_bytes(b'wheel')
            (env / 'bin/python').write_text('#!/bin/sh\nkill -KILL "$PPID"\nexit 1\n')
            updater.record(folder, 'updating', 'queued')
            invocation = [sys.executable, '-I', updater.__file__, str(folder)]
            settings = os.environ | {'PATH': str(commands)}
            killed = subprocess.run([*invocation, 'apply'], env=settings, timeout=10)
            self.assertEqual(killed.returncode, -signal.SIGKILL)
            self.assertEqual(updater.status(folder)['step'], 'install')
            subprocess.run([*invocation, 'recover'], env=settings, timeout=10, check=True)
            self.assertEqual(updater.status(folder)['error'], 'The updater was interrupted. Rollback failed.')


class WindowsWorkerTests(TestCase):
    def fixture(self, root):
        from contextlib import closing
        from sqlite3 import connect

        install = root / 'windows-setup'
        env, folder = install / 'venv', root / 'data' / 'updates'
        env.mkdir(parents=True)
        folder.mkdir(parents=True)
        (env / 'fixture').write_text('old')
        wheel = folder / 'test.whl'
        wheel.write_bytes(b'wheel')
        for name in updater.DATABASES:
            with closing(connect(folder.parent / name)) as db, db:
                db.execute('CREATE TABLE fixture (value TEXT)')
                db.execute("INSERT INTO fixture VALUES ('old')")
        windows = dict(task='PitoCORE-' + 'a' * 32, owner='fixture', port=8765,
                       launcher=str(install / 'update-launcher.py'), pythonw=str(root / 'base/pythonw.exe'))
        updater.write(install / 'setup.json', dict(task=windows['task'], owner=windows['owner'], corePort=8765))
        job = dict(env=str(env), wheel=wheel.name, size=5, sha256=hashlib.sha256(b'wheel').hexdigest(),
                   config=str(root / 'config.toml'), version='9.0.0', previous='0.3.0', pid=5,
                   port=8765, machine='fixture', windows=windows)
        updater.write(folder / 'job.json', job)
        updater.record(folder, 'updating', 'queued')
        return folder, env, job

    def test_apply_and_recovery_with_fake_task(self):
        from contextlib import closing
        from sqlite3 import connect

        for scenario in ('done', 'install', 'dependencies', 'check', 'start', 'health', 'crash', 'restart crash',
                         'stop', 'rollback restart fails', 'power cut before backup'):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as tmp:
                folder, env, job = self.fixture(Path(tmp))
                calls = []
                started = True

                def task(windows, action):
                    nonlocal started
                    self.assertEqual(windows, job['windows'])
                    calls.append(action)
                    if action == 'prepare':
                        self.assertTrue(Path(windows['launcher']).is_file())
                    if action == 'stop':
                        if scenario == 'stop' and calls.count('stop') == 1:
                            raise ValueError('The task did not stop')
                        started = False
                    if action == 'start':
                        current = (env / 'fixture').read_text()
                        if scenario == 'start' and current == 'new' or scenario == 'rollback restart fails':
                            raise ValueError('The task did not start')
                        started = True
                        if current == 'new':
                            for name in updater.DATABASES:
                                with closing(connect(folder.parent / name)) as db, db:
                                    db.execute("UPDATE fixture SET value = 'new'")

                def command(args, error, **kwargs):
                    self.assertFalse(started)
                    self.assertEqual(Path(args[0]), env / 'Scripts/python.exe')
                    if 'install' in args:
                        self.assertIn('--no-index', args)
                        (env / 'fixture').write_text('new')
                        if scenario == 'crash':
                            raise SystemExit(9)
                    if (scenario == 'install' and 'install' in args or scenario == 'dependencies' and 'pip' in args
                            and 'check' in args or scenario == 'check' and 'pitocore' in args):
                        raise ValueError(error)

                def health(target, old_pid):
                    self.assertTrue(started)
                    self.assertEqual(old_pid, 0)
                    if (env / 'fixture').read_text() == 'new':
                        self.assertEqual(target['version'], job['version'])
                        if scenario == 'health':
                            raise RuntimeError('The core stopped during its startup check')
                        if scenario == 'restart crash':
                            raise SystemExit(9)
                    else:
                        self.assertEqual(target['version'], job['previous'])

                backup = updater.windows_database_copies

                def copies(*args, **kwargs):
                    if scenario == 'power cut before backup' and not kwargs:
                        raise SystemExit(9)
                    return backup(*args, **kwargs)

                with patch.object(updater, 'windows_task', side_effect=task), \
                        patch.object(updater, 'wait_windows_exit'), \
                        patch.object(updater.socket, 'create_connection', side_effect=ConnectionRefusedError), \
                        patch.object(updater, 'execute', side_effect=command), \
                        patch.object(updater, 'health', side_effect=health), \
                        patch.object(updater, 'windows_database_copies', side_effect=copies):
                    if scenario in ('crash', 'restart crash', 'power cut before backup'):
                        with self.assertRaises(SystemExit):
                            updater.main(folder, 'apply')
                        self.assertEqual(updater.status(folder)['state'], 'updating')
                        updater.main(folder, 'recover')
                    else:
                        updater.main(folder, 'apply')
                expected = ('done' if scenario == 'done' else 'failed' if scenario in
                            ('stop', 'rollback restart fails', 'power cut before backup') else 'rolled_back')
                result = updater.status(folder)
                self.assertEqual(result['state'], expected)
                self.assertEqual(bool(result['scratch']), scenario == 'rollback restart fails')
                self.assertEqual(started, scenario != 'rollback restart fails')
                value = 'new' if scenario == 'done' else 'old'
                self.assertEqual((env / 'fixture').read_text(), value)
                for name in updater.DATABASES:
                    with closing(connect(folder.parent / name)) as db:
                        self.assertEqual(db.execute('SELECT value FROM fixture').fetchone()[0], value)

    def test_windows_health_requires_same_instance_machine_and_version(self):
        from contextlib import nullcontext

        for machine, reported, healthy in (('fixture', '9.0.0', True), ('other', '9.0.0', False),
                                           ('fixture', '0.3.0', False)):
            with self.subTest(machine=machine, version=reported), tempfile.TemporaryDirectory() as tmp:
                _, _, job = self.fixture(Path(tmp))
                elapsed = 0

                def sleep(seconds):
                    nonlocal elapsed
                    elapsed += seconds

                response = MagicMock(headers={'X-PitoCORE-Version': reported})
                response.read.return_value = json.dumps({'api': 1, 'machine_id': machine}).encode()
                opener = MagicMock()
                opener.open.return_value = nullcontext(response)
                with patch.object(updater, 'windows_task', return_value='fixture-instance'), \
                        patch.object(updater, 'build_opener', return_value=opener):
                    if healthy:
                        updater.health(job, 0, clock=lambda: elapsed, sleep=sleep, window=2, stable=1)
                    else:
                        with self.assertRaisesRegex(ValueError, 'did not answer'):
                            updater.health(job, 0, clock=lambda: elapsed, sleep=sleep, window=2, stable=1)

    def test_task_launcher_recovers_before_starting_venv(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder, _, job = self.fixture(Path(tmp))
            launcher = Path(job['windows']['launcher'])
            with patch.object(updater, 'windows_task'):
                updater.windows_prepare(folder, job['windows'])

            def recover(path, mode, pythonw):
                self.assertEqual((path, mode, pythonw), (folder, 'recover', job['windows']['pythonw']))
                updater.main(folder, mode)

            with patch.object(updater, 'windows_detach', side_effect=recover) as detach, \
                    patch.object(updater, 'windows_child', return_value=0) as start, \
                    patch.object(updater.time, 'sleep'):
                self.assertEqual(updater.windows_serve(launcher, job['windows']['pythonw']), 0)
            detach.assert_called_once()
            start.assert_called_once()
            self.assertEqual(updater.status(folder)['state'], 'failed')

    @skipUnless(sys.platform in ('linux', 'win32'), 'Uses the shared updater file locks')
    def test_task_launcher_allows_the_workers_requested_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder, _, job = self.fixture(Path(tmp))
            launcher = Path(job['windows']['launcher'])
            with patch.object(updater, 'windows_task'):
                updater.windows_prepare(folder, job['windows'])
            updater.record(folder, 'updating', 'restart')
            with updater.worker_gate(folder), updater.gate(folder / 'restart.lock', True), \
                    patch.object(updater, 'windows_detach') as detach, \
                    patch.object(updater, 'windows_child', return_value=0) as start:
                self.assertEqual(updater.windows_serve(launcher, job['windows']['pythonw']), 0)
            detach.assert_not_called()
            start.assert_called_once()
