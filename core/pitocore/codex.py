"""Read-only queries to the local Codex app-server over stdio."""
import asyncio
import json
from contextlib import suppress

LIMIT = 256 * 1024


async def read(executable, method, params):
    process = None
    try:
        async with asyncio.timeout(6):
            process = await asyncio.create_subprocess_exec(
                str(executable), 'app-server', stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL, limit=LIMIT)
            consumed = 0

            async def send(message):
                process.stdin.write(json.dumps(message, separators=(',', ':')).encode() + b'\n')
                await process.stdin.drain()

            async def response(identifier):
                nonlocal consumed
                while consumed < LIMIT:
                    line = await process.stdout.readline()
                    consumed += len(line)
                    if not line or consumed > LIMIT:
                        return None
                    item = json.loads(line)
                    if isinstance(item, dict) and item.get('id') == identifier:
                        result = item.get('result')
                        return result if isinstance(result, dict) else None
                return None

            await send({'id': 1, 'method': 'initialize',
                        'params': {'clientInfo': {'name': 'pitocore', 'version': '1'}}})
            if await response(1) is None:
                return None
            await send({'method': 'initialized'})
            await send({'id': 2, 'method': method, 'params': params})
            return await response(2)
    except (OSError, TimeoutError, ValueError, RecursionError):
        return None
    finally:
        if process is not None:
            process.stdin.close()
            if process.returncode is None:
                with suppress(ProcessLookupError):
                    process.kill()
            with suppress(TimeoutError):
                async with asyncio.timeout(1):
                    while await process.stdout.read(65536):
                        pass
                    await process.wait()
