import asyncio
import sys
import unittest
from contextlib import contextmanager
from unittest.mock import patch

from aiohttp import WSMsgType

from pitocore.auth import UNLOCK_IDLE
from pitocore.config import Config
from pitocore.http import CORE
from pitocore.state import State
from pitocore.terminal import TERMINAL_REPLACED
from pitocore.terminal_windows import MAX_BYTES
from test_core_auth import CoreTest


@unittest.skipUnless(sys.platform == 'win32', 'Exercises Windows file handles')
class WindowsDriveRoutes(CoreTest):
    def settings(self):
        self.configured = self.root / 'configured'
        self.configured.mkdir()
        return Config(self.root / 'private', roots=(self.configured,), update_source='')

    async def test_places_and_paths_follow_local_choice_without_a_write_route(self):
        from pitocore.codex_chat import folder
        from pitocore.errors import ApiError

        self.enterContext(patch('pitocore.files.fixed_drives', return_value=(self.root, self.configured)))
        device = await self.register(('view', 'files', 'control'))
        headers = await self.sign_in(device)
        await self.unlock(device, headers)
        places = '/files/places'
        query = {'path': str(self.root / 'example.txt')}
        (self.root / 'example.txt').write_text('fixture')
        configured = {'places': [str(self.configured)]}
        self.assertEqual(await self.request('GET', places, headers=headers), configured)
        await self.request('PUT', places, 405, headers=headers, json={'all': True})
        await self.request('GET', '/files/text', 403, headers=headers, params=query)
        files = self.client.server.app[CORE].files
        local = State(self.config.data_dir)
        self.addCleanup(local.close)
        local.set_all_drives(True)
        self.assertEqual(await self.request('GET', places, headers=headers),
                         {'places': [str(self.configured), str(self.root)]})
        self.assertEqual((await self.request('GET', '/files/text', headers=headers, params=query))['text'], 'fixture')
        self.assertEqual(folder(files, str(self.root)), str(self.root))
        download = files.download

        @contextmanager
        def disable_after_open(raw, reveal):
            with download(raw, reveal) as opened:
                local.set_all_drives(False)
                yield opened

        with patch.object(files, 'download', disable_after_open):
            response = await self.request('GET', '/files/content', 403, headers=headers, params=query)
            self.assertEqual(response['error']['code'], 'outside')
        self.assertEqual(await self.request('GET', places, headers=headers), configured)
        await self.request('GET', '/files/text', 403, headers=headers, params=query)
        with self.assertRaises(ApiError) as error:
            folder(files, str(self.root))
        self.assertEqual(error.exception.code, 'outside')


@unittest.skipUnless(sys.platform == 'win32', 'Uses Windows ConPTY and process jobs')
class WindowsTerminalRoutes(CoreTest):
    async def start_terminal(self):
        device = await self.register(('view', 'control', 'files', 'terminal'))
        headers = await self.sign_in(device)
        await self.unlock(device, headers)
        session = await self.request('POST', '/terminal/sessions', 201, headers=headers,
                                     json={'name': 'fixture', 'path': str(self.root), 'shell': 'powershell'})
        return device, headers, session['id']

    async def attach(self, session, headers):
        socket = await self.client.ws_connect(f'/api/v1/terminal/sessions/{session}/attach', headers=headers)
        self.addAsyncCleanup(socket.close)
        return socket

    async def expect_close(self, socket, code):
        async with asyncio.timeout(5):
            while (message := await socket.receive()).type in (WSMsgType.BINARY, WSMsgType.TEXT):
                pass
        self.assertEqual((message.type, message.data), (WSMsgType.CLOSE, code))

    async def test_lock_reconnect_and_revoke(self):
        device, headers, session = await self.start_terminal()
        socket = await self.attach(session, headers)
        self.now += UNLOCK_IDLE
        await socket.close()
        socket = await self.attach(session, headers)
        await socket.send_bytes(b'x')
        async with asyncio.timeout(5):
            while (message := await socket.receive()).type == WSMsgType.BINARY:
                pass
        self.assertEqual(message.json(), {'locked': True})
        await self.unlock(device, headers)
        await self.request('POST', '/auth/lock', 204, headers=headers)
        await self.expect_close(socket, 4003)

        await self.unlock(device, headers)
        socket = await self.attach(session, headers)
        self.assertTrue(self.state.revoke(device))
        await self.expect_close(socket, 4001)

    async def test_slow_attachment_does_not_stop_output_drain(self):
        _, headers, session = await self.start_terminal()
        socket = await self.attach(session, headers)
        await socket.send_bytes(
            b"1..6500 | ForEach-Object { [Console]::WriteLine('o' * 360) }; "
            b"[Console]::WriteLine('PITO-' + 'DONE')\r"
        )
        terminal = self.client.server.app[CORE].terminal
        running = terminal.active[session]
        async with asyncio.timeout(25):
            while True:
                with running.lock:
                    if b'PITO-DONE' in running.buffer.data:
                        self.assertLessEqual(len(running.buffer.data), MAX_BYTES)
                        self.assertGreater(running.buffer.start, 0)
                        break
                await asyncio.sleep(0.025)

    async def test_second_device_replaces_an_attached_device(self):
        _, first, session = await self.start_terminal()
        old = await self.attach(session, first)
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        device = await self.register(('view', 'terminal'))
        second = await self.sign_in(device)
        await self.unlock(device, second)
        new = await self.attach(session, second)
        await self.expect_close(old, TERMINAL_REPLACED)
        await new.send_bytes(b"[Console]::WriteLine('PITO-' + 'TAKEN')\r")
        data = bytearray()
        async with asyncio.timeout(10):
            while b'PITO-TAKEN' not in data:
                message = await new.receive()
                self.assertEqual(message.type, WSMsgType.BINARY)
                data.extend(message.data)
