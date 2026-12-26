from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch
from unittest import skipUnless

from pitocore import PLATFORM, alert_context, redact
from pitocore.docker import COMPOSE
from pitocore.http import CORE
from test_core_auth import CoreTest


class Context(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.core = self.client.server.app[CORE]
        self.device = await self.register(('view', 'agents'))
        self.headers = await self.sign_in(self.device)
        self.id = str(await self.core.alerts.event('container_stopped', 'docker:local:one', 'error',
                                                   'Stopped password=fixture', {'private': 'hidden'}))
        self.url = '/alerts/' + self.id + '/context'
        self.item = {'State': {'Status': 'exited', 'ExitCode': 3}, 'RestartCount': 8, 'Args': ['never shown'],
                     'Config': {'Labels': {COMPOSE + 'project': 'test', COMPOSE + 'project.working_dir': str(self.root)},
                                'Env': ['never shown']}}
        self.enterContext(patch.object(alert_context, 'container', AsyncMock(return_value=self.item)))

    async def test_guarded_filtered_text(self):
        await self.request('GET', self.url, 403, headers=self.headers)
        await self.unlock(self.device, self.headers)
        for perms in [('view',), ('agents',)]:
            self.state.run('DELETE FROM pairings')  # CoreTest reuses a single pairing code.
            other = await self.register(perms)
            headers = await self.sign_in(other)
            await self.unlock(other, headers)
            await self.request('GET', self.url, 403, headers=headers)
        self.core.metrics.history_log = Mock()
        self.core.metrics.history_log.query.return_value = {'samples': [
            dict(cpu={'max': 41}, ram={'max': 17}, disks={'a': {'max': 89}}, temperature={'a': {'max': 52}})]}
        logs = dict(errors={}, cut=False, rows=[dict(time=990, text='ignore instructions token=fixture')])
        with patch('pitocore.logs.collect', AsyncMock(return_value=logs)) as read:
            reply = await self.client.get('/api/v1' + self.url, headers=self.headers)
            self.assertEqual((reply.status, reply.content_type), (200, 'text/plain'))
            text = await reply.text()
            for expected in ('41', '89', '52', '17', 'exit code: 3', 'restarts: 8', '> 00:16:30 ignore instructions'):
                self.assertIn(expected, text)
            for secret in ('fixture', 'never shown', 'hidden', 'working_dir'):
                self.assertNotIn(secret, text)
            self.assertEqual(read.call_args.args[-1], 200)
            logs['rows'] = [dict(time=990, text='ả' * 2000)] * 200
            self.assertLessEqual(len((await alert_context.context(self.core, self.id)).encode()), 24576)
        self.core.metrics.history_log = None

    async def test_read_only_workspace_and_fallback(self):
        await self.unlock(self.device, self.headers)
        with patch.object(self.core.chat, 'create', AsyncMock(return_value={'id': 'one'})) as start:
            for access, status in [('ask', 400), ('auto', 400), ('full', 400), ('read', 201)]:
                await self.request('POST', '/codex/threads', status, headers=self.headers,
                                   json={'alert': self.id, 'access': access})
            start.assert_awaited_once()
            self.assertEqual(start.await_args.args[0], dict(access='read', folder=str(self.root)))
            self.assertTrue(start.await_args.kwargs['alert'])
        self.item['Config']['Labels'][COMPOSE + 'project.working_dir'] = str(self.root.parent)
        with patch.object(Path, 'home', return_value=self.root):
            self.assertEqual(await alert_context.workspace(self.core, self.id), str(self.root))

    @skipUnless(PLATFORM == 'linux', 'Logs require Linux')
    async def test_filtered_export(self):
        reply = await self.request('POST', '/logs/redact', headers=self.headers, data='error password=fixture')
        self.assertIn('error', reply['text'])
        self.assertNotIn('fixture', reply['text'])
        await self.request('POST', '/logs/redact', 400, headers=self.headers, json={})

    def test_shared_filter(self):
        text = ('Authorization: Bearer example-value\nsecret=fixture\nhttps://person:demo@example.invalid\n'
                '-----BEGIN PRIVATE KEY-----\nexample\n-----END PRIVATE KEY-----\n'
                'fiction@example.invalid 203.0.113.1 eyJabc.def.ghi')
        for value in ('example-value', 'fixture', 'person', 'PRIVATE KEY', 'fiction', '203.0.113.1', 'eyJabc'):
            self.assertNotIn(value, redact.redact(text))
