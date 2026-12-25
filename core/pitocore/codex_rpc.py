"""Local command discovery and a bounded, private app-server transport."""
import asyncio
import json
import os
import re
import shutil
import signal
import subprocess
import sys
from contextlib import suppress
from pathlib import Path

from . import VERSION
from .errors import ApiError

LINE = 8 * 1024 * 1024
WINDOWS = sys.platform == 'win32'


def executable(config, name):
    configured = Path(getattr(config, name))
    paths = [configured]
    if WINDOWS and configured.suffix.lower() != '.exe':
        paths.append(Path(str(configured) + '.exe'))
    found = shutil.which(name + ('.exe' if WINDOWS else ''), path=os.environ.get('PATH', ''))
    if found:
        paths.append(Path(found))
    if WINDOWS and name == 'codex' and os.environ.get('LOCALAPPDATA'):
        base = Path(os.environ['LOCALAPPDATA']) / 'OpenAI/Codex/bin'
        # The folder names are hashes, so only the time tells which one is current.
        paths.extend(sorted(base.glob('*/codex.exe'), reverse=True, key=lambda p: p.stat().st_mtime))
    for path in paths:
        if path.is_absolute() and path.is_file() and os.access(path, os.X_OK):
            if not WINDOWS or path.suffix.lower() == '.exe':
                return str(path)
    return None


async def spawn(*args):
    options = {'start_new_session': True}
    if WINDOWS:
        # Wait for job assignment before starting anything that can spawn children.
        launcher = ('import os,subprocess,sys; os.read(0,1); '
                    'sys.exit(subprocess.call(sys.argv[1:],stdin=sys.stdin,stdout=sys.stdout,'
                    'stderr=subprocess.DEVNULL,creationflags=subprocess.CREATE_NO_WINDOW))')
        args = (sys._base_executable, '-I', '-c', launcher, *args)
        options = {'creationflags': subprocess.CREATE_NO_WINDOW}
    process = await asyncio.create_subprocess_exec(
        *args, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, limit=LINE, **options)
    process.job = None
    if WINDOWS:
        from .terminal_windows import new_job
        try:
            process.job = new_job(process.pid, lambda: process.returncode is None)
            process.stdin.write(b'+')
        except BaseException:
            await terminate(process)
            raise
    return process


async def terminate(process):
    if process.job:
        from .files import close_handle
        close_handle(process.job)
        process.job = None
    with suppress(ProcessLookupError, OSError):
        if WINDOWS:
            process.kill()
        else:
            os.killpg(process.pid, signal.SIGKILL)
    process.stdin.close()
    with suppress(TimeoutError, OSError):
        async with asyncio.timeout(3):
            while await process.stdout.read(65536):
                pass
            await process.wait()


def unavailable():
    return ApiError(503, 'codex_unavailable', 'Codex is unavailable. Try again.')


class Rpc:
    def __init__(self, config, receive, lost):
        self.config, self.receive, self.lost = config, receive, lost
        self.process = self.reader = self.version = None
        self.serial = 0
        self.pending = {}
        self.lock = asyncio.Lock()

    async def start(self):
        async with self.lock:
            if self.process:
                return
            command = executable(self.config, 'codex')
            if not command:
                raise unavailable()
            try:
                self.process = await spawn(command, 'app-server')
            except OSError:
                raise unavailable() from None
            self.reader = asyncio.create_task(self._read(self.process))
            try:
                info = await self.call('initialize', {'clientInfo': {'name': 'pitocore', 'version': VERSION}})
                version = re.search(r'\d+\.\d+\.\d+(?:-[\w.-]+)?', info.get('userAgent') or '')
                self.version = version[0] if version else None
                await self.send({'method': 'initialized', 'params': {}})
            except BaseException:
                await self.close()
                raise

    async def send(self, data):
        child = self.process
        if not child or child.returncode is not None or child.stdin.is_closing():
            raise unavailable()
        try:
            child.stdin.write(json.dumps(data, allow_nan=False).encode() + b'\n')
            await asyncio.wait_for(child.stdin.drain(), 5)
        except (OSError, TimeoutError):
            raise unavailable() from None

    async def call(self, method, params):
        if len(self.pending) >= 32:
            raise ApiError(429, 'busy', 'Too many Codex calls')
        self.serial += 1
        key = self.serial
        future = self.pending[key] = asyncio.get_running_loop().create_future()
        try:
            await self.send({'id': key, 'method': method, 'params': params})
            return await asyncio.wait_for(future, 45)
        except TimeoutError:
            raise ApiError(504, 'timeout', 'Codex did not reply in time') from None
        finally:
            self.pending.pop(key, None)

    async def _read(self, child):
        try:
            skipping = False
            while True:
                try:
                    line = await child.stdout.readuntil()
                except asyncio.LimitOverrunError as error:
                    await child.stdout.readexactly(error.consumed)
                    skipping = True
                    continue
                except asyncio.IncompleteReadError:
                    break
                if skipping:
                    skipping = False
                    continue
                try:
                    packet = json.loads(line)
                    if not isinstance(packet, dict):
                        continue
                    if 'method' in packet:
                        reply = self.receive(packet)
                        if reply:
                            await self.send(reply)
                    elif (future := self.pending.get(packet.get('id'))) and not future.done():
                        if isinstance(packet.get('result'), dict):
                            future.set_result(packet['result'])
                        else:
                            future.set_exception(ApiError(502, 'codex_error', 'Codex rejected the request'))
                except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
                    continue
        except (OSError, ApiError):
            pass
        finally:
            self.process = None
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(unavailable())
            self.lost()
            await terminate(child)

    async def close(self):
        if self.reader:
            task = self.reader
            if self.process:
                task.cancel()
            await asyncio.gather(task, return_exceptions=True)
