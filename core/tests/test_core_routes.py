import asyncio
import re
import time
from contextlib import ExitStack
from dataclasses import replace
from pathlib import Path
from unittest import TestCase
from unittest.mock import Mock, patch

from aiohttp import WSServerHandshakeError, web

from pitocore.auth import digest
from pitocore.http import Core, ROUTES
from test_core_auth import CoreTest, signature

# Each API path must have an explicit decision, also for public and session-only routes.
EXPECTED = {
    ('GET', '/hello'): None,
    ('POST', '/pair'): None,
    ('POST', '/pair/status'): None,
    ('POST', '/auth/challenge'): None,
    ('POST', '/auth/session'): None,
    ('POST', '/auth/unlock'): 'session',
    ('POST', '/auth/lock'): 'session',
    ('DELETE', '/auth/session'): 'session',
    ('GET', '/group'): 'view',
    ('POST', '/group'): 'view',
    ('PUT', '/devices/me/keys'): 'session',
    ('DELETE', '/devices/{id}'): 'terminal',
    ('PUT', '/join/{id}'): 'terminal',
    ('POST', '/join/{id}'): None,
    ('GET', '/join/{id}'): None,
    ('GET', '/machine'): 'view',
    ('GET', '/machine/screen'): 'control',
    ('GET', '/machine/history'): 'view',
    ('GET', '/battery'): 'view', ('PUT', '/battery/shutdown'): 'control',
    ('POST', '/battery/shutdown/cancel'): 'control',
    ('GET', '/machine/processes'): 'view',
    ('POST', '/wake'): 'control',
    ('GET', '/monitor'): 'view',
    ('GET', '/alerts'): 'view',
    ('GET', '/diagnostics'): 'control',
    ('GET', '/remedies'): 'view',
    ('PUT', '/remedies'): 'control',
    ('GET', '/remedies/disk/preview'): 'control',
    ('GET', '/alerts/{id}/context'): 'agents',
    ('POST', '/alerts/test'): 'view',
    ('GET', '/alerts/settings'): 'view',
    ('PUT', '/alerts/settings'): 'control',
    ('GET', '/updates'): 'view',
    ('POST', '/updates/check'): 'view',
    ('GET', '/updates/app/{platform}'): 'view',
    ('POST', '/updates/app'): 'control',
    ('POST', '/updates/core'): 'control',
    ('GET', '/jobs/{id}'): 'view',
    ('GET', '/services'): 'view',
    ('GET', '/logs'): 'view',
    ('POST', '/logs/redact'): 'view',
    ('GET', '/logs/live'): 'view',
    ('GET', '/services/{id}/logs'): 'view',
    ('POST', '/services/{id}/{action}'): 'control',
    ('GET', '/apps'): 'view',
    ('POST', '/apps/{id}'): 'control',
    ('GET', '/docker'): 'view',
    ('GET', '/docker/containers'): 'view',
    ('GET', '/docker/stats'): 'view',
    ('GET', '/docker/updates'): 'view',
    ('POST', '/docker/updates/check'): 'control',
    ('PUT', '/docker/updates/settings'): 'control',
    ('GET', '/docker/containers/{id}'): 'view',
    ('POST', '/docker/containers/{id}/update'): 'control',
    ('POST', '/docker/containers/{id}/{action}'): 'control',
    ('PATCH', '/docker/containers/{id}'): 'control',
    ('DELETE', '/docker/containers/{id}'): 'control',
    ('POST', '/docker/{source}/containers'): 'control',
    ('POST', '/docker/{source}/projects/{name}/{action}'): 'control',
    ('POST', '/docker/{source}/projects'): 'control',
    ('GET', '/docker/{source}/{resource}'): 'view',
    ('DELETE', '/docker/{source}/{resource}/{id}'): 'control',
    ('POST', '/docker/{source}/images'): 'control',
    ('GET', '/docker/{source}/usage'): 'view',
    ('POST', '/docker/{source}/prune'): 'control',
    ('GET', '/docker/jobs/{id}'): 'view',
    ('GET', '/backups'): 'files',
    ('POST', '/backups/repositories'): 'control',
    ('POST', '/backups/repositories/{id}/confirm'): 'control',
    ('POST', '/backups/repositories/{id}/password'): 'control',
    ('DELETE', '/backups/repositories/{id}'): 'control',
    ('POST', '/backups/plans'): 'control',
    ('PUT', '/backups/plans/{id}'): 'control',
    ('DELETE', '/backups/plans/{id}'): 'control',
    ('POST', '/backups/plans/{id}/run'): 'control',
    ('POST', '/backups/plans/{id}/cancel'): 'control',
    ('GET', '/backups/repositories/{id}/snapshots'): 'files',
    ('GET', '/backups/repositories/{id}/snapshots/{snapshot}/files'): 'files',
    ('POST', '/backups/repositories/{id}/snapshots/{snapshot}/restore'): 'control',
    ('GET', '/backup-store'): 'view',
    ('POST', '/backup-store/clients'): 'control',
    ('DELETE', '/backup-store/clients/{id}'): 'control',
    ('POST', '/backup-store/{id}/'): 'backup_store',
    ('DELETE', '/backup-store/{id}/'): 'backup_store',
    ('HEAD', '/backup-store/{id}/config'): 'backup_store',
    ('GET', '/backup-store/{id}/config'): 'backup_store',
    ('POST', '/backup-store/{id}/config'): 'backup_store',
    ('GET', '/backup-store/{id}/{kind}/'): 'backup_store',
    ('HEAD', '/backup-store/{id}/{kind}/{name}'): 'backup_store',
    ('GET', '/backup-store/{id}/{kind}/{name}'): 'backup_store',
    ('POST', '/backup-store/{id}/{kind}/{name}'): 'backup_store',
    ('DELETE', '/backup-store/{id}/{kind}/{name}'): 'backup_store',
    ('GET', '/files/places'): 'files',
    ('GET', '/files/list'): 'files',
    ('GET', '/files/search'): 'files',
    ('GET', '/files/text'): 'files',
    ('PUT', '/files/text'): 'files',
    ('PATCH', '/files/item'): 'files',
    ('DELETE', '/files/item'): 'files',
    ('GET', '/files/content'): 'files',
    ('PUT', '/files/content'): 'files',
    ('POST', '/files/folder'): 'files',
    ('GET', '/ports'): 'ports',
    ('GET', '/ports/{port}/tunnel'): 'ports',
    ('GET', '/terminal/sessions'): 'terminal',
    ('POST', '/terminal/sessions'): 'terminal',
    ('PATCH', '/terminal/sessions/{id}'): 'terminal',
    ('DELETE', '/terminal/sessions/{id}'): 'terminal',
    ('GET', '/terminal/sessions/{id}/attach'): 'terminal',
    ('GET', '/terminal/sessions/{id}/windows'): 'terminal',
    ('POST', '/terminal/sessions/{id}/windows'): 'terminal',
    ('PATCH', '/terminal/sessions/{id}/windows/{window}'): 'terminal',
    ('DELETE', '/terminal/sessions/{id}/windows/{window}'): 'terminal',
    ('POST', '/terminal/sessions/{id}/windows/{window}/select'): 'terminal',
    ('GET', '/terminal/sessions/{id}/windows/{window}/panes'): 'terminal',
    ('POST', '/terminal/sessions/{id}/windows/{window}/panes/{pane}/{action}'): 'terminal',
    ('DELETE', '/terminal/sessions/{id}/windows/{window}/panes/{pane}'): 'terminal',
    ('GET', '/terminal/sessions/{id}/windows/{window}/panes/{pane}/scrollback'): 'terminal',
    ('GET', '/codex'): 'agents',
    ('GET', '/codex/threads'): 'agents',
    ('POST', '/codex/threads'): 'agents',
    ('GET', '/codex/threads/{id}'): 'agents',
    ('PATCH', '/codex/threads/{id}'): 'agents',
    ('POST', '/codex/threads/{id}/messages'): 'agents',
    ('POST', '/codex/threads/{id}/stop'): 'agents',
    ('POST', '/codex/threads/{id}/requests/{request}'): 'agents',
    ('GET', '/codex/threads/{id}/events'): 'agents',
    ('GET', '/claude/remote'): 'agents',
    ('PUT', '/claude/remote'): 'agents',
    ('GET', '/agents/installed'): 'agents',
    ('POST', '/agents/start'): 'agents',
    ('GET', '/agents/sessions'): 'agents',
    ('GET', '/agents/recent'): 'agents',
    ('GET', '/agents/requests'): 'agents',
    ('POST', '/agents/requests/{id}'): 'agents',
    ('GET', '/agents/usage'): 'agents',
    ('GET', '/projects'): 'agents',
    ('PUT', '/projects'): 'agents',
    ('GET', '/events'): 'view',
    ('GET', '/audit'): 'view',
}


def canonical(path):
    return web.DynamicResource(path).canonical if '{' in path else path


class ApiDocumentationTests(TestCase):
    def test_each_route_has_a_documentation_row(self):
        path = Path(__file__).resolve().parents[2] / 'docs' / 'core-api.md'
        documented = re.findall(r'^\| `([A-Z]+) (/[^`]+)` \|', path.read_text(encoding='utf-8'), re.MULTILINE)
        self.assertCountEqual(documented, [(method, canonical(path)) for method, path, _, _ in ROUTES])


class RouteTests(CoreTest):
    def app_options(self):
        # Probes replace handlers only. All middleware, auth and routing run normally.
        async def reached(core, request):
            return web.json_response({'handler_reached': True})

        stack = ExitStack()
        self.addCleanup(stack.close)
        for _, _, _, handler in ROUTES:
            stack.enter_context(patch.object(Core, handler, reached))
        stack.enter_context(patch.object(Core, 'windows_unsupported', reached))
        return {}

    def identity(self, permissions, unlocked):
        data = self.pairing(permissions)
        hashed = digest(data['secret'])
        self.auth.pair(**data)
        device = self.state.approve_pairing(hashed)
        nonce = self.auth.challenge()
        token, row = self.auth.open(device, nonce, signature(self.key, 'session', self.state.machine_id, nonce))
        if unlocked:
            nonce = self.auth.challenge()
            self.auth.unlock(digest(token), row, nonce, signature(self.unlock_key, 'unlock', self.state.machine_id, nonce))
        self.state.run('DELETE FROM pairings WHERE secret_hash=?', hashed)
        return {'Authorization': 'Bearer ' + token}

    async def test_each_routes_permissions_locked_and_unlocked(self):
        self.assertEqual({(method, canonical(path)): permission for method, path, permission, _ in ROUTES}, EXPECTED)
        router = self.client.server.app.router
        self.assertEqual({(route.method, route.resource.canonical) for route in router.routes()},
                         {(method, '/api/v1' + path) for method, path in EXPECTED})
        identities = {(perm, unlocked): self.identity((perm,), unlocked)
                      for perm in ('view', 'control', 'files', 'terminal', 'agents', 'ports')
                      for unlocked in (False, True)}
        for (method, path), permission in EXPECTED.items():
            # The answer handler checks unlock separately for allow.
            locked_answer = path in ('/agents/requests/{id}', '/codex/threads/{id}/requests/{request}')
            target = '$1'
            if path.startswith(('/services', '/docker/containers')):
                target = 'docker%3Alocal%3Aapp'
            elif path.startswith(('/jobs', '/docker/jobs')):
                target = 'a' * 32
            if path.startswith(('/backups', '/backup-store')):
                target = 'a' * 32
            path = path.format(id=target, request='test', window='@2', pane='%253', action='restart', port=8080,
                               source='local', name='a' * 64 if permission == 'backup_store' else 'example',
                               resource='volumes', snapshot='a' * 64, kind='data', platform='android')
            if permission == 'backup_store':
                # Basic-only access is exercised against the real store in its integration tests.
                await self.request(method, path, 404, headers=identities['view', True])
                continue
            if permission is None:
                result = await self.request(method, path)
                self.assertTrue(result['handler_reached'])
                continue
            await self.request(method, path, 401)
            for (perm, unlocked), headers in identities.items():
                with self.subTest(method=method, path=path, permission=perm, unlocked=unlocked):
                    if permission == 'session' or perm == permission and (permission == 'view' or unlocked or locked_answer):
                        self.assertTrue((await self.request(method, path, headers=headers))['handler_reached'])
                    else:
                        result = await self.request(method, path, 403, headers=headers)
                        self.assertEqual(result['error']['code'], 'locked' if perm == permission else 'not_permitted')


class ProxyTests(CoreTest):
    def settings(self):
        return replace(super().settings(), tailscale_user='fixture-login')

    async def test_identity_is_checked_on_every_request_including_websocket(self):
        matching = {'Tailscale-User-Login': 'Fixture-Login'}
        await self.request('GET', '/hello', 403)
        await self.request('GET', '/hello', 403, headers={'Tailscale-User-Login': 'wrong'})
        await self.request('GET', '/hello', 403,
                           headers=[('Tailscale-User-Login', 'Fixture-Login'), ('Tailscale-User-Login', 'wrong')])
        await self.request('GET', '/hello', headers=matching)
        await self.request('GET', '/audit', 401, headers=matching)
        with self.assertRaises(WSServerHandshakeError) as denied:
            await self.client.ws_connect('/api/v1/terminal/sessions/1/attach',
                                         headers=dict(matching, Origin='null'))
        self.assertEqual(denied.exception.status, 403)

    async def test_public_requests_are_bounded(self):
        async def hello():
            async with self.client.get('/api/v1/hello', headers={'Tailscale-User-Login': 'fixture-login'}) as response:
                await response.read()
                return response.status

        # The budget refills with time, so a busy computer could let every request through.
        with patch('pitocore.http.time', Mock(wraps=time, monotonic=Mock(return_value=time.monotonic()))):
            statuses = await asyncio.gather(*(hello() for _ in range(60)))
        self.assertIn(200, statuses)
        self.assertIn(429, statuses)


class FailureTests(CoreTest):
    def app_options(self):
        def inner_failure():
            raise RuntimeError('fixture private exception text')

        async def hello(core, request):
            inner_failure()

        self.enterContext(patch.object(Core, 'hello', hello))
        return {}

    async def test_unexpected_http_error_logs_only_sanitized_stack_locations(self):
        with self.assertLogs('pitocore.http', level='ERROR') as records:
            async with self.client.get('/api/v1/hello') as response:
                self.assertEqual(response.status, 500)
                self.assertEqual(await response.text(), 'Internal Server Error')
        log = '\n'.join(records.output)
        self.assertRegex(log, r'test_core_routes\.py:[0-9]+ in inner_failure')
        self.assertNotIn('fixture private exception text', log)
        self.assertNotIn(__file__, log)
