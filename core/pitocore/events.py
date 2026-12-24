"""Bounded event history and reconnect cursors, with per-delivery authorization."""
import asyncio
import secrets
from collections import deque

from aiohttp import WSCloseCode

from .errors import ApiError


async def wake_on(signals, futures=(), timeout=None):
    waiters = [asyncio.create_task(signal.wait()) for signal in signals]
    try:
        await asyncio.wait((*waiters, *futures), timeout=timeout, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for task in waiters:
            task.cancel()
        await asyncio.gather(*waiters, return_exceptions=True)


class Events:
    def __init__(self, auth):
        self.auth = auth
        self.epoch = secrets.token_hex(12)
        self.counter = 0
        self.history = deque(maxlen=128)
        self.snapshots = {}
        self.listeners = {}
        self.changed = asyncio.Event()
        self.authorization = asyncio.Event()
        self.listeners_changed = asyncio.Event()
        self.interest = asyncio.Event()

    def _wake(self):
        self.changed.set()
        self.changed = asyncio.Event()

    def _listener_changed(self):
        self.listeners_changed.set()
        self.listeners_changed = asyncio.Event()

    def access_changed(self):
        self.authorization.set()
        self.authorization = asyncio.Event()
        self._listener_changed()
        self._wake()

    def publish(self, kind, data, permission=None, snapshot=False):
        if snapshot:
            if self.snapshots.get(kind) == (permission, data):
                return
            self.snapshots[kind] = permission, data
        self.counter += 1
        self.history.append((self.counter, permission, {'type': kind, 'counter': self.counter, 'data': data}))
        self._wake()

    def allowed(self, key, permission, unlock=True):
        if permission is None:
            return True
        try:
            self.auth.require(key, permission, touch=False, unlock=unlock)
            return True
        except ApiError:
            return False

    async def approving_keys(self):
        keys = {key for ws, key in self.listeners.items() if not ws.closed}
        return await self.permitted_agents(keys)

    async def permitted_agents(self, keys):
        def permitted():
            available = set()
            for key in keys:
                try:
                    device = self.auth.require(key, 'agents', touch=False, unlock=False)
                    if 'view' in device['permissions']:
                        available.add(key)
                except ApiError:
                    pass
            return available

        return await asyncio.to_thread(permitted) if keys else set()

    async def approving_listener(self):
        return bool(await self.approving_keys())

    async def relay(self, ws, key, stream, after):
        async def read():
            async for _ in ws:
                pass

        async def send(value):
            await asyncio.wait_for(ws.send_json(value), 3)

        self.listeners[ws] = key
        self.interest.set()
        self._listener_changed()
        reader = asyncio.create_task(read())
        cursor, granted = after, None
        clock = asyncio.get_running_loop().time
        try:
            while not reader.done():
                changed = self.changed
                authorization = self.authorization
                started = clock()
                try:
                    allowed, remaining = await asyncio.to_thread(self.auth.event_access, key)
                except ApiError:
                    return 4001
                deadline = started + remaining
                if authorization.is_set() or clock() >= deadline:
                    continue
                current = self.counter
                reset = (stream != self.epoch or cursor is None or cursor > current
                         or (self.history and cursor < self.history[0][0] - 1)
                         or (granted is not None and granted != allowed))
                if reset:
                    public = {kind: data for kind, (permission, data) in self.snapshots.items()
                              if permission is None or permission in allowed}
                    await send({'type': 'reset', 'stream': self.epoch, 'counter': current, 'data': public})
                    cursor, stream = current, self.epoch
                elif granted is None:
                    await send({'type': 'hello', 'stream': self.epoch, 'counter': cursor})
                granted = allowed
                sent = cursor
                for index, permission, event in tuple(self.history):
                    if not cursor < index <= current:
                        continue
                    if authorization.is_set() or clock() >= deadline:
                        break
                    if permission is None or permission in allowed:
                        await send(event)
                        sent = index
                cursor = sent if authorization.is_set() or clock() >= deadline else current
                await wake_on((changed,), (reader,), max(0, deadline - clock()))
            return WSCloseCode.OK
        finally:
            self.listeners.pop(ws, None)
            self._listener_changed()
            if not self.listeners:
                self.interest.clear()
            reader.cancel()
            await asyncio.gather(reader, return_exceptions=True)
