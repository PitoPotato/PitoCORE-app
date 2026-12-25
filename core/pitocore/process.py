"""Bound output from command clients, including line-oriented streams."""
import asyncio
import os
import signal
import subprocess
import sys
from contextlib import suppress

from .errors import ApiError


class Output(asyncio.SubprocessProtocol):
    def __init__(self, limit, tail, group, on_line):
        self.limit, self.tail, self.group = limit, tail, group
        self.on_line = on_line
        self.line = bytearray()
        self.skip_line = False
        self.data = bytearray()
        self.cut = False
        self.done = asyncio.get_running_loop().create_future()

    def connection_made(self, transport):
        self.transport = transport

    def pipe_data_received(self, fd, data):
        if self.on_line is not None:
            parts = data.split(b'\n')
            for part in parts[:-1]:
                if not self.skip_line and len(self.line) + len(part) <= self.limit:
                    self.line.extend(part)
                    self.on_line(self.line.decode('utf-8', errors='replace').rstrip('\r'))
                self.line.clear()
                self.skip_line = False
            if not self.skip_line:
                self.line.extend(parts[-1])
                if len(self.line) > self.limit:
                    self.line.clear()
                    self.skip_line = True
            return
        if len(self.data) + len(data) > self.limit:
            self.cut = True
            if not self.tail:
                self.stop()
                return
            del self.data[:len(self.data) + len(data) - self.limit]
        self.data.extend(data[-self.limit:])

    def connection_lost(self, exc):
        if not self.done.done():
            self.done.set_result(self.transport.get_returncode())

    def stop(self):
        with suppress(ProcessLookupError):
            if self.group:
                os.killpg(self.transport.get_pid(), signal.SIGKILL)
            else:
                self.transport.kill()
        pipe = self.transport.get_pipe_transport(1)
        if pipe is not None:
            pipe.close()


async def run(*args, timeout=20, limit=2 * 1024 * 1024, tail=False, env=None, cwd=None,
              stdin=asyncio.subprocess.DEVNULL, group=False, on_line=None):
    if limit <= 0:
        raise ValueError('Output limit must be positive')
    group = group and sys.platform == 'linux'
    options = {'creationflags': subprocess.CREATE_NO_WINDOW} if sys.platform == 'win32' else {}
    output = Output(limit, tail, group, on_line)
    spawn = asyncio.create_task(asyncio.get_running_loop().subprocess_exec(
        lambda: output, *args, stdin=stdin, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT, env=env, cwd=cwd, start_new_session=group, **options))
    try:
        async with asyncio.timeout(timeout):
            await asyncio.shield(spawn)
            code = await asyncio.shield(output.done)
    except (FileNotFoundError, PermissionError):
        raise ApiError(503, 'unavailable', f'{args[0]} is not available on this machine') from None
    except TimeoutError:
        raise ApiError(504, 'timeout', f'{args[0]} did not answer in {timeout} seconds') from None
    finally:
        if not spawn.done():
            await asyncio.gather(spawn, return_exceptions=True)
        if hasattr(output, 'transport'):
            if not output.done.done():
                output.stop()
                await output.done
            output.transport.close()
    if output.cut and not tail:
        raise ApiError(502, 'too_much_output', f'{args[0]} answered with too much data')
    return code, output.data.decode('utf-8', errors='ignore' if tail else 'replace')
