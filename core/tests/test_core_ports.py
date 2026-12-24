import asyncio
import os
import socket
import sys
import unittest
from contextlib import nullcontext
from types import SimpleNamespace as NS
from unittest.mock import AsyncMock, patch

import psutil
from aiohttp import WSCloseCode, WSMsgType, WSServerHandshakeError

from pitocore import ports
from pitocore.auth import UNLOCK_IDLE
from pitocore.http import CORE
from test_core_auth import CoreTest


class ListenerTests(unittest.IsolatedAsyncioTestCase):
    def test_owner_must_be_readable_and_same_user_and_specific_bind_wins(self):
        entries = [
            ('127.0.0.1', 8100, 1), ('0.0.0.0', 8101, 1),
            ('127.0.0.1', 8102, 2), ('0.0.0.0', 8102, 1),
            ('127.0.0.1', 8103, None), ('0.0.0.0', 8104, 3),
            ('127.0.0.2', 8105, 1), ('127.0.0.1', 8106, 1),
            ('127.0.0.1', 8107, 1), ('127.0.0.1', 8107, 2),
            ('::1', 8109, 1), ('::', 8110, 1),
            ('::1', 8111, 2), ('::', 8111, 1),
            ('::2', 8112, 1), ('::ffff:127.0.0.1', 8113, 1),
            ('::1', 8114, 1), ('::', 8106, 1),
            ('::1', 8115, 2), ('0.0.0.0', 8115, 1),
            ('127.0.0.1', 8116, 2), ('::1', 8116, 1),
        ]
        sockets = [NS(laddr=(ip, port), pid=pid, status=psutil.CONN_LISTEN) for ip, port, pid in entries]
        sockets.append(NS(laddr=('127.0.0.1', 8108), pid=1, status=psutil.CONN_ESTABLISHED))

        def process(pid):
            if pid == 3:
                raise psutil.AccessDenied(pid)
            return NS(oneshot=nullcontext, uids=lambda: NS(real=10 * pid, effective=10 * pid),
                      create_time=lambda: 123, name=lambda: 'fixture')

        with (patch.object(os, 'getuid', return_value=10, create=True),
              patch.object(os, 'geteuid', return_value=10, create=True),
              patch.object(psutil, 'net_connections', return_value=sockets) as scan,
              patch.object(psutil, 'Process', side_effect=process)):
            self.assertEqual(ports.listeners({8106, 8114}), {
                8100: (1, 123, 'fixture', '127.0.0.1'), 8101: (1, 123, 'fixture', '127.0.0.1'),
                8109: (1, 123, 'fixture', '::1'), 8110: (1, 123, 'fixture', '::1'),
                8115: (1, 123, 'fixture', '127.0.0.1'),
            })
            scan.assert_called_once_with(kind='tcp')

    @unittest.skipUnless(sys.platform == 'linux', 'psutil Linux listener ownership and process UIDs')
    async def test_real_same_user_listeners_on_loopback_and_all_addresses(self):
        local = await asyncio.start_server(lambda *_: None, '127.0.0.1', 0)
        wildcard = await asyncio.start_server(lambda *_: None, '0.0.0.0', 0)
        async with local, wildcard:
            local_port, wide_port = (server.sockets[0].getsockname()[1] for server in (local, wildcard))
            result = await asyncio.to_thread(ports.listeners, {local_port})
            self.assertNotIn(local_port, result)
            self.assertEqual(result[wide_port][0], os.getpid())
            self.assertEqual(result[wide_port][2], psutil.Process().name())

    async def test_slow_tcp_and_device_each_stop_their_direction_at_one_frame(self):
        draining, sending = asyncio.Event(), asyncio.Event()

        async def wait_for_tcp():
            draining.set()
            await asyncio.Future()

        async def wait_for_device(_):
            sending.set()
            await asyncio.Future()

        class WebSocket:
            async def __aiter__(self):
                while True:
                    yield NS(type=WSMsgType.BINARY, data=b'from device')

            send_bytes = AsyncMock(side_effect=wait_for_device)

        ws = WebSocket()
        auth = AsyncMock(return_value=(0, 60))
        reader = NS(read=AsyncMock(return_value=b'from TCP'))
        written = []
        writer = NS(write=written.append, drain=wait_for_tcp)
        events = NS(authorization=asyncio.Event())
        task = asyncio.create_task(ports.relay(ws, reader, writer, auth, events))
        try:
            await asyncio.wait_for(asyncio.gather(draining.wait(), sending.wait()), 2)
            await asyncio.sleep(0)
            self.assertEqual(written, [b'from device'])
            reader.read.assert_awaited_once_with(ports.FRAME)
            ws.send_bytes.assert_awaited_once_with(b'from TCP')
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)


@unittest.skipUnless(sys.platform == 'linux', 'The port tunnel routes require Linux')
class TunnelTests(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.device = await self.register(('view', 'ports'))
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)
        self.peers = set()
        self.server = await asyncio.start_server(self.echo, '127.0.0.1', 0)
        self.port = self.server.sockets[0].getsockname()[1]
        self.addAsyncCleanup(self.close_server)
        self.scan = self.enterContext(patch('pitocore.ports.listeners', return_value={
            self.port: (1, 123, 'fixture-echo', '127.0.0.1')
        }))
        self.core = self.client.server.app[CORE]

    async def echo(self, reader, writer):
        self.peers.add(writer)
        try:
            while data := await reader.read(ports.FRAME):
                if data == b'close-peer':
                    break
                writer.write(data)
                await writer.drain()
        finally:
            self.peers.discard(writer)
            writer.close()
            await writer.wait_closed()

    async def close_server(self):
        self.server.close()
        await self.server.wait_closed()
        for writer in tuple(self.peers):
            writer.close()

    async def tunnel(self, headers=None):
        ws = await self.client.ws_connect(f'/api/v1/ports/{self.port}/tunnel', headers=headers or self.headers)
        self.addAsyncCleanup(ws.close)
        return ws

    async def closed(self, ws, code):
        self.assertEqual((await ws.receive(timeout=3)).type, WSMsgType.CLOSE)
        self.assertEqual(ws.close_code, code)

    async def test_list_echo_and_closed_port(self):
        api_port = self.client.server.port
        self.scan.return_value[api_port] = (1, 123, 'fixture-core', '127.0.0.1')
        self.assertEqual(await self.request('GET', '/ports', headers=self.headers),
                         {'ports': [{'port': self.port, 'program': 'fixture-echo'}]})
        self.scan.assert_called_once_with({self.config.port})
        with self.assertRaises(WSServerHandshakeError) as failure:
            await self.client.ws_connect(f'/api/v1/ports/{api_port}/tunnel', headers=self.headers)
        self.assertEqual(failure.exception.status, 404)
        ws = await self.tunnel()
        await ws.send_bytes(b'\x00\xffbinary')
        self.assertEqual(await ws.receive_bytes(timeout=3), b'\x00\xffbinary')
        await ws.send_bytes(b'close-peer')
        await self.closed(ws, WSCloseCode.OK)
        self.server.close()
        await self.server.wait_closed()
        with self.assertRaises(WSServerHandshakeError) as failure:
            await self.tunnel()
        self.assertEqual(failure.exception.status, 404)

    @unittest.skipUnless(socket.has_ipv6, 'IPv6 is unavailable')
    async def test_echo_over_ipv6_loopback(self):
        ipv6 = await asyncio.start_server(self.echo, '::1', 0)
        async with ipv6:
            self.port = ipv6.sockets[0].getsockname()[1]
            self.scan.return_value = {self.port: (1, 123, 'fixture-echo', '::1')}
            ws = await self.tunnel()
            await ws.send_bytes(b'ipv6')
            self.assertEqual(await ws.receive_bytes(timeout=3), b'ipv6')
            await ws.send_bytes(b'close-peer')
            await self.closed(ws, WSCloseCode.OK)

    async def test_port_list_and_tunnel_share_even_an_empty_scan_for_one_second(self):
        with patch('pitocore.http.time') as clock:
            clock.monotonic.return_value = 100
            listing = self.scan.return_value
            self.scan.return_value = {}
            self.assertEqual(await self.request('GET', '/ports', headers=self.headers), {'ports': []})
            self.scan.return_value = listing
            clock.monotonic.return_value = 100.75
            with self.assertRaises(WSServerHandshakeError) as failure:
                await self.tunnel()
            self.assertEqual(failure.exception.status, 404)
            self.assertEqual(self.scan.call_count, 1)
            clock.monotonic.return_value = 101
            await self.tunnel()
            self.assertEqual(self.scan.call_count, 2)

    async def test_forty_concurrent_tunnels_share_listener_scans(self):
        with patch('pitocore.http.time') as clock:
            clock.monotonic.return_value = 100
            async with asyncio.timeout(10):
                tunnels = await asyncio.gather(*(self.tunnel() for _ in range(40)))
                self.assertLessEqual(self.scan.call_count, 2)
                await asyncio.gather(*(ws.close() for ws in tunnels))

    async def test_text_is_refused_and_limit_is_shared_across_sessions(self):
        headers = await self.sign_in(self.device)
        await self.unlock(self.device, headers)
        with patch.object(ports, 'PER_DEVICE', 1):
            first = await self.tunnel()
            with self.assertRaises(WSServerHandshakeError) as failure:
                await self.tunnel(headers)
            self.assertEqual(failure.exception.status, 429)
            await first.send_str('not binary')
            await self.closed(first, WSCloseCode.UNSUPPORTED_DATA)
            async with asyncio.timeout(3):
                while self.core.tunnels:
                    await asyncio.sleep(0.01)
            await self.tunnel(headers)

    async def test_explicit_lock_and_revocation_close_idle_tunnels(self):
        ws = await self.tunnel()
        await self.request('POST', '/auth/lock', 204, headers=self.headers)
        await self.closed(ws, 4003)
        await self.unlock(self.device, self.headers)
        ws = await self.tunnel()
        self.assertTrue(self.state.revoke(self.device))
        await self.closed(ws, 4001)

    async def test_received_bytes_do_not_renew_unlock_and_sent_bytes_do(self):
        ws = await self.tunnel()
        self.now += UNLOCK_IDLE - 1
        await ws.send_bytes(b'renew')
        self.assertEqual(await ws.receive_bytes(timeout=3), b'renew')
        self.now += UNLOCK_IDLE - 1
        peer = next(iter(self.peers))
        peer.write(b'output only')
        await peer.drain()
        self.assertEqual(await ws.receive_bytes(timeout=3), b'output only')
        self.now += 1
        self.core.events.access_changed()
        await self.closed(ws, 4003)

    async def test_device_bytes_cannot_extend_absolute_session_maximum(self):
        with patch('pitocore.auth.SESSION_MAX', UNLOCK_IDLE + 30):
            ws = await self.tunnel()
            self.now += UNLOCK_IDLE - 1
            await ws.send_bytes(b'renew')
            self.assertEqual(await ws.receive_bytes(timeout=3), b'renew')
            self.now += 31
            await ws.send_bytes(b'past maximum')
            await self.closed(ws, 4001)
