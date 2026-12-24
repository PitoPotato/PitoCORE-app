"""Send restic requests to one verified HTTPS origin without following redirects."""
import asyncio
import json
import re
from contextlib import asynccontextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import urlsplit

from aiohttp import ClientConnectionError, ClientError, ClientPayloadError, ClientSession, ClientSSLError, ClientTimeout, web

from .errors import ApiError, bad
from .files import CHUNK, disk_work

HOST = r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+ts\.net'
ORIGIN = re.compile(r'https://(' + HOST + r')(?::([0-9]{1,5}))?/?', re.ASCII)
REQUEST_HEADERS = ('Accept', 'Authorization', 'Content-Type', 'Content-Length', 'Range')
REPLY_HEADERS = ('Content-Type', 'Content-Length', 'Content-Range', 'Accept-Ranges', 'Retry-After')


def store_origin(value):
    if not isinstance(value, str) or not ORIGIN.fullmatch(value) or len(value) > 266:
        raise bad('Choose an HTTPS Tailscale origin')
    parsed = urlsplit(value)
    try:
        port = parsed.port
    except ValueError:
        raise bad('Choose an HTTPS Tailscale origin') from None
    if port == 0 or len(parsed.hostname) > 253:
        raise bad('Choose an HTTPS Tailscale origin')
    return f'https://{parsed.hostname}' + (f':{port}' if port not in (None, 443) else '')


def waiting():
    return ApiError(503, 'backup_waiting', 'Waiting for the backup PC to come online')


def untrusted():
    return ApiError(502, 'backup_store_identity', 'The backup PC identity could not be verified')


async def probe(origin, machine):
    try:
        async with ClientSession(timeout=ClientTimeout(total=5), auto_decompress=False, trust_env=False,
                                 headers={'Accept-Encoding': 'identity'}) as session:
            async with session.get(origin + '/api/v1/hello', allow_redirects=False) as reply:
                if reply.status >= 500:
                    raise waiting()
                if reply.status != 200:
                    raise untrusted()
                body = bytearray()
                async for chunk in reply.content.iter_chunked(4096):
                    body.extend(chunk)
                    if len(body) > 4096:
                        raise untrusted()
                identity = json.loads(body)
                if not isinstance(identity, dict) or identity.get('machine_id') != machine:
                    raise untrusted()
    except (ClientSSLError, ValueError, asyncio.IncompleteReadError):
        raise untrusted() from None
    except (ClientConnectionError, TimeoutError, ClientPayloadError):
        raise waiting() from None
    except ClientError:
        raise untrusted() from None


class StoreRelay:
    def __init__(self, origin, client, session):
        self.address = origin + '/api/v1/backup-store/' + client
        self.session = session
        self.disconnected = asyncio.Event()
        self.failure = None

    async def forward(self, request):
        headers = {key: request.headers[key] for key in REQUEST_HEADERS if key in request.headers}
        headers['Accept-Encoding'] = 'identity'
        response = None
        try:
            address = self.address + request.rel_url.raw_path_qs
            data = request.content if request.can_read_body else None
            async with self.session.request(request.method, address, allow_redirects=False, headers=headers,
                                            data=data) as reply:
                if 300 <= reply.status < 400:
                    self.failure = untrusted()
                    return web.Response(status=403)
                if reply.status in (502, 503, 504):
                    self.disconnected.set()
                if reply.status in (401, 403, 507):
                    code, message = (('backup_store_full', 'The backup PC is out of space') if reply.status == 507
                                     else ('backup_store_access', 'The backup PC refused access'))
                    self.failure = ApiError(reply.status, code, message)
                headers = {key: reply.headers[key] for key in REPLY_HEADERS if key in reply.headers}
                response = web.StreamResponse(status=reply.status, headers=headers)
                await response.prepare(request)
                async for chunk in reply.content.iter_chunked(CHUNK):
                    await response.write(chunk)
                return response
        except ClientSSLError:
            self.failure = untrusted()
            return web.Response(status=403)
        except (ClientConnectionError, ClientPayloadError, TimeoutError):
            self.disconnected.set()
            if response is not None and response.prepared:
                if request.transport is not None:
                    request.transport.close()
                return response
            return web.Response(status=503)
        except ClientError:
            return web.Response(status=502)

    async def watch(self, origin, machine):
        while True:
            await self.disconnected.wait()
            self.disconnected.clear()
            await probe(origin, machine)


@asynccontextmanager
async def relay(origin, client):
    # Restic 0.18.1 follows redirects. A private Unix socket gives it a REST endpoint
    # while this process keeps the entire remote connection on the configured origin.
    temporary = await disk_work(TemporaryDirectory, '.rest', 'pitocore-')
    try:
        socket = Path(temporary.name) / 'rest.sock'
        async with ClientSession(timeout=ClientTimeout(total=None, sock_connect=5, sock_read=60),
                                 auto_decompress=False, trust_env=False) as session:
            service = StoreRelay(origin, client, session)
            app = web.Application(handler_args={'auto_decompress': False})
            app.router.add_route('*', '/{path:.*}', service.forward)
            runner = web.AppRunner(app, access_log=None, shutdown_timeout=1, handler_cancellation=True)
            try:
                await runner.setup()
                await web.UnixSite(runner, str(socket)).start()
                yield f'rest:http+unix://{socket}:/', service
            finally:
                await runner.cleanup()
    finally:
        await disk_work(temporary.cleanup)
