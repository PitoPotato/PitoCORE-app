import re
from urllib.parse import quote
from unittest.mock import patch

from pitocore.files import Files
from pitocore.terminal import Terminal
from test_core_auth import CoreTest


class TmuxFixture:
    def __init__(self):
        self.calls = []
        self.panes = [
            ('$1', '@2', '%3', 0, 0, 1, 1, 0, 0, 110, 0, '', 45, 'first', 'pane title', '/fixture', 'bash'),
            ('$1', '@4', '%5', 1, 0, 0, 1, 0, 0, 120, 0, '', 46, 'second', 'pane title', '/fixture', 'bash'),
            ('$9', '@8', '%7', 0, 0, 1, 1, 0, 0, 130, 0, '', 99, 'foreign', 'title', '/fixture', 'bash'),
        ]

    async def __call__(self, *argv, **options):
        self.calls.append((argv, options))
        if '-F' in argv:
            pattern = argv[argv.index('-F') + 1]
            if any(':' in value for value in re.findall(r'#\{s/([^/]+)/', pattern)):
                raise AssertionError('A colon inside a tmux modifier pattern terminates the modifier')
        if 'list-sessions' in argv:
            return 0, '$1\t2\t0\t10\t12\t1234\tfixture\n$9\t1\t0\t11\t11\t1234\tother\n'
        if 'list-panes' in argv:
            session = argv[argv.index('-t') + 1] if '-t' in argv else None
            return 0, '\n'.join('\t'.join(map(str, row)) for row in self.panes if session in (None, row[0]))
        if 'new-window' in argv:
            return 0, '@10\n'
        if 'split-window' in argv:
            return 0, '%11\n'
        if 'capture-pane' in argv:
            return 0, 'discard\nfirst\nsecond\x07\nthird\n'
        return 0, ''


class ManagementTests(CoreTest):
    def app_options(self):
        self.tmux = TmuxFixture()
        return {'terminal': Terminal(Files(self.config), runner=self.tmux, clock=lambda: self.now)}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.device = await self.register()
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)
        self.session = '/terminal/sessions/$1'
        self.window = self.session + '/windows/@2'
        self.pane = self.window + '/panes/' + quote('%3', safe='')

    async def call(self, method, path, status=200, **options):
        return await self.request(method, path, status, headers=self.headers, **options)

    async def test_window_and_pane_actions_use_live_ids(self):
        windows = (await self.call('GET', self.session + '/windows'))['windows']
        self.assertEqual([(w['id'], w['title'], w['folder'], w['program']) for w in windows],
                         [('@2', 'first', '/fixture', 'bash'), ('@4', 'second', '/fixture', 'bash')])
        panes = (await self.call('GET', self.window + '/panes'))['panes']
        self.assertEqual([p['id'] for p in panes], ['%3'])
        await self.call('PATCH', self.session, 204, json={'name': 'renamed'})
        await self.call('POST', self.session + '/windows', 201, json={'name': 'new', 'path': str(self.root)})
        await self.call('PATCH', self.window, 204, json={'name': 'renamed-window'})
        await self.call('POST', self.window + '/select', 204)
        result = await self.call('POST', self.pane + '/split', 201,
                                 json={'path': str(self.root), 'direction': 'horizontal'})
        self.assertEqual(result, {'id': '%11'})
        await self.call('POST', self.pane + '/rename', 204, json={'title': 'Pane title'})
        await self.call('POST', self.pane + '/select', 204)
        await self.call('POST', self.pane + '/zoom', 204)
        await self.call('DELETE', self.pane, 204)
        await self.call('DELETE', self.window, 204)
        audit = (await self.call('GET', '/audit'))['entries']
        self.assertEqual([(entry['action'], entry['target'], entry['result']) for entry in audit[:2]],
                         [('terminal.window.close', '@2 first', 'ok'), ('terminal.pane.close', '%3 pane title', 'ok')])
        commands = [argv[3:] if argv[1] == '-N' else argv[2:] for argv, _ in self.tmux.calls]
        for expected in (('rename-session', '-t', '$1', '--', 'renamed'),
                         ('rename-window', '-t', '@2', '--', 'renamed-window'),
                         ('select-window', '-t', '$1:@2'), ('select-pane', '-t', '%3'),
                         ('select-pane', '-t', '%3', '-T', 'Pane title'),
                         ('resize-pane', '-Z', '-t', '%3'), ('kill-pane', '-t', '%3'), ('kill-window', '-t', '@2')):
            index = commands.index(expected)
            self.assertTrue(set(commands[index - 1]) & {'list-panes', 'list-sessions'})
        result = await self.call('GET', self.pane + '/scrollback?lines=3')
        self.assertEqual(result, {'text': 'first\nsecond\nthird', 'more': True})
        await self.call('GET', self.pane + '/scrollback?lines=5001', 400)

    async def test_foreign_and_disappeared_targets_are_refused(self):
        await self.call('POST', self.session + '/windows/@8/select', 404)
        await self.call('DELETE', self.window + '/panes/%257', 404)
        await self.call('DELETE', self.session + '/windows/%2D%17', 404)
        self.tmux.panes.pop(0)
        await self.call('POST', self.pane + '/zoom', 404)
        self.assertTrue(all(set(argv) & {'list-sessions', 'list-panes'} for argv, _ in self.tmux.calls))

    async def test_ending_a_busy_session_requires_its_current_name(self):
        with patch('pitocore.terminal.running_program', return_value=True):
            result = await self.call('DELETE', self.session, 409, json={'confirm': 'wrong'})
            self.assertEqual(result['error']['code'], 'confirm_name')
            await self.call('DELETE', self.session, 204, json={'confirm': 'fixture'})
        with patch('pitocore.terminal.running_program', return_value=False):
            await self.call('DELETE', self.session, 204)
        audit = (await self.call('GET', '/audit'))['entries']
        self.assertEqual([(entry['action'], entry['target'], entry['result']) for entry in audit[:3]],
                         [('terminal.end', '$1 fixture', result) for result in ('ok', 'ok', 'confirm_name')])
        self.tmux.panes.pop(1)
        for victim in (self.pane, self.window):
            result = await self.call('DELETE', victim, 409)
            self.assertEqual(result['error']['code'], 'last_window')

    async def test_bell_and_finished_attention(self):
        output = await self.call('GET', '/terminal/sessions')
        self.assertIsNone(output['sessions'][0]['attention'])
        row = list(self.tmux.panes[0])
        row[-1] = 'fixture-program'
        self.tmux.panes[0] = tuple(row)
        await self.call('GET', '/terminal/sessions')
        row[-1] = 'bash'
        row[8] = 1
        self.tmux.panes[0] = tuple(row)
        self.now += 3
        output = await self.call('GET', '/terminal/sessions')
        self.assertEqual(output['sessions'][0]['attention'], {'kind': 'bell', 'since': 110})
        row[8] = 0
        self.tmux.panes[0] = tuple(row)
        self.now += 3
        output = await self.call('GET', '/terminal/sessions')
        self.assertEqual(output['sessions'][0]['attention'], {'kind': 'finished', 'since': self.now - 3})
