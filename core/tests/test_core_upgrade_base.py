import asyncio
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch

from pitocore import VERSION
from pitocore.alerts import Alerts
from pitocore.events import Events
from pitocore.http import CORE
from pitocore.state import State
from test_core_auth import CoreTest


class UpgradeRoutesTests(CoreTest):
    async def test_machine_reports_core_without_changing_metrics_or_hello(self):
        core = self.client.server.app[CORE]
        before = dict(core.metrics.current)
        view = await self.sign_in(await self.register(('view',)))
        platform = 'windows' if sys.platform == 'win32' else 'linux'
        features = ['alert_events', 'alert_settings', 'alerts', 'app_update', 'group', 'jobs', 'remote_screen', 'updates', 'wake'] if platform == 'windows' else [
            'agents', 'alert_events', 'alert_settings', 'alerts', 'backup_store_client', 'backups', 'docker', 'group', 'image_updates', 'jobs',
            'apps', 'logs', 'remedies', 'terminal_windows', 'updates', 'wake']
        features = sorted(features + ['ai_usage', 'alert_context', 'battery', 'diagnostics', 'claude_remote',
                                      'codex_access', 'codex_chat', 'projects'])
        network = [{'name': 'Ethernet', 'mac': '02:00:00:00:00:01', 'wired': True, 'up': True}]
        with patch('pitocore.wake.inventory', return_value=(network, [])):
            self.assertEqual(await self.request('GET', '/machine', headers=view), before | {
                'core': {'version': VERSION, 'platform': platform, 'features': features}, 'network': network})
        self.assertEqual(core.metrics.current, before)
        self.assertEqual(await self.request('GET', '/hello'), {'api': 1, 'machine_id': self.state.machine_id})

    async def test_source_less_job_permissions_audit_and_events(self):
        core = self.client.server.app[CORE]
        view = await self.sign_in(await self.register(('view',)))
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        device_id = await self.register(('view', 'control'))
        control = await self.sign_in(device_id)
        gate = asyncio.Event()

        async def work(job):
            await gate.wait()
            return 0, '\x1b[31mDone\x1b[0m\r\n'

        job = core.jobs.submit(None, 'check', 'core', self.state.device(device_id), work, key=('check', 'core'))
        job_id = job['id']
        pending = core.jobs.tasks[job_id]
        await self.request('GET', '/jobs/' + job_id, 401)
        visible = await self.request('GET', '/jobs/' + job_id, headers=view)
        self.assertEqual(visible, {k: v for k, v in job.items() if k != 'output'})
        self.assertIsNone(visible['source'])
        await self.request('GET', '/docker/jobs/' + job_id, 409 if sys.platform == 'win32' else 404, headers=view)
        gate.set()
        await pending
        done = await self.request('GET', '/jobs/' + job_id, headers=control)
        self.assertEqual((done['state'], done['output']), ('done', 'Done\n'))
        self.assertGreaterEqual(done['finished'], done['started'])
        audit = self.state.audits(1)[0]
        self.assertEqual((audit['action'], audit['target'], audit['result']), ('check', 'core', 'ok'))
        self.assertEqual([event['data'] for _, _, event in core.events.history if event['type'] == 'job'], [
            dict(id=job_id, kind='check', target='core', state=state) for state in ('running', 'done')])

    @unittest.skipUnless(sys.platform == 'linux', 'The legacy Docker job route requires Linux')
    async def test_docker_job_uses_both_routes_and_events(self):
        core = self.client.server.app[CORE]
        control = await self.sign_in(await self.register(('view', 'control')))
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        files = await self.sign_in(await self.register(('view', 'control', 'files')))

        async def work(job):
            return 1, 'Invalid fixture.yml'

        job = core.docker.submit(SimpleNamespace(name='test'), 'project.create', 'fixture.yml', None, work,
                                 key=('file', 'fixture.yml'), file_target='fixture.yml')
        await core.jobs.tasks[job['id']]
        route = '/jobs/' + job['id']
        legacy = await self.request('GET', '/docker' + route, headers=control)
        self.assertEqual(legacy['output'], 'Invalid fixture.yml')
        self.assertEqual(await self.request('GET', route, headers=files), legacy)
        restricted = await self.request('GET', route, headers=control)
        self.assertEqual(restricted['target'], 'Compose project')
        self.assertNotIn('output', restricted)
        frames = [(event['type'], event['data']['target'], event['data']['state'])
                  for _, _, event in core.events.history if event['type'] in ('job', 'docker_job')]
        self.assertEqual(frames, [(kind, target, state) for state in ('running', 'failed') for kind, target in (
            ('job', 'Compose project'), ('docker_job', 'fixture.yml'))])

    async def test_close_audits_job_queued_before_it_can_run(self):
        core = self.client.server.app[CORE]

        async def work(job):
            self.fail('Work started during shutdown')

        job = core.jobs.submit(None, 'check', 'core', None, work, key=('check', 'core'))
        await core.jobs.close()
        self.assertEqual(core.jobs.job(job['id'], True)['state'], 'failed')
        self.assertEqual(self.state.audits(1)[0]['result'], 'cancelled')

    async def test_alert_route_and_snapshot(self):
        core = self.client.server.app[CORE]
        view = await self.sign_in(await self.register(('view',)))
        await self.request('GET', '/alerts', 401)
        self.assertEqual(await self.request('GET', '/alerts', headers=view), {'active': [], 'recent': [], 'latest': None, 'mute_until': None})
        async with self.client.ws_connect('/api/v1/events', headers=view) as socket:
            reset = await socket.receive_json(timeout=2)
            self.assertEqual(reset['data']['alerts'], {'active': [], 'latest': None, 'mute_until': None})
            await core.alerts.set('cpu', 'machine', 'warning', 'CPU usage is high', {'percent': 91})
            alert = (await core.alerts.active())[0]
            async with asyncio.timeout(2):
                while (frame := await socket.receive_json())['type'] != 'alerts':
                    pass
            self.assertEqual(frame['data'], {'active': [alert], 'latest': None, 'mute_until': None})
        await core.alerts.clear('cpu', 'machine')
        self.assertEqual(await self.request('GET', '/alerts', headers=view), {
            'active': [], 'latest': alert['id'], 'mute_until': None, 'recent': [alert | {'ended': self.now}]})


class AlertStorageTests(IsolatedAsyncioTestCase):
    async def test_alert_survives_restart_and_only_changes_on_changed_data(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            state, events = State(path), Events(None)
            now = 1000
            try:
                alerts = Alerts(state, events, lambda: now)
                await alerts.start()
                await alerts.set('disk', 'machine', 'warning', 'Disk usage is high', {'a': 1, 'b': 2})
                original, = await alerts.active()
                count = events.counter
                now += 1
                await alerts.set('disk', 'machine', 'warning', 'Disk usage is high', {'b': 2, 'a': 1})
                self.assertEqual(events.counter, count)
                await alerts.set('disk', 'machine', 'error', 'Disk is almost full', {'percent': 98})
                changed = original | dict(level='error', message='Disk is almost full', data={'percent': 98})
                self.assertEqual(await alerts.active(), [changed])
                self.assertEqual(events.counter, count + 1)
            finally:
                state.close()

            state, events = State(path), Events(None)
            try:
                alerts = Alerts(state, events, lambda: now)
                await alerts.start()
                self.assertEqual(events.snapshots['alerts'][1]['active'], [changed])
                self.assertEqual(await alerts.active(), [changed])
                await alerts.clear('disk', 'machine')
                await alerts.clear('disk', 'machine')
                self.assertEqual(await alerts.active(), [])
                self.assertEqual(await alerts.recent(10), [changed | {'ended': now}])
                self.assertEqual(events.counter, 2)
                await alerts.set('disk', 'machine', 'info', 'Disk usage rose again', {})
                self.assertNotEqual((await alerts.active())[0]['id'], original['id'])
            finally:
                state.close()

    async def test_retention_and_recent_limit(self):
        with tempfile.TemporaryDirectory() as folder:
            state = State(Path(folder))
            try:
                alerts = Alerts(state, Events(None))
                for index in range(501):
                    await alerts.set('disk', str(index), 'info', 'Disk usage changed', {})
                    await alerts.clear('disk', str(index))
                recent = await alerts.recent(501)
                self.assertEqual([row['target'] for row in recent], [str(i) for i in range(500, 0, -1)])
                snapshot = await alerts.snapshot()
                self.assertEqual(snapshot, {'active': [], 'recent': recent[:200], 'latest': recent[0]['id'], 'mute_until': None})
            finally:
                state.close()
