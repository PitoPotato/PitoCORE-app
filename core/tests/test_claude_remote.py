import sys
from unittest.mock import patch

from pitocore import codex_rpc
from pitocore.claude_remote import ClaudeRemote, classify
from pitocore.http import CORE
from test_core_auth import CoreTest


class FakeTerminal:
    """Only launching and observing are possible. No terminal input API."""
    def __init__(self, files):
        self.files = files
        self.running = {}
        self.calls = []
        self.observations = []
        self.screen = ''

    async def create(self, name, folder, command, *, remote):
        self.calls.append(command)
        self.running[remote] = '$1'
        return {'id': '$1'}

    async def remote_screen(self, marker, stop=False):
        if stop:
            self.running.pop(marker, None)
        return self.running.get(marker), self.screen

    async def remote_screens(self, markers):
        self.observations.append(set(markers))
        return {marker: await self.remote_screen(marker) for marker in markers}


class Remote(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.core = self.client.server.app[CORE]
        self.remote = self.core.remote
        self.terminal = self.remote.terminal = FakeTerminal(self.core.files)
        self.headers = await self.sign_in(device := await self.register(('agents',)))
        await self.unlock(device, self.headers)
        self.signed = True
        self.probes = 0

        async def fake(program, *args):
            self.assertEqual(program, 'fixture')
            self.assertIn(args, [('--version',), ('auth', 'status')])
            self.probes += 1
            value = ('2.1.358 (Claude Code)' if args == ('--version',) else
                     '{"loggedIn": true, "account": "not for the app"}' if self.signed else '{"loggedIn": false}')
            return await codex_rpc.spawn(sys.executable, '-c', 'print(' + repr(value) + ')')

        self.enterContext(patch('pitocore.claude_remote.executable', return_value='fixture'))
        self.enterContext(patch('pitocore.claude_remote.spawn', fake))

    async def change(self, on):
        await self.request('PUT', '/claude/remote', 204, headers=self.headers,
                           json={'folder': str(self.root), 'on': on})

    async def current(self):
        result = await self.request('GET', '/claude/remote', headers=self.headers)
        self.assertNotIn('not for the app', str(result))
        self.assertEqual(result['version'], '2.1.358')
        return result['folders'][0]

    async def test_screen_and_ownership(self):
        await self.change(True)
        self.assertEqual(self.terminal.calls, [('fixture', 'remote-control')])
        self.assertEqual((await self.current())['state'], 'starting')
        self.assertEqual(self.probes, 2)
        menu = ('Trust this folder?\n\n❯ No, cancel\n  Yes, I trust this folder\n\nenter to confirm · esc to cancel\n\n')
        for text in ('Trust example? [y/N]', 'Enable Remote Control? (y/n)', 'Error: Workspace not trusted.', menu):
            self.terminal.screen = text
            self.assertEqual((await self.current())['state'], 'needs_answer')
        self.terminal.screen = 'Open https://claude.ai/code?session=fixture'
        row = await self.current()
        self.assertEqual((row['state'], row['terminal'], row['url']), ('on', '$1', self.terminal.screen[5:]))
        self.assertEqual(classify('https://claude.ai/code.fake'), ('starting', None))
        self.assertEqual(classify('https://claude.ai.fake/code'), ('starting', None))
        self.assertEqual(classify('Error: You must be logged in to use Remote Control.')[0], 'needs_sign_in')
        again = ClaudeRemote(self.config, self.state, self.terminal)
        await again.status(background=True)
        self.assertEqual(len(self.terminal.calls), 1)
        self.terminal.running['another'] = '$2'
        await self.change(False)
        self.assertEqual((await self.current())['state'], 'off')
        self.assertEqual(self.terminal.running, {'another': '$2'})
        self.assertIsNone(self.state.audits(1)[0]['target'])

    async def test_persistent_delays_and_no_answers(self):
        await self.change(True)
        for count, delay in enumerate((60, 300, 900, 900), 1):
            self.terminal.running.clear()
            self.assertEqual((await self.remote.status())['folders'][0]['state'], 'failed')
            self.now += delay - 1
            await self.remote.status(background=True)
            self.assertEqual(len(self.terminal.calls), count)
            self.now += 1
            await self.remote.status(background=True)
            self.assertEqual(len(self.terminal.calls), count + 1)
        self.terminal.screen = 'Trust test? [y/N]'
        await self.remote.status(background=True)
        self.terminal.running.clear()
        self.terminal.screen = ''
        self.now += 3600
        await self.remote.status(background=True)
        self.assertEqual(len(self.terminal.calls), 5)
        self.assertEqual((await self.remote.status())['folders'][0]['state'], 'needs_answer')

    async def test_steady_folders_share_a_read_every_fifteen_seconds(self):
        await self.change(True)
        other = self.root / 'other'
        other.mkdir()
        await self.remote.change({'folder': str(other), 'on': True})
        self.terminal.screen = 'Open https://claude.ai/code?session=fixture'
        rows = (await self.remote.status())['folders']
        self.assertEqual([row['state'] for row in rows], ['on', 'on'])
        markers = {row['marker'] for row in self.remote.rows.values()}
        self.assertEqual(self.terminal.observations, [markers])
        self.now += 5
        await self.remote.status(background=True)
        self.assertEqual((await self.remote.status())['folders'], rows)
        self.assertEqual(self.terminal.observations, [markers])
        self.now += 10
        await self.remote.status(background=True)
        self.assertEqual(self.terminal.observations, [markers, markers])

    async def test_sign_in_and_outside_root(self):
        self.signed = False
        await self.change(True)
        self.assertEqual((await self.current())['state'], 'needs_sign_in')
        await self.request('PUT', '/claude/remote', 403, headers=self.headers,
                           json={'folder': str(self.root.parent), 'on': True})
        self.now += 3600
        await self.remote.status(background=True)
        self.assertFalse(self.terminal.calls)
