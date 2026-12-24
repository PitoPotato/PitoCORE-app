"""Discover this user's local listeners and relay bounded TCP streams."""
import asyncio
import os
from collections import defaultdict
from contextlib import suppress

import psutil
from aiohttp import WSCloseCode, WSMsgType

from .errors import ApiError
from .terminal import LOCKED, SIGNED_OUT

FRAME = 64 * 1024
PER_DEVICE = 64
LOOPBACK = {'127.0.0.1': '127.0.0.1', '0.0.0.0': '127.0.0.1', '::1': '::1', '::': '::1'}


def listeners(excluded):
    if not hasattr(os, 'getuid'):
        return {}
    groups = defaultdict(lambda: defaultdict(set))
    try:
        sockets = psutil.net_connections(kind='tcp')
    except psutil.Error:
        return {}
    for connection in sockets:
        if connection.status != psutil.CONN_LISTEN or not connection.laddr:
            continue
        ip, port = connection.laddr
        if port not in excluded and ip in LOOPBACK:
            groups[port][ip].add(connection.pid)
    result = {}
    for port, addresses in groups.items():
        ip = next(ip for ip in LOOPBACK if ip in addresses)
        owners = addresses[ip]
        if len(owners) != 1 or None in owners:
            continue
        pid, = owners
        try:
            process = psutil.Process(pid)
            with process.oneshot():
                ids = process.uids()
                if ids.real == os.getuid() and ids.effective == os.geteuid():
                    result[port] = (pid, process.create_time(), process.name(), LOOPBACK[ip])
        except psutil.Error:
            continue
    return result


async def relay(ws, reader, writer, authorize, events):
    async def to_tcp():
        async for message in ws:
            if message.type != WSMsgType.BINARY:
                return WSCloseCode.UNSUPPORTED_DATA
            if message.data:
                await authorize(sent=True)
                writer.write(message.data)
                await writer.drain()
        return WSCloseCode.OK

    async def to_device():
        while data := await reader.read(FRAME):
            await authorize()
            await ws.send_bytes(data)
        return WSCloseCode.OK

    async def watch():
        while True:
            changed = events.authorization
            _, remaining = await authorize()
            with suppress(TimeoutError):
                await asyncio.wait_for(changed.wait(), min(remaining, 1))

    tasks = [asyncio.create_task(work()) for work in (to_tcp, to_device, watch)]
    try:
        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        return min(task.result() for task in done)
    except ApiError as error:
        return SIGNED_OUT if error.status == 401 else LOCKED
    except OSError:
        return WSCloseCode.GOING_AWAY
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
