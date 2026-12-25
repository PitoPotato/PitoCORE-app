import asyncio
import os
import shlex
import sys
import tempfile
import unittest
from contextlib import asynccontextmanager
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch
from urllib.parse import quote
from uuid import uuid4

from aiohttp import WSMsgType, WSServerHandshakeError, web

from pitocore.auth import SESSION_IDLE, UNLOCK_IDLE
from pitocore.config import Config
from pitocore.errors import ApiError
from pitocore.files import Files
from pitocore.process import run
from pitocore.state import State
from pitocore.terminal import SCOPE, Terminal, shell_path
from test_core_auth import CoreTest


class TerminalStartTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.files = Files(Config(self.root / 'private', roots=(self.root,)))

    async def test_periodic_snapshot_batches_sessions_and_panes_without_starting_tmux(self):
        runner = AsyncMock(return_value=(0, 's\t$1\t1\t0\t1\t2\t3\tdemo\n'
                                           'p\t$1\t@0\t%0\t0\t0\t1\t1\t0\t0\t2\t0\t0\t4\tmain\tmain\t/\tclaude'))
        terminal = Terminal(self.files, runner=runner)
        sessions, panes = await terminal.event_snapshot()
        self.assertEqual(sessions[0]['id'], '$1')
        self.assertEqual((panes[0]['id'], panes[0]['server']), ('%0', 3))
        runner.assert_awaited_once()
        command = runner.await_args.args
        self.assertIn('-N', command)
        self.assertEqual(command[command.index(';') + 1], 'list-panes')
        runner.return_value = 1, 'no server running'
        self.assertEqual(await terminal.event_snapshot(), ([], []))

    def runner(self, scope_failure=None, mouse_failure=None):
        calls, sessions = [], []

        async def fake(*args, **kwargs):
            calls.append(args)
            if 'show-options' in args:
                return (0, 'on') if sessions else (1, 'no server running on fixture socket')
            if 'new-session' in args:
                if args[0] == 'systemd-run':
                    if scope_failure == 'missing':
                        raise ApiError(503, 'unavailable', 'Fixture systemd-run unavailable')
                    if scope_failure == 'bus':
                        return 1, 'Failed to connect to bus: fixture error'
                    if scope_failure == 'other':
                        return 1, 'Fixture tmux error'
                name = args[args.index('-s') + 1]
                sessions.append(name)
                return 0, f'${len(sessions)}'
            if 'set-option' in args:
                if mouse_failure == 'timeout':
                    raise ApiError(504, 'timeout', 'Fixture tmux timed out')
                if mouse_failure == 'spawn':
                    raise OSError('Fixture tmux could not be started')
                return (1, 'Fixture mouse option error') if mouse_failure else (0, '')
            return 0, '\n'.join(f'${i}\t1\t0\t1\t1\t100\t{name}' for i, name in enumerate(sessions, 1))

        return calls, fake

    async def test_first_create_uses_a_scope_and_concurrent_create_joins_it(self):
        calls, runner = self.runner()
        terminal = Terminal(self.files, runner=runner)
        sessions = await asyncio.gather(*(terminal.create(name, str(self.root)) for name in ('first', 'second')))
        self.assertEqual({entry['name'] for entry in sessions}, {'first', 'second'})
        starts = [args for args in calls if 'new-session' in args]
        self.assertEqual(starts[0][:6], ('systemd-run', '--scope', '--user', '--quiet', '--collect', 'tmux'))
        self.assertEqual(starts[1][:3], ('tmux', '-N', '-u'))
        self.assertEqual(len(starts), 2)

    async def test_scope_fallback_is_limited_to_unavailable_scopes(self):
        for failure in ('missing', 'bus', 'other'):
            with self.subTest(failure=failure):
                calls, runner = self.runner(failure)
                terminal = Terminal(self.files, runner=runner)
                if failure == 'other':
                    with self.assertRaises(ApiError):
                        await terminal.create('fixture', str(self.root))
                else:
                    await terminal.create('fixture', str(self.root))
                starts = [args[0] for args in calls if 'new-session' in args]
                self.assertEqual(starts, ['systemd-run'] if failure == 'other' else ['systemd-run', 'tmux'])

    async def test_mouse_is_set_only_on_the_created_session_and_is_best_effort(self):
        for failure in (None, 'exit', 'timeout', 'spawn'):
            with self.subTest(failure=failure):
                calls, runner = self.runner(mouse_failure=failure)
                terminal = Terminal(self.files, runner=runner)
                session = await terminal.create('fixture', str(self.root))
                self.assertEqual(session['id'], '$1')
                settings = [args for args in calls if 'set-option' in args]
                self.assertEqual(settings, [('tmux', '-N', '-u', 'set-option', '-t', '$1', 'mouse', 'on')])

    async def test_attach_passes_features_to_the_tmux_client(self):
        terminal = Terminal(self.files, ('tmux', '-L', 'fixture'))
        pty = SimpleNamespace(openpty=lambda: (3, 4))
        system = SimpleNamespace(environ=os.environ, close=Mock(), set_blocking=Mock())
        spawn = AsyncMock(return_value=SimpleNamespace(returncode=0))
        with (patch.dict(sys.modules, {'pty': pty}), patch('pitocore.terminal.os', system),
              patch('pitocore.terminal.resize'), patch('pitocore.terminal.asyncio.create_subprocess_exec', spawn)):
            async with terminal.client('$1', 80, 24) as master:
                self.assertEqual(master, 3)
        self.assertEqual(spawn.await_args.args, (sys.executable, '-m', 'pitocore.terminal',
                                                'tmux', '-L', 'fixture', '-N', '-u', '-T', 'RGB,clipboard,sync',
                                                'attach-session', '-t', '$1'))


class ScriptedTerminal:
    instance = (100, 200)

    async def check(self, session):
        return self.instance

    @asynccontextmanager
    async def client(self, session, cols, rows):
        yield None

    async def relay(self, master, ws, authorize):
        async for msg in ws:
            if msg.data == 'finish':
                return 4004
            if msg.data == 'fail':
                self.failure_for_test('fixture private exception text')
            check = await authorize(None if msg.data == 'watch' else msg.data)
            await ws.send_json({'accepted': check})
        return 1000

    @staticmethod
    def failure_for_test(detail):
        raise RuntimeError(detail)


class TerminalProtocolTests(CoreTest):
    def app_options(self):
        self.terminal = ScriptedTerminal()
        return {'terminal': self.terminal}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.device = await self.register()
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)
        self.ws = await self.client.ws_connect('/api/v1/terminal/sessions/1/attach', headers=self.headers)
        self.addAsyncCleanup(self.ws.close)

    async def activity(self, activity, accepted):
        await self.ws.send_str(activity)
        self.assertEqual(await self.ws.receive_json(timeout=2), {'accepted': accepted})

    async def closed(self, code):
        message = await self.ws.receive(timeout=3)
        self.assertEqual((message.type, message.data), (WSMsgType.CLOSE, code))

    async def test_output_touches_session_and_never_unlock(self):
        for _ in range(3):
            self.now += SESSION_IDLE // 2
            await self.activity('output', True)
            await self.activity('input', False)
        await self.unlock(self.device, self.headers)
        await self.activity('input', True)
        self.now += SESSION_IDLE
        await self.ws.send_str('watch')
        await self.closed(4001)

    async def test_explicit_lock_closes_old_socket_even_after_immediate_unlock(self):
        await self.request('POST', '/auth/lock', 204, headers=self.headers)
        await self.unlock(self.device, self.headers)
        await self.ws.send_str('watch')
        await self.closed(4003)

    async def test_sign_out_and_tmux_exit_have_distinct_codes(self):
        second = await self.client.ws_connect('/api/v1/terminal/sessions/1/attach', headers=self.headers)
        self.addAsyncCleanup(second.close)
        await second.send_str('finish')
        message = await second.receive(timeout=2)
        self.assertEqual((message.type, message.data), (WSMsgType.CLOSE, 4004))
        await self.request('DELETE', '/auth/session', 204, headers=self.headers)
        await self.ws.send_str('watch')
        await self.closed(4001)

    async def test_relay_failure_has_code_and_sanitized_frames(self):
        with self.assertLogs('pitocore.http', level='ERROR') as logs:
            await self.ws.send_str('fail')
            await self.closed(1011)
        log = '\n'.join(logs.output)
        self.assertRegex(log, r'test_core_terminal\.py:[0-9]+ in failure_for_test')
        self.assertNotIn('fixture private exception text', log)
        self.assertNotIn(str(Path(__file__).resolve()), log)

    async def test_reconnect_grants_read_only_for_sixty_seconds(self):
        self.now += UNLOCK_IDLE
        await self.activity('output', True)
        await self.ws.close()
        self.now += 59
        self.ws = await self.client.ws_connect('/api/v1/terminal/sessions/$1/attach', headers=self.headers)
        self.addAsyncCleanup(self.ws.close)
        await self.activity('input', False)
        await self.activity('output', True)
        await self.ws.close()
        self.now += 60
        with self.assertRaises(WSServerHandshakeError) as denied:
            await self.client.ws_connect('/api/v1/terminal/sessions/$1/attach', headers=self.headers)
        self.assertEqual(denied.exception.status, 403)

    async def test_reconnect_ticket_cannot_follow_a_reused_tmux_id(self):
        self.now += UNLOCK_IDLE
        await self.activity('output', True)
        await self.ws.close()
        self.terminal.instance = (101, 200)
        with self.assertRaises(WSServerHandshakeError) as denied:
            await self.client.ws_connect('/api/v1/terminal/sessions/$1/attach', headers=self.headers)
        self.assertEqual(denied.exception.status, 403)


@unittest.skipUnless(sys.platform == 'linux', 'Exercises the Unix descriptor relay')
class NoticeTests(CoreTest):
    def app_options(self):
        class ClientWithoutOutput(ScriptedTerminal):
            relay = Terminal.relay
            relay_io = staticmethod(Terminal.relay_io)

        return {'terminal': ClientWithoutOutput()}

    async def test_actual_relay_sends_one_lock_notice_and_one_unlock_notice(self):
        device = await self.register()
        headers = await self.sign_in(device)
        await self.unlock(device, headers)
        loop = asyncio.get_running_loop()
        # A PTY with no output. Expired input never reaches os.write.
        with patch.object(loop, 'add_reader'), patch.object(loop, 'remove_reader'):
            async with self.client.ws_connect('/api/v1/terminal/sessions/$1/attach', headers=headers,
                                              autoping=False) as ws:
                self.now += UNLOCK_IDLE
                await ws.send_bytes(b'dropped')
                self.assertEqual(await ws.receive_json(timeout=10), {'locked': True})
                await ws.send_bytes(b'dropped again')
                # The pong shows that the relay processed the second input while it was still locked.
                await ws.ping(b'locked')
                pong = await ws.receive(timeout=10)
                self.assertEqual((pong.type, pong.data), (WSMsgType.PONG, b'locked'))
                await self.unlock(device, headers)
                self.assertEqual(await ws.receive_json(timeout=10), {'locked': False})
                await ws.ping(b'unlocked')
                pong = await ws.receive(timeout=10)
                self.assertEqual((pong.type, pong.data), (WSMsgType.PONG, b'unlocked'))


@unittest.skipUnless(sys.platform == 'linux', 'Linux PTYs and a real tmux server on a dedicated socket')
class TerminalTests(CoreTest):
    def app_options(self):
        self.tmux = ('tmux', '-L', f'pitocore-test-{os.getpid()}-{uuid4().hex}', '-f', '/dev/null')
        return {'terminal': Terminal(Files(self.config), self.tmux)}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.addAsyncCleanup(self.kill_test_server)
        self.device = await self.register()
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)
        with patch.dict(os.environ, {'SHELL': '/bin/sh'}):
            created = await self.request('POST', '/terminal/sessions', 201, headers=self.headers,
                                         json={'path': str(self.root), 'name': 'integration'})
        self.session_id = created['id']
        code, output = await run(*self.tmux, 'set-option', '-t', self.session_id, 'status', 'off')
        self.assertEqual(code, 0, output)
        self.attach_path = f"/api/v1/terminal/sessions/{created['id']}/attach"

    async def kill_test_server(self):
        await run(*self.tmux, 'kill-server', timeout=5)

    async def attach(self, **options):
        ws = await self.client.ws_connect(self.attach_path, headers=self.headers, **options)
        self.addAsyncCleanup(ws.close)
        return ws

    async def expect(self, ws, *texts):
        buffered = bytearray()
        async with asyncio.timeout(8):
            while not all(text in buffered for text in texts):
                msg = await ws.receive()
                self.assertEqual(msg.type, WSMsgType.BINARY, (msg.type, msg.data))
                buffered.extend(msg.data)
                if len(buffered) > 131072:
                    del buffered[:-65536]

    async def test_client_colour_and_sync_leave_server_and_owner_session_options_alone(self):
        async def options(*args):
            code, output = await run(*self.tmux, 'show-options', *args)
            self.assertEqual(code, 0, output)
            return output.strip()

        watched = (('-sv', 'set-clipboard'), ('-s', 'terminal-features'), ('-gv', 'mouse'))
        server_options = [await options(*args) for args in watched]
        self.assertEqual(server_options[-1], 'off')
        code, owner = await run(*self.tmux, 'new-session', '-d', '-s', 'owner', '-P', '-F', '#{session_id}')
        self.assertEqual(code, 0, owner)
        owner = owner.strip()
        owner_options = await options('-t', owner)

        created = await self.request('POST', '/terminal/sessions', 201, headers=self.headers,
                                     json={'path': str(self.root), 'name': 'core-mouse'})
        self.assertEqual(await options('-v', '-t', created['id'], 'mouse'), 'on')
        async with self.client.ws_connect(f'/api/v1/terminal/sessions/{owner}/attach', headers=self.headers) as ws:
            await ws.send_bytes(b"printf '\\033[2J\\033[H\\033[38;2;17;93;151m%s%s\\033[0m\\n' TRUE COLOUR\n")
            await self.expect(ws, b'\x1b[38;2;17;93;151m', b'\x1b[?2026h', b'\x1b[?2026l')

        self.assertEqual([await options(*args) for args in watched], server_options)
        self.assertEqual(await options('-t', owner), owner_options)
        self.assertEqual(await options('-Av', '-t', owner, 'mouse'), 'off')

    async def test_vietnamese_and_resize(self):
        ws = await self.attach()
        await ws.send_bytes(b"stty -echo; printf '\\n%s%s\\n' PITO READY; read -r line; "
                            b"printf '\\nRECEIVED:%s\\n' \"$line\"\n")
        await self.expect(ws, b'PITOREADY')
        await ws.send_bytes('Tiếng Việt\n'.encode())
        await self.expect(ws, 'RECEIVED:Tiếng Việt'.encode())
        await ws.send_json({'cols': 111, 'rows': 39})
        async with asyncio.timeout(8):
            while True:
                code, output = await run(*self.tmux, 'display-message', '-p', '#{pane_width} #{pane_height}')
                if code == 0 and output.strip() == '111 39':
                    break
                await asyncio.sleep(0.05)
        await ws.send_bytes(b"printf '\\nSIZE:'; stty size\n")
        await self.expect(ws, b'SIZE:39 111')

    async def test_pane_upload_pastes_a_shell_argument_without_enter(self):
        ready, captured = self.root / 'ready', self.root / 'pasted'
        fixture = self.root / 'receive.py'
        fixture.write_text("""
import os
import sys
import tty
from pathlib import Path

tty.setraw(0)
Path(sys.argv[1]).touch()
with open(sys.argv[2], 'wb', buffering=0) as output:
    while data := os.read(0, 4096):
        output.write(data)
""", encoding='utf-8')
        code, output = await run(*self.tmux, 'display-message', '-p', '-t', self.session_id, '#{pane_id}')
        self.assertEqual(code, 0, output)
        pane = output.strip()
        code, output = await run(*self.tmux, 'respawn-pane', '-k', '-t', pane, sys.executable, str(fixture),
                                 str(ready), str(captured))
        self.assertEqual(code, 0, output)
        async with asyncio.timeout(5):
            while not ready.exists():
                await asyncio.sleep(0.02)
        name = "Tiếng Việt ' \"\ndòng cuối\n"
        self.state.run('UPDATE devices SET permissions=? WHERE id=?', '["view","files"]', self.device)
        with patch.object(Path, 'home', return_value=self.root):
            params = {'pane': pane, 'name': name}
            await self.request('PUT', '/files/content', 403, headers=self.headers, params=params, data=b'upload')
            self.assertFalse((self.root / 'Downloads').exists())
            self.state.run('UPDATE devices SET permissions=? WHERE id=?', '["view","files","terminal"]', self.device)
            entry = await self.request('PUT', '/files/content', 201, headers=self.headers, params=params, data=b'upload')
        self.assertTrue(entry['pasted'], entry)
        path = self.root / 'Downloads' / 'PitoCORE' / name
        self.assertEqual(Path(entry['path']), path)
        self.assertEqual(path.read_bytes(), b'upload')
        expected = shell_path(str(path)).encode('utf-8')
        async with asyncio.timeout(5):
            while not captured.exists() or captured.stat().st_size < len(expected):
                await asyncio.sleep(0.02)
        pasted = captured.read_text('utf-8')
        self.assertNotIn('\n', pasted)
        self.assertNotIn('\r', pasted)
        code, output = await run('/bin/bash', '-c', 'printf "%s" ' + pasted)
        self.assertEqual((code, output), (0, str(path)))

    async def test_disconnect_and_reconnect_preserves_program(self):
        first = await self.attach()
        await first.send_bytes(b"sh -c 'stty -echo; printf \"\\n%s%s\\n\" PITO WAITING; "
                               b"read -r line; printf \"\\nSURVIVED:%s\\n\" \"$line\"'\n")
        await self.expect(first, b'PITOWAITING')
        await first.close()
        second = await self.attach()
        await second.send_bytes(b'again\n')
        await self.expect(second, b'SURVIVED:again')

    async def test_tmux_client_reports_recent_keyboard_input(self):
        from pitocore.http import CORE

        ws = await self.attach()
        async with asyncio.timeout(4):
            while True:
                code, output = await run(*self.tmux, 'list-clients', '-t', self.session_id,
                                         '-F', '#{client_created}')
                if code == 0 and output.strip():
                    break
                await asyncio.sleep(0.03)
        # tmux can report timestamps in whole seconds. Separate creation from input.
        await asyncio.sleep(1.05)
        await ws.send_bytes(b"printf '\\n%s%s\\n' KEY BOARD\n")
        await self.expect(ws, b'KEYBOARD')
        self.assertTrue(await self.client.server.app[CORE].terminal.recent_input(self.session_id))

    async def test_revoke_from_separate_connection_closes_socket(self):
        ws = await self.attach()
        await ws.send_bytes(b"printf '\\n%s%s\\n' PITO ATTACHED\n")
        await self.expect(ws, b'PITOATTACHED')

        def revoke():
            state = State(self.config.data_dir)
            try:
                return state.revoke(self.device)
            finally:
                state.close()

        self.assertTrue(await asyncio.to_thread(revoke))
        async with asyncio.timeout(3):
            while True:
                msg = await ws.receive()
                if msg.type == WSMsgType.CLOSE:
                    self.assertEqual(msg.data, 4001)
                    break
                self.assertEqual(msg.type, WSMsgType.BINARY)
        await self.request('GET', '/terminal/sessions', 401, headers=self.headers)

    async def test_real_pty_keeps_showing_output_but_refuses_expired_input(self):
        ws = await self.attach(autoping=False)
        await ws.send_bytes(b"stty -echo; printf '\\n%s%s\\n' PITO READY; read -r line; "
                            b"printf '\\nACCEPTED:%s\\n' \"$line\"; read -r line\n")
        await self.expect(ws, b'PITOREADY')
        self.now += UNLOCK_IDLE
        await ws.send_bytes(b'should-be-dropped\n')
        await ws.ping(b'input-barrier')
        noticed = pong = False
        async with asyncio.timeout(3):
            while not (noticed and pong):
                msg = await ws.receive()
                if msg.type == WSMsgType.TEXT:
                    self.assertEqual(msg.json(), {'locked': True})
                    self.assertFalse(noticed)
                    noticed = True
                elif msg.type == WSMsgType.PONG:
                    self.assertEqual(msg.data, b'input-barrier')
                    pong = True
                else:
                    self.assertEqual(msg.type, WSMsgType.BINARY)
        target = self.session_id
        code, output = await run(*self.tmux, 'display-message', '-p', '-t', target, '#{pane_tty}')
        self.assertEqual(code, 0, output)

        def emit():
            with open(output.strip(), 'wb', buffering=0) as tty:
                tty.write(b'\nEXTERNAL-OUTPUT\n')

        await asyncio.to_thread(emit)
        await self.expect(ws, b'EXTERNAL-OUTPUT')
        await self.unlock(self.device, self.headers)
        self.assertEqual(await ws.receive_json(timeout=2), {'locked': False})
        await ws.send_bytes(b'allowed\n')
        await self.expect(ws, b'ACCEPTED:allowed')
        await self.request('POST', '/auth/lock', 204, headers=self.headers)
        async with asyncio.timeout(3):
            while (msg := await ws.receive()).type == WSMsgType.BINARY:
                pass
        self.assertEqual((msg.type, msg.data), (WSMsgType.CLOSE, 4003))

    async def test_real_tmux_session_exit_has_close_code(self):
        ws = await self.attach()
        await ws.send_bytes(b"printf '\\n%s%s\\n' PITO READY\n")
        await self.expect(ws, b'PITOREADY')
        code, output = await run(*self.tmux, 'kill-session', '-t', self.session_id)
        self.assertEqual(code, 0, output)
        async with asyncio.timeout(3):
            while (msg := await ws.receive()).type == WSMsgType.BINARY:
                pass
        self.assertEqual((msg.type, msg.data), (WSMsgType.CLOSE, 4004))

    async def test_real_window_pane_management_scrollback_and_confirms_busy_end(self):
        session = '/terminal/sessions/' + self.session_id
        await self.request('PATCH', session, 204, headers=self.headers, json={'name': 'renamed'})
        created = await self.request('POST', session + '/windows', 201, headers=self.headers,
                                     json={'name': 'tools', 'path': str(self.root)})
        window = session + '/windows/' + created['id']
        await self.request('PATCH', window, 204, headers=self.headers, json={'name': 'work'})
        await self.request('POST', window + '/select', 204, headers=self.headers)
        listed = (await self.request('GET', session + '/windows', headers=self.headers))['windows']
        selected = next(w for w in listed if w['active'])
        self.assertEqual((selected['id'], selected['title'], selected['folder']),
                         (created['id'], 'work', str(self.root)))
        original = (await self.request('GET', window + '/panes', headers=self.headers))['panes'][0]['id']
        original_path = window + '/panes/' + quote(original, safe='')
        split = await self.request('POST', original_path + '/split', 201, headers=self.headers,
                                   json={'path': str(self.root), 'direction': 'horizontal'})
        pane = window + '/panes/' + quote(split['id'], safe='')
        await self.request('POST', pane + '/rename', 204, headers=self.headers, json={'title': 'work pane'})
        panes = (await self.request('GET', window + '/panes', headers=self.headers))['panes']
        self.assertEqual(next(p for p in panes if p['id'] == split['id'])['title'], 'work pane')
        await self.request('POST', pane + '/select', 204, headers=self.headers)
        await self.request('POST', pane + '/zoom', 204, headers=self.headers)
        listed = (await self.request('GET', session + '/windows', headers=self.headers))['windows']
        self.assertTrue(next(w for w in listed if w['id'] == created['id'])['zoomed'])

        for name, code in (('fake-codex', "print('\\x1b[31mCODEX_FIXTURE\\x1b[0m', flush=True)"),
                           ('fake-claude', "import time\nprint('CLAUDE_RUNNING', flush=True)\ntime.sleep(30)")):
            program = self.root / name
            program.write_text('#!/usr/bin/env python3\n' + code + '\n', encoding='utf-8')
            program.chmod(0o700)
        ws = await self.attach()
        await ws.send_bytes((shlex.quote(str(self.root / 'fake-codex')) + '\n').encode())
        await self.expect(ws, b'CODEX_FIXTURE')
        capture = await self.request('GET', pane + '/scrollback', headers=self.headers, params={'lines': 100})
        self.assertIn('CODEX_FIXTURE', capture['text'])
        self.assertNotIn('\033', capture['text'])
        await self.request('DELETE', pane, 204, headers=self.headers)
        await self.request('DELETE', window, 204, headers=self.headers)
        await ws.send_bytes((shlex.quote(str(self.root / 'fake-claude')) + '\n').encode())
        await self.expect(ws, b'CLAUDE_RUNNING')
        result = await self.request('DELETE', session, 409, headers=self.headers)
        self.assertEqual(result['error']['code'], 'confirm_name')
        await self.request('DELETE', session, 204, headers=self.headers, json={'confirm': 'renamed'})

    async def test_slow_reader_backpressures_real_pty(self):
        stalled, release = asyncio.Event(), asyncio.Event()
        sends = []
        original = web.WebSocketResponse.send_bytes

        async def slow_send(ws, data, *args, **kwargs):
            sends.append(len(data))
            stalled.set()
            await release.wait()
            return await original(ws, data, *args, **kwargs)

        with patch.object(web.WebSocketResponse, 'send_bytes', slow_send):
            ws = await self.attach()
            try:
                await ws.send_bytes(b"printf '\\n%s%s\\n' PITO SLOW_READER\n")
                await asyncio.wait_for(stalled.wait(), 3)
                await self.request('GET', '/hello')
                await asyncio.sleep(0.1)
                self.assertEqual(len(sends), 1)
                self.assertLessEqual(sends[0], 32768)
            finally:
                release.set()
            await self.expect(ws, b'PITOSLOW_READER')

    async def test_remote_session_is_found_by_its_marker_and_read_after_its_end(self):
        terminal = Terminal(Files(self.config), self.tmux)
        session = await terminal.create('remote', str(self.root), ('sh', '-c', 'echo ready; read line; echo "got $line"'),
                                        remote='marker')
        self.assertEqual(await terminal.remote_screen('other'), (None, ''))
        async with asyncio.timeout(5):
            while 'ready' not in (await terminal.remote_screen('marker'))[1]:
                await asyncio.sleep(.05)
        self.assertEqual((await terminal.remote_screen('marker'))[0], session['id'])
        await run(*self.tmux, 'send-keys', '-t', session['id'], 'words', 'Enter')
        async with asyncio.timeout(5):
            while (found := await terminal.remote_screen('marker'))[0]:
                await asyncio.sleep(.05)
        self.assertIn('got words', found[1])
        self.assertEqual(await terminal.remote_screen('marker'), (None, ''))
        await terminal.create('remote', str(self.root), ('sleep', '30'), remote='again')
        await terminal.remote_screen('again', stop=True)
        self.assertEqual([row['name'] for row in await terminal.sessions()], ['integration'])


@unittest.skipUnless(sys.platform == 'linux', 'Linux systemd user scopes and transient test service')
class TerminalScopeIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_stopping_the_service_leaves_its_tmux_server_running(self):
        try:
            code, _ = await run(*SCOPE, 'true', timeout=5)
        except ApiError:
            code = 1
        if code:
            self.skipTest('A working systemd user manager is required for the scope integration test')
        socket = 'pitocore-test-' + uuid4().hex
        service = socket + '.service'
        tmux = ('tmux', '-L', socket, '-f', '/dev/null')
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        core = Path(__file__).resolve().parents[1]
        self.addAsyncCleanup(run, *tmux, 'kill-server', timeout=5)
        self.addAsyncCleanup(run, 'systemctl', '--user', 'stop', service, timeout=5)
        worker = '''
import asyncio
import sys
from pathlib import Path
from pitocore.config import Config
from pitocore.files import Files
from pitocore.terminal import Terminal

async def main():
    root = Path(sys.argv[1])
    terminal = Terminal(Files(Config(root / 'private', roots=(root,))), ('tmux', '-L', sys.argv[2], '-f', '/dev/null'))
    await terminal.create('survivor', str(root))
    await asyncio.Event().wait()

asyncio.run(main())
'''
        code, output = await run('systemd-run', '--user', '--quiet', '--unit=' + service,
                                 '--working-directory=' + str(core), sys.executable, '-c', worker,
                                 str(root), socket, timeout=5)
        self.assertEqual(code, 0, output)
        async with asyncio.timeout(10):
            while True:
                code, output = await run(*tmux, 'display-message', '-p', '-t', 'survivor', '#{pid}', timeout=2)
                if code == 0:
                    break
                await asyncio.sleep(0.1)
        cgroup = Path(f'/proc/{int(output)}/cgroup').read_text()
        self.assertIn('.scope', cgroup)
        self.assertNotIn(service, cgroup)
        code, output = await run('systemctl', '--user', 'stop', service, timeout=5)
        self.assertEqual(code, 0, output)
        code, output = await run(*tmux, 'has-session', '-t', 'survivor', timeout=2)
        self.assertEqual(code, 0, output)
