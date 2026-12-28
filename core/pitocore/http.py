"""Loopback HTTP API and its route permissions."""
import asyncio
import json
import logging
import ntpath
import re
import time
import traceback
from collections import Counter, deque
from contextlib import AsyncExitStack, asynccontextmanager, nullcontext, suppress
from pathlib import Path
from functools import partial
from urllib.parse import quote

from aiohttp import WSCloseCode, web

from . import API_VERSION, FEATURES, PLATFORM, VERSION, group, ports, wake
from .battery import Battery
from .agents import Agents
from .alerts import Alerts
from .codex_chat import CodexChat, ID as THREAD_ID
from .claude_remote import ClaudeRemote
from .ai_usage import Usage
from .projects import Projects
from .backup_store import CLIENT as STORE_CLIENT, KIND as STORE_KIND, NAME as STORE_NAME, BackupStore
from .backups import Backups
from .auth import CHALLENGE_SECONDS, SESSION_IDLE, SESSION_MAX, UNLOCK_IDLE, Auth, digest
from .docker import ACTIONS as DOCKER_ACTIONS
from .docker import IMAGE, Docker, fields, resource_target, validation
from .docker_compose import Compose
from . import alert_context, apps, logs, redact
from .docker_update import DockerUpdate
from .errors import ApiError, bad
from .events import Events
from .files import CHUNK, TEXT_LIMIT, Files, WindowsFiles, disk_context, disk_work
from .history import DEFAULT_POINTS, History
from .image_updates import ImageUpdates
from .jobs import Jobs
from .metrics import Metrics, PROCESS_LIMIT
from .services import Services
from .terminal import LIMIT as TERMINAL_LIMIT
from .terminal import LOCKED, SCROLLBACK_LIMIT, SIGNED_OUT, Terminal, session_target
from .terminal_windows import TerminalWindows
from .updates import RECOVERY_SECONDS, Updates, version as update_version
from .watch import Watch
from .remedies import Remedies
from .diagnostics import diagnostics

LOG = logging.getLogger(__name__)
PREFIX = '/api/v1'
JSON_LIMIT = 64 * 1024
TOKEN = re.compile(r'[A-Za-z0-9_-]{43}')
CORE = web.AppKey('core')
AUTH_KEY = web.RequestKey('auth_key') if hasattr(web, 'RequestKey') else 'auth_key'
DEVICE = web.RequestKey('device') if hasattr(web, 'RequestKey') else 'device'
TERMINAL_TICKET = web.RequestKey('terminal_ticket') if hasattr(web, 'RequestKey') else 'terminal_ticket'


def log_failure(context, error):
    frames = deque(traceback.walk_tb(error.__traceback__), maxlen=4)
    locations = ' <- '.join(f'{ntpath.basename(frame.f_code.co_filename)}:{line} in {frame.f_code.co_name}'
                            for frame, line in reversed(frames))
    LOG.error('%s: %s (%s)', context, type(error).__name__, locations)


def string(data, key, limit=4096, optional=False):
    value = data.get(key)
    if optional and value is None:
        return None
    if not isinstance(value, str) or not value or len(value) > limit or '\0' in value:
        raise bad(f'{key} must be a nonempty string')
    try:
        value.encode('utf-8')
    except UnicodeError:
        raise bad(f'{key} must be valid UTF-8') from None
    return value


async def body(request, *, strict=False):
    try:
        raw = (await request.read()).decode('utf-8')
        data = group.json_object(raw) if strict else json.loads(raw)
    except (ValueError, UnicodeError, RecursionError):
        raise bad('Expected a JSON object') from None
    if not isinstance(data, dict):
        raise bad('Expected a JSON object')
    return data


def number(request, key, default):
    try:
        return int(request.query.get(key, default))
    except ValueError:
        raise bad(f'{key} must be an integer') from None


def query_reveal(request):
    reveal = request.query.getall('reveal', [])
    if reveal not in ([], ['true'], ['false']):
        raise bad('reveal must be true or false')
    return reveal == ['true']


def body_reveal(data):
    reveal = data.get('reveal', False)
    if not isinstance(reveal, bool):
        raise bad('reveal must be true or false')
    return reveal


def bearer(request):
    headers = request.headers.getall('Authorization', [])
    if len(headers) == 1:
        scheme, _, token = headers[0].partition(' ')
        if scheme.lower() == 'bearer' and TOKEN.fullmatch(token):
            return digest(token)
    raise ApiError(401, 'signed_out', 'Sign in again')


@web.middleware
async def guard(request, handler):
    core = request.app[CORE]
    try:
        if 'Origin' in request.headers:
            raise ApiError(403, 'origin_forbidden', 'Browser origins are forbidden')
        if core.config.tailscale_user:
            logins = request.headers.getall('Tailscale-User-Login', [])
            if len(logins) != 1 or logins[0].lower() != core.config.tailscale_user:
                raise ApiError(403, 'identity_required', 'The Tailscale login is required')
        return await handler(request)
    except ApiError as error:
        return web.json_response({'error': {'code': error.code, 'message': error.message}}, status=error.status)
    except web.HTTPException as error:
        if error.status < 400:
            raise
        codes = {404: 'not_found', 405: 'method_not_allowed', 413: 'too_large'}
        headers = {'Allow': error.headers['Allow']} if 'Allow' in error.headers else None
        return web.json_response({'error': {'code': codes.get(error.status, 'bad_request'),
                                           'message': error.reason}}, status=error.status, headers=headers)
    except ConnectionError:
        return web.Response(status=400)
    except Exception as error:
        resource = request.match_info.route.resource
        route = resource.canonical if resource else ''
        log_failure(f'Request failed ({request.method} {route})', error)
        return web.Response(status=500, text='Internal Server Error')


class Core:
    def __init__(self, config, state, auth, metrics, services, terminal):
        self.config, self.state, self.auth = config, state, auth
        self.metrics = metrics
        self.services = services
        self.files = WindowsFiles(config, state.all_drives) if PLATFORM == 'windows' else Files(config)
        self.terminal = terminal if terminal is not None else (
            TerminalWindows(self.files) if PLATFORM == 'windows' else Terminal(self.files))
        self.events = Events(auth)
        self.mailboxes = group.Mailboxes(auth.clock)
        self.wake = wake.Wake()
        self.alerts = Alerts(state, self.events, state.clock)
        self.jobs = Jobs(state, self.events)
        self.docker = Docker(services, self.files, self.events, state, jobs=self.jobs)
        self.watch = Watch(state, self.alerts, self.docker)
        self.battery = self.watch.battery = Battery(state, self.alerts)
        if PLATFORM == 'linux':
            self.watch.remedies = Remedies(self.watch, self.files, config.backup_store)
        self.updates = Updates(config, self.alerts, self.jobs, events=self.events)
        self.services.on_stop = self.watch.stopped
        self.compose = Compose(self.docker)
        self.backups = Backups(config, self.files, self.docker, self.jobs, state, self.alerts, state.clock)
        self.backup_store = BackupStore(config, state)
        self.image_updates = ImageUpdates(self.docker, self.compose, state, self.alerts, self.backups, state.clock)
        self.docker_update = DockerUpdate(self.docker, self.compose, state, self.alerts, self.backups, state.clock,
                                          hold=self.watch.intentional_stop)
        self.chat = CodexChat(config, state, self.files, self.events)
        self.projects = Projects(state, self.files, self.chat)
        self.usage = Usage(config, state, self.chat)
        self.agents = Agents(config, state, self.terminal, self.events, self.usage)
        self.remote = ClaudeRemote(config, state, self.terminal)
        self.sockets = set()
        self.tunnels = Counter()
        self.port_scan, self.ports_until = None, 0
        self.public_budget, self.budget_at, self.public_active = 30, time.monotonic(), 0

    def bind(self, name, permission, *, unavailable=False):
        handler = self.windows_unsupported if unavailable else getattr(self, name)

        async def invoke(request):
            if request.headers.get('Content-Encoding', 'identity').lower() != 'identity':
                raise ApiError(415, 'unsupported_encoding', 'Request content encoding is not supported')
            if name not in ('upload', 'backup_store_rest', 'log_export') and not (
                    name == 'file_save' and request.content_type == 'text/plain'):
                if request.content_length is not None and request.content_length > JSON_LIMIT:
                    raise ApiError(413, 'too_large', 'The JSON body exceeds 64 KiB')
                if request.can_read_body and name not in ('pair', 'pair_status', 'session', 'unlock',
                                                          'group_submit', 'device_rekey', 'join_put', 'join_post',
                                                          'service_action', 'mkdir', 'file_save', 'file_move',
                                                          'terminal_create',
                                                          'terminal_rename', 'terminal_end', 'terminal_new_window',
                                                          'terminal_window_rename', 'terminal_pane_action',
                                                          'agent_start', 'agent_answer', 'docker_container_change',
                                                          'codex_new', 'codex_message', 'codex_answer', 'codex_change',
                                                          'claude_change', 'project_change',
                                                          'docker_image_update', 'image_update_settings',
                                                          'backup_repository_change', 'backup_plan_change',
                                                          'backup_restore',
                                                          'backup_store_client',
                                                          'docker_resource_delete', 'docker_submit', 'app_install',
                                                          'alert_configure', 'remedy_change', 'update_core', 'update_windows_app', 'wake_machine',
                                                          'battery_configure'):
                    raise bad('This route does not accept a request body')
            return await handler(request)

        async def route(request):
            if permission == 'backup_store':
                return await self.backup_store.authorized(request, invoke)
            if permission is not None:
                key = bearer(request)
                if name == 'attach':
                    ticket, device, resume = await asyncio.to_thread(
                        self.auth.terminal_ticket, key, session_target(request.match_info['id']))
                    request[TERMINAL_TICKET] = ticket, resume
                else:
                    device = await asyncio.to_thread(self.auth.require, key,
                                                     None if permission == 'session' else permission,
                                                     touch=name != 'port_tunnel',
                                                     unlock=name not in ('agent_answer', 'codex_answer'))
                request[AUTH_KEY], request[DEVICE] = key, device
                return await invoke(request)

            # All callers share loopback. Forwarded addresses cannot identify a trusted caller here.
            now = time.monotonic()
            self.public_budget = min(30, self.public_budget + (now - self.budget_at) * 10)
            self.budget_at = now
            if self.public_budget < 1 or self.public_active >= 8:
                raise ApiError(429, 'busy', 'Too many unauthenticated requests')
            self.public_budget -= 1
            self.public_active += 1
            try:
                return await asyncio.wait_for(invoke(request), 10)
            except TimeoutError:
                raise ApiError(408, 'request_timeout', 'The request took too long') from None
            finally:
                self.public_active -= 1

        return route

    @asynccontextmanager
    async def audit(self, request, action, target):
        result = 'failed'
        try:
            yield
            result = 'ok'
        except ApiError as error:
            result = error.code
            raise
        finally:
            await asyncio.to_thread(self.state.audit, request[DEVICE], action, target, result)

    async def hello(self, request):
        return web.json_response({'api': API_VERSION, 'machine_id': self.state.machine_id},
                                 headers={'X-PitoCORE-Version': VERSION})

    async def pair(self, request):
        data = await body(request)
        code = await asyncio.to_thread(
            self.auth.pair, string(data, 'secret', 128), string(data, 'name', 120),
            string(data, 'public_key', 256), string(data, 'unlock_key', 256),
            string(data, 'signature', 128), string(data, 'unlock_signature', 128))
        return web.json_response({'status': 'claimed', 'code': code})

    async def pair_status(self, request):
        data = await body(request)
        result = await asyncio.to_thread(self.auth.pair_status, string(data, 'secret', 128))
        return web.json_response(result)

    async def challenge(self, request):
        nonce = await asyncio.to_thread(self.auth.challenge)
        return web.json_response({'nonce': nonce, 'expires_in': CHALLENGE_SECONDS})

    async def session(self, request):
        data = await body(request)
        token, device = await asyncio.to_thread(self.auth.open, string(data, 'device_id', 128),
                                               string(data, 'nonce', 128), string(data, 'signature', 128))
        return web.json_response({'token': token, 'permissions': device['permissions'],
                                  'idle_seconds': SESSION_IDLE, 'max_seconds': SESSION_MAX,
                                  'unlock_idle_seconds': UNLOCK_IDLE})

    async def unlock(self, request):
        async with self.audit(request, 'auth.unlock', None):
            data = await body(request)
            await asyncio.to_thread(self.auth.unlock, request[AUTH_KEY], request[DEVICE],
                                    string(data, 'nonce', 128), string(data, 'signature', 128))
        return web.json_response({'unlock_idle_seconds': UNLOCK_IDLE})

    async def lock(self, request):
        await asyncio.to_thread(self.auth.lock_session, request[AUTH_KEY])
        return web.Response(status=204)

    async def sign_out(self, request):
        await asyncio.to_thread(self.auth.close, request[AUTH_KEY])
        return web.Response(status=204)

    async def group_list(self, request):
        return web.json_response(await asyncio.to_thread(self.state.group))

    async def group_submit(self, request):
        try:
            envelope = await body(request, strict=True)
        except ApiError as error:
            await asyncio.to_thread(self.state.audit, None, 'group.statement', None, error.code)
            raise
        await asyncio.to_thread(self.state.apply_statement, envelope)
        return web.Response(status=204)

    async def device_rekey(self, request):
        async with self.audit(request, 'device.rekey', request[DEVICE]['id']):
            data = await body(request, strict=True)
            group.fields(data, 'public_key', 'unlock_key', 'signature', 'unlock_signature')
            await asyncio.to_thread(self.auth.rekey, request[AUTH_KEY], string(data, 'public_key', 256),
                                    string(data, 'unlock_key', 256), string(data, 'signature', 128),
                                    string(data, 'unlock_signature', 128))
        return web.json_response({'device_id': request[DEVICE]['id']})

    async def device_revoke(self, request):
        if not await asyncio.to_thread(self.state.revoke, request.match_info['id'], request[DEVICE]):
            raise ApiError(404, 'not_found', 'Device not found')
        return web.Response(status=204)

    async def join_put(self, request):
        data = await body(request, strict=True) if request.can_read_body else {}
        self.mailboxes.put(request.match_info['id'], request[DEVICE]['id'], data)
        return web.Response(status=204)

    async def join_post(self, request):
        self.mailboxes.post(request.match_info['id'], await body(request, strict=True))
        return web.Response(status=204)

    async def join_get(self, request):
        return web.json_response(self.mailboxes.get(request.match_info['id']), headers={'Cache-Control': 'no-store'})

    async def machine(self, request):
        features = FEATURES + (('backup_store',) if self.config.backup_store is not None else ())
        core = dict(version=VERSION, platform=PLATFORM, features=sorted(features))
        network = await self.wake.adapters()
        sample = self.metrics.current or {}
        battery = sample.get('battery')
        if battery is not None:
            brief = {key: battery.get(key) for key in ('percent', 'seconds_left', 'state', 'watts')}
            sample = sample | {'battery': brief | {'charging': sample.get('on_mains')}}
        return web.json_response({**sample, 'core': core, 'network': network})

    async def wake_machine(self, request):
        async with self.audit(request, 'machine.wake', None):
            return web.json_response(await self.wake.send(await body(request)))

    async def machine_screen(self, request):
        if PLATFORM != 'windows':
            raise ApiError(409, 'unsupported', 'Screen access is unavailable on this machine')
        return web.json_response(await wake.screen())

    async def monitor(self, request):
        return web.json_response(self.watch.monitor(self.metrics.seconds))

    async def diagnostic_report(self, request):
        return web.json_response(await asyncio.to_thread(diagnostics))

    async def alert_context(self, request):
        key = request[AUTH_KEY]
        await asyncio.to_thread(self.auth.require, key, 'view', False)
        text = await alert_context.context(self, request.match_info['id'])
        await asyncio.to_thread(self.auth.require, key, 'agents', False)
        await asyncio.to_thread(self.auth.require, key, 'view', False)
        return web.Response(text=text, headers={'Cache-Control': 'no-store'})

    async def alert_list(self, request):
        return web.json_response(await self.alerts.snapshot())

    async def remedy_list(self, request):
        return web.json_response(await self.watch.remedies.describe())

    async def remedy_change(self, request):
        async with self.audit(request, 'remedies.settings', None):
            await self.watch.remedies.configure(await body(request))
            return web.json_response(await self.watch.remedies.describe())

    async def remedy_preview(self, request):
        return web.json_response(await self.watch.remedies.preview())

    async def alert_test(self, request):
        identifier = await self.alerts.event('test', 'machine', 'info', 'Test notification', {},
                                             device=request[DEVICE]['id'])
        return web.json_response({'id': identifier})

    async def alert_settings(self, request):
        return web.json_response(await self.watch.settings())

    async def alert_configure(self, request):
        async with self.audit(request, 'alerts.settings', None):
            return web.json_response(await self.watch.configure(await body(request)))

    async def battery_status(self, request):
        return web.json_response(await self.battery.describe(self.metrics.current or {}))

    async def battery_configure(self, request):
        async with self.audit(request, 'battery.shutdown.settings', None):
            return web.json_response(await self.battery.configure(await body(request, strict=True)))

    async def battery_cancel(self, request):
        async with self.audit(request, 'battery.shutdown.cancel', None):
            await self.battery.cancel()
        return web.Response(status=204)

    async def update_list(self, request):
        return web.json_response(await self.updates.get(request.query.get('platform')))

    async def update_check(self, request):
        return web.json_response(await self.updates.check(request.query.get('platform')))

    async def update_app(self, request):
        async with disk_context(self.updates.download(request.match_info['platform'], request.query.get('version'))) as file:
            return await self.stream_file(request, *file, permission='view')

    async def update_core(self, request):
        await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'terminal')
        data = await body(request, strict=True)
        fields(data, 'version app')
        app = data.get('app', False)
        if not isinstance(app, bool):
            raise bad('app must be a boolean')
        version = string(data, 'version', 29)
        try:
            update_version(version)
        except ValueError as error:
            raise bad(str(error)) from None
        async with self.audit(request, 'updates.core', version):
            result = await self.updates.start(version, self.state.machine_id, device=request[DEVICE] if app else None)
        return web.json_response(result, status=202)

    async def update_windows_app(self, request):
        await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'terminal')
        data = await body(request, strict=True)
        fields(data, 'version')
        version = string(data, 'version', 29)
        try:
            update_version(version)
        except ValueError as error:
            raise bad(str(error)) from None
        result = await self.updates.start_app(version, request[DEVICE])
        return web.json_response(result, status=202)

    async def job(self, request):
        permissions = request[DEVICE]['permissions']
        return web.json_response(self.jobs.job(request.match_info['id'], 'control' in permissions,
                                               files='files' in permissions))

    async def machine_history(self, request):
        start = number(request, 'from', 0) if 'from' in request.query else None
        end = number(request, 'to', 0) if 'to' in request.query else None
        points = number(request, 'points', DEFAULT_POINTS)

        def encode():
            return json.dumps(self.metrics.history_log.query(start, end, points)).encode()

        return web.Response(body=await asyncio.to_thread(encode), content_type='application/json')

    async def machine_processes(self, request):
        sort = request.query.get('by', 'cpu')
        if sort not in self.metrics.processes:
            raise bad('by must be cpu or ram')
        return web.json_response({'processes': self.metrics.processes[sort],
                                  'more': self.metrics.process_count > PROCESS_LIMIT})

    async def service_list(self, request):
        if PLATFORM == 'windows':
            return web.json_response({'services': [], 'errors': [], 'more': False})
        services = await self.services.list()
        self.publish_services(services)
        return web.json_response(services)

    async def log_export(self, request):
        if request.content_type != 'text/plain' or request.content_length is None:
            raise bad('Send the selected log text with its length')
        if request.content_length > 8 * logs.MIB:
            raise ApiError(413, 'too_large', 'Select a smaller log excerpt')
        try:
            text = (await request.content.readexactly(request.content_length)).decode('utf8')
        except (UnicodeError, asyncio.IncompleteReadError):
            raise bad('Expected UTF-8 text') from None
        return web.json_response({'text': await asyncio.to_thread(redact.redact, text)},
                                 headers={'Cache-Control': 'no-store'})

    async def merged_logs(self, request):
        return web.json_response(await logs.collect(self.services, **logs.options(request.query)))

    async def live_logs(self, request):
        filters = logs.options(request.query)
        ws = web.WebSocketResponse(timeout=1, heartbeat=30, compress=False, max_msg_size=1024)
        if not ws.can_prepare(request).ok:
            raise bad('A WebSocket upgrade is required')

        async def authorize():
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'view', False)

        self.sockets.add(ws)
        code = 1000
        try:
            await ws.prepare(request)
            await logs.live(ws, self.services, filters, authorize)
        except ApiError:
            code = 4001
        except (ConnectionError, TimeoutError):
            code = 1001
        finally:
            self.sockets.discard(ws)
            await close_socket(ws, code)
        return ws

    async def service_logs(self, request):
        timestamps = request.query.get('timestamps', 'true')
        since = number(request, 'since', 0) if 'since' in request.query else None
        if timestamps not in ('true', 'false') or since is not None and not 0 <= since <= 2**31 - 1:
            raise bad('Expected boolean timestamps and nonnegative seconds for since')
        return web.json_response({'text': await self.services.logs(
            request.match_info['id'], number(request, 'lines', 200), timestamps == 'true', since)})

    async def service_action(self, request):
        service_id, action = request.match_info['id'], request.match_info['action']
        audit_action = 'service.' + action if action in ('start', 'stop', 'restart') else 'service.action'
        async with self.audit(request, audit_action, service_id):
            data = await body(request)
            instance = string(data, 'instance', 128, optional=True) if data.get('instance') != '' else ''
            await self.services.act(service_id, action, instance, string(data, 'confirm', 201, optional=True))
        if self.events.interest.is_set():
            self.publish_services(await self.services.list())
        return web.Response(status=204)

    def publish_services(self, services):
        states = [{key: row[key] for key in ('id', 'state', 'health', 'ok')} for row in services['services']]
        self.events.publish('services', {'services': states, 'errors': services['errors']}, snapshot=True)

    async def app_catalog(self, request):
        if 'source' in request.query:
            sources = [self.docker.source(string(request.query, 'source'), write=True)]
        else:
            sources = [s for s in self.services.sources.values() if s.manage]
        return web.json_response(await apps.catalog(self.compose, sources))

    async def app_install(self, request):
        await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'terminal')
        job = apps.install(self.compose, request.match_info['id'], await body(request, strict=True), request[DEVICE])
        return web.json_response(job, status=202)

    async def docker_overview(self, request):
        return web.json_response(await self.compose.overview())

    async def image_update_list(self, request):
        return web.json_response(await self.image_updates.status())

    async def image_update_check(self, request):
        async with self.audit(request, 'docker.images.check.submit', 'Docker'):
            job = self.image_updates.submit(request[DEVICE])
        return web.json_response(job, status=202)

    async def image_update_settings(self, request):
        async with self.audit(request, 'docker.images.settings', 'Docker'):
            await self.image_updates.mode(await body(request))
        return web.Response(status=204)

    async def docker_image_update(self, request):
        target = request.match_info['id']
        self.docker.container(target)
        async with self.audit(request, 'docker.container.image_update.submit', target):
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'terminal')
            job = await self.docker_update.submit(target, await body(request), request[DEVICE])
        return web.json_response(job, status=202)

    async def backup_status(self, request):
        return web.json_response(await self.backups.status())

    async def backup_store_status(self, request):
        return web.json_response(await disk_work(self.backup_store.status))

    async def backup_store_client(self, request):
        identifier = request.match_info.get('id')
        operation = 'revoke' if identifier else 'add'
        async with self.audit(request, 'backup_store.client.' + operation, identifier):
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'files')
            data = await body(request)
            if identifier:
                await disk_work(self.backup_store.revoke, identifier, string(data, 'confirm', 120))
                return web.Response(status=204)
            client = await disk_work(self.backup_store.create_client, string(data, 'name', 120))
            return web.json_response(client, status=201, headers={'Cache-Control': 'no-store'})

    async def backup_store_rest(self, request):
        return await self.backup_store.rest(request)

    async def backup_repository_change(self, request):
        identifier = request.match_info.get('id')
        operation = (request.path.rsplit('/', 1)[-1] if identifier and request.method == 'POST'
                     else 'remove' if identifier else 'add')
        async with self.audit(request, 'backup.repository.' + operation, identifier):
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'files')
            data = await body(request)
            if operation == 'add':
                result = await self.backups.add_repository(data)
            elif operation == 'confirm':
                result = await self.backups.confirm_repository(identifier, data)
            elif operation == 'password':
                result = await disk_work(self.backups.show_password, identifier, data)
            else:
                await self.backups.remove_repository(identifier, data)
                return web.Response(status=204)
        return web.json_response(result, status=201 if operation == 'add' else 200,
                                 headers={'Cache-Control': 'no-store'})

    async def backup_plan_change(self, request):
        identifier = request.match_info.get('id')
        operation = (request.path.rsplit('/', 1)[-1] if identifier and request.method == 'POST'
                     else {'POST': 'add', 'PUT': 'edit', 'DELETE': 'remove'}[request.method])
        async with self.audit(request, 'backup.plan.' + operation, identifier), self.backups.repository_lock:
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'files')
            data = await body(request) if operation in ('add', 'edit') else {}
            existing = self.backups.plan_info(await disk_work(self.backups.plan, identifier)) if identifier else {}
            if self.backups.containers_for_plan(data) or existing.get('containers'):
                await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'terminal')
            if operation in ('add', 'edit'):
                return web.json_response(await self.backups.save_plan(data, identifier), status=201 if not identifier else 200)
            if operation == 'run':
                return web.json_response(await self.backups.enqueue(identifier, request[DEVICE]), status=202)
            if operation == 'cancel':
                await self.backups.cancel(identifier)
            else:
                await self.backups.remove_plan(identifier)
        return web.Response(status=204)

    async def backup_snapshots(self, request):
        return web.json_response(await self.backups.snapshots(request.match_info['id']))

    async def backup_snapshot_files(self, request):
        info = request.match_info
        return web.json_response(await self.backups.snapshot_files(info['id'], info['snapshot'],
                                                                   request.query.get('path', '/')))

    async def backup_restore(self, request):
        info = request.match_info
        async with self.audit(request, 'backup.restore.submit', info['id']):
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'files')
            job = await self.backups.restore(info['id'], info['snapshot'], await body(request), request[DEVICE])
        return web.json_response(job, status=202)

    async def docker_containers(self, request):
        return web.json_response(await self.docker.containers())

    async def docker_stats(self, request):
        return web.json_response(await self.docker.stats())

    async def docker_detail(self, request):
        return web.json_response(await self.docker.detail(request.match_info['id']))

    async def docker_job(self, request):
        return web.json_response(self.docker.job(request.match_info['id'], 'control' in request[DEVICE]['permissions']))

    async def docker_resources(self, request):
        source = self.docker.source(request.match_info['source'])
        kind = request.match_info['resource']
        result = {kind: await self.docker.resources(source, kind)}
        if kind == 'volumes':
            result['measuring'] = self.docker.volumes_measuring(source)
        return web.json_response(result)

    async def docker_usage(self, request):
        return web.json_response(await self.docker.usage(self.docker.source(request.match_info['source'])))

    async def docker_container_change(self, request):
        service_id = request.match_info['id']
        action = request.match_info.get('action')
        self.docker.container(service_id)
        operation = {'PATCH': 'update', 'DELETE': 'delete'}.get(request.method, action if action in DOCKER_ACTIONS else 'action')
        async with self.audit(request, 'docker.container.' + operation, service_id):
            await self.docker.change_container(service_id, request.method, action, await body(request))
        return web.Response(status=204)

    async def docker_resource_delete(self, request):
        source = self.docker.source(request.match_info['source'], write=True)
        kind = request.match_info['resource']
        target = resource_target(kind, request.match_info['id'])
        async with self.audit(request, f'docker.{kind}.delete', source.name + ':' + target):
            await self.docker.remove_resource(source, kind, target, await body(request))
        return web.Response(status=204)

    async def docker_submit(self, request):
        source = self.docker.source(request.match_info['source'], write=True)
        project, action = request.match_info.get('name'), request.match_info.get('action')
        operation = request.path.rsplit('/', 1)[-1]
        if action == 'up' or project is None and operation in ('containers', 'projects'):
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'terminal')
        data, device = await body(request), request[DEVICE]
        if project is not None:
            job = self.compose.submit(source, project, action, data, device)
        elif operation == 'containers':
            job = self.docker.create(source, data, device)
        elif operation == 'projects':
            job = self.compose.create(source, data, device)
        elif operation == 'images':
            fields(data, 'image')
            image = validation(data.get('image'), IMAGE, 'image')

            async def pull(job):
                return await self.docker.command(source, 'image', 'pull', '--', image, timeout=1800)

            job = self.docker.submit(source, 'image.pull', image, device, pull, key=('image', image), timeout=1800)
        else:
            fields(data, 'target')
            target = data.get('target')
            if target not in ('build_cache', 'dangling_images'):
                raise bad('Invalid prune target')

            async def prune(job):
                tool = 'builder' if target == 'build_cache' else 'image'
                return await self.docker.command(source, tool, 'prune', '--force')

            job = self.docker.submit(source, 'prune', target, device, prune, key=('prune', target))
        return web.json_response(job, status=202)

    async def file_places(self, request):
        return web.json_response({'places': await asyncio.to_thread(self.files.places)})

    async def file_list(self, request):
        path = string(request.query, 'path')
        reveal = query_reveal(request)
        async with self.audit(request, 'files.reveal', path) if reveal else nullcontext():
            return web.json_response(await asyncio.to_thread(self.files.list, path, reveal))

    async def file_search(self, request):
        path, text = string(request.query, 'path'), string(request.query, 'q', 256)
        return web.json_response(await asyncio.to_thread(self.files.search, path, text))

    async def file_text(self, request):
        path = string(request.query, 'path')
        reveal = query_reveal(request)
        async with self.audit(request, 'files.reveal', path) if reveal else nullcontext():
            return web.json_response(await asyncio.to_thread(self.files.text, path, reveal))

    async def download(self, request):
        raw = string(request.query, 'path')
        reveal = query_reveal(request)
        async with AsyncExitStack() as resources:
            async with self.audit(request, 'files.reveal', raw) if reveal else nullcontext():
                path, handle, info = await resources.enter_async_context(disk_context(self.files.download(raw, reveal)))
            return await self.stream_file(request, path.name, handle, info.st_size,
                                          path=path if PLATFORM == 'windows' else None)

    async def stream_file(self, request, name, handle, size, *, permission='files', path=None):
        status, start, stop = 200, 0, size
        headers = {'Content-Disposition': f"attachment; filename=download; filename*=UTF-8''{quote(name, safe='')}",
                   'X-Content-Type-Options': 'nosniff', 'Accept-Ranges': 'bytes',
                   'Content-Type': 'application/octet-stream'}
        ranges = request.headers.getall('Range', [])
        if ranges:
            try:
                if len(ranges) != 1 or re.fullmatch(r'bytes=-0+', ranges[0]):
                    raise ValueError
                span = request.http_range
                start = max(0, size + span.start) if span.start is not None and span.start < 0 else span.start or 0
                stop = size if span.stop is None else min(span.stop, size)
                if not 0 <= start < stop:
                    raise ValueError
            except ValueError:
                return web.json_response({'error': {'code': 'bad_range', 'message': 'The range is not available'}},
                                         status=416, headers={'Content-Range': f'bytes */{size}'})
            status = 206
            headers['Content-Range'] = f'bytes {start}-{stop - 1}/{size}'
        response = web.StreamResponse(status=status, headers=headers)
        response.content_length = stop - start
        await disk_work(handle.seek, start)
        check = self.transfer_check(request[AUTH_KEY], permission)
        await check(force=True)
        if path is not None:
            await asyncio.to_thread(self.files._canonical, path, True)
        try:
            await response.prepare(request)
            while start < stop:
                data = await disk_work(handle.read, min(CHUNK, stop - start))
                if not data:
                    if request.transport is not None:
                        request.transport.close()
                    return response
                await check()
                if path is not None:
                    await asyncio.to_thread(self.files._canonical, path, True)
                await response.write(data)
                start += len(data)
            await response.write_eof()
        except ConnectionError:
            response.force_close()
        except ApiError:
            if request.transport is not None:
                request.transport.abort()
        return response

    def transfer_check(self, key, permission='files'):
        checked = time.monotonic()

        async def check(force=False):
            nonlocal checked
            now = time.monotonic()
            if force or now - checked >= 0.25:
                await asyncio.to_thread(self.auth.require, key, permission)
                checked = now

        return check

    async def upload(self, request):
        pane = string(request.query, 'pane', 21, optional=True)
        chat = request.query.get('codex') == 'true'
        path = string(request.query, 'path', optional=pane is not None or chat)
        name = string(request.query, 'name', 240)
        key = request[AUTH_KEY]
        check = self.transfer_check(key)
        reveal = query_reveal(request)

        async def authorize_paste():
            await asyncio.to_thread(self.auth.require, key, 'files', False)
            await asyncio.to_thread(self.auth.require, key, 'terminal', False)

        if chat:
            if path or pane or reveal:
                raise bad('Chat uploads use the default folder')
            await asyncio.to_thread(self.auth.require, key, 'agents', False)
        if pane is not None:
            if path is not None:
                raise bad('Choose a folder or a pane')
            await authorize_paste()
            identity = await self.terminal.upload_pane(pane)

        async def chunks():
            async for chunk in request.content.iter_chunked(CHUNK):
                await check()
                yield chunk
            await check(force=True)

        audit_path = str((Path(path) if path is not None else Path.home() / 'Downloads' / 'PitoCORE') / name)
        async with self.audit(request, 'files.upload', None if chat else audit_path):
            await self.windows_control(request)
            if chat and PLATFORM == 'windows':
                path = str(await asyncio.to_thread(self.files.chat_folder))
            if request.content_length is not None and request.content_length > self.files.max_upload:
                raise ApiError(413, 'too_large', 'This file is larger than the limit')
            entry = await self.files.upload(path, name, chunks(), reveal)
        if pane is not None:
            try:
                async with self.audit(request, 'files.paste', entry['path']):
                    await self.terminal.paste_path(pane, identity, entry['path'], authorize_paste)
            except ApiError as error:
                entry.update(pasted=False, paste_error=error.code)
            else:
                entry['pasted'] = True
        return web.json_response(entry, status=201)

    async def file_save(self, request):
        if request.content_type == 'text/plain':
            path, version = string(request.query, 'path'), string(request.query, 'version', 64)
            reveal = query_reveal(request)
            if request.content_length is not None and request.content_length > TEXT_LIMIT:
                raise ApiError(413, 'too_large', 'This text is larger than the editing limit')
            data = bytearray()
            async for chunk in request.content.iter_chunked(CHUNK):
                data.extend(chunk)
                if len(data) > TEXT_LIMIT:
                    raise ApiError(413, 'too_large', 'This text is larger than the editing limit')
            try:
                text = data.decode('utf-8')
            except UnicodeError:
                raise bad('Expected valid UTF-8 text') from None
        else:
            data = await body(request)
            path, version = string(data, 'path'), string(data, 'version', 64)
            text, reveal = data.get('text'), body_reveal(data)
            if not isinstance(text, str):
                raise bad('text must be a string')
        async with self.audit(request, 'files.save', path):
            await self.windows_control(request)
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'files', False)
            return web.json_response(await disk_work(self.files.save, path, version, text, reveal))

    async def file_move(self, request):
        data = await body(request)
        path = string(data, 'path')
        folder = string(data, 'folder', optional=True)
        name = string(data, 'name', 240, optional=True)
        if folder is None and name is None:
            raise bad('A folder or new name is needed')
        destination = (Path(folder) if folder else Path(path).parent) / (name or Path(path).name)
        async with self.audit(request, 'files.move', f'{path} -> {destination}'):
            await self.windows_control(request)
            return web.json_response(await disk_work(self.files.move, path, folder, name, body_reveal(data)))

    async def file_trash(self, request):
        path = string(request.query, 'path')
        async with self.audit(request, 'files.trash', path):
            await self.windows_control(request)
            await disk_work(self.files.trash, path, query_reveal(request))
        return web.Response(status=204)

    async def mkdir(self, request):
        data = await body(request)
        path, name = string(data, 'path'), string(data, 'name', 240)
        reveal = body_reveal(data)
        async with self.audit(request, 'files.folder', str(Path(path) / name)):
            await self.windows_control(request)
            entry = await asyncio.to_thread(self.files.mkdir, path, name, reveal)
        return web.json_response(entry, status=201)

    async def scan_ports(self):
        local = await asyncio.to_thread(ports.listeners, {self.config.port})
        self.ports_until = time.monotonic() + 1
        return local

    async def local_ports(self, request):
        address = request.transport.get_extra_info('sockname') if request.transport is not None else None
        if self.port_scan is None or (self.port_scan.done() and time.monotonic() >= self.ports_until):
            self.port_scan = asyncio.create_task(self.scan_ports())
        local = await asyncio.shield(self.port_scan)
        if address and address[1] in local:
            return {port: owner for port, owner in local.items() if port != address[1]}
        return local

    async def port_list(self, request):
        local = await self.local_ports(request)
        return web.json_response({'ports': [{'port': port, 'program': owner[2]}
                                            for port, owner in sorted(local.items())]})

    async def port_tunnel(self, request):
        try:
            port = int(request.match_info['port'])
        except ValueError:
            raise bad('Expected a TCP port number') from None
        if not 1 <= port <= 65535:
            raise bad('Expected a TCP port number')
        ws = web.WebSocketResponse(timeout=1, heartbeat=30, compress=False, max_msg_size=ports.FRAME + 1)
        if not ws.can_prepare(request).ok:
            raise bad('A WebSocket upgrade is required')
        device = request[DEVICE]['id']
        if self.tunnels[device] >= ports.PER_DEVICE:
            raise ApiError(429, 'too_many_tunnels', 'This device has too many tunnels')
        self.tunnels[device] += 1
        writer = None
        code = WSCloseCode.INTERNAL_ERROR
        key = request[AUTH_KEY]
        try:
            ticket, _ = await asyncio.to_thread(self.auth.port_access, key)

            async def authorize(sent=False):
                return await asyncio.to_thread(self.auth.port_access, key, ticket, sent)

            owner = (await self.local_ports(request)).get(port)
            if owner is None:
                raise ApiError(404, 'port_unavailable', 'This port is not available')
            host = owner[3]
            try:
                await authorize()
                async with asyncio.timeout(3):
                    reader, writer = await asyncio.open_connection(host, port, limit=ports.FRAME)
            except (OSError, TimeoutError):
                raise ApiError(404, 'port_unavailable', 'This port is not available') from None
            await authorize()
            self.sockets.add(ws)
            await ws.prepare(request)
            code = await ports.relay(ws, reader, writer, authorize, self.events)
            return ws
        finally:
            if writer is not None:
                writer.transport.abort()
            self.sockets.discard(ws)
            self.tunnels[device] -= 1
            if not self.tunnels[device]:
                del self.tunnels[device]
            await close_socket(ws, code)

    async def terminal_list(self, request):
        sessions = await self.terminal_rows()
        return web.json_response({'sessions': sessions[:TERMINAL_LIMIT], 'more': len(sessions) > TERMINAL_LIMIT})

    async def terminal_rows(self):
        sessions = await self.terminal.sessions()
        if sessions and PLATFORM != 'windows':
            self.terminal_attention(sessions, await self.agents.sessions())
        return sessions

    @staticmethod
    def terminal_attention(sessions, agents):
        waiting = {row['session']: row['since'] for row in agents
                   if row['state'] in ('waiting_permission', 'waiting_answer')}
        for session in sessions:
            if session['id'] in waiting and not session.get('attention'):
                session['attention'] = {'kind': 'waiting', 'since': waiting[session['id']]}

    async def terminal_create(self, request):
        data = await body(request)
        name = string(data, 'name', 64)
        async with self.audit(request, 'terminal.create', name):
            await self.windows_control(request)
            options = {}
            if PLATFORM == 'windows':
                await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'files')
                options['shell'] = string(data, 'shell', 16, optional=True)
            result = await self.terminal.create(name, string(data, 'path'), **options)
        return web.json_response(result, status=201)

    async def terminal_rename(self, request):
        if PLATFORM == 'windows':
            session = request.match_info['id']
            async with self.audit(request, 'terminal.rename', session):
                await self.windows_control(request)
                await self.terminal.rename(session, string(await body(request), 'name', 64))
            return web.Response(status=204)
        await self.terminal.rename(request.match_info['id'], string(await body(request), 'name', 64))
        return web.Response(status=204)

    async def terminal_end(self, request):
        await self.windows_control(request)
        data = await body(request) if request.can_read_body else {}
        await self.terminal.end(request.match_info['id'], string(data, 'confirm', 256, optional=True),
                                partial(self.audit, request))
        return web.Response(status=204)

    async def terminal_windows(self, request):
        windows = await self.terminal.windows(request.match_info['id'])
        return web.json_response({'windows': windows[:TERMINAL_LIMIT], 'more': len(windows) > TERMINAL_LIMIT})

    async def terminal_new_window(self, request):
        data = await body(request)
        window = await self.terminal.new_window(request.match_info['id'], string(data, 'name', 64),
                                                string(data, 'path'))
        return web.json_response(window, status=201)

    async def terminal_window_rename(self, request):
        await self.terminal.change_window(request.match_info['id'], request.match_info['window'], 'rename',
                                          name=string(await body(request), 'name', 64))
        return web.Response(status=204)

    async def terminal_window_select(self, request):
        await self.terminal.change_window(request.match_info['id'], request.match_info['window'], 'select')
        return web.Response(status=204)

    async def terminal_window_close(self, request):
        await self.terminal.change_window(request.match_info['id'], request.match_info['window'], 'close',
                                          audit=partial(self.audit, request))
        return web.Response(status=204)

    async def terminal_panes(self, request):
        panes = await self.terminal.panes(request.match_info['id'], request.match_info['window'])
        return web.json_response({'panes': panes[:TERMINAL_LIMIT], 'more': len(panes) > TERMINAL_LIMIT})

    async def terminal_pane_action(self, request):
        info = request.match_info
        action = info['action']
        if action == 'split':
            data = await body(request)
            result = await self.terminal.change_pane(info['id'], info['window'], info['pane'], action,
                                                     string(data, 'path'), string(data, 'direction', 16))
            return web.json_response(result, status=201)
        if action == 'rename':
            title = string(await body(request), 'title', 120)
            await self.terminal.change_pane(info['id'], info['window'], info['pane'], action, title=title)
            return web.Response(status=204)
        if action not in ('select', 'zoom') or request.can_read_body:
            raise bad('Expected a pane select or zoom without a body')
        await self.terminal.change_pane(info['id'], info['window'], info['pane'], action)
        return web.Response(status=204)

    async def terminal_pane_close(self, request):
        info = request.match_info
        await self.terminal.change_pane(info['id'], info['window'], info['pane'], 'close',
                                        audit=partial(self.audit, request))
        return web.Response(status=204)

    async def terminal_scrollback(self, request):
        info = request.match_info
        return web.json_response(await self.terminal.scrollback(info['id'], info['window'], info['pane'],
                                                               number(request, 'lines', SCROLLBACK_LIMIT)))

    async def attach(self, request):
        key = request[AUTH_KEY]
        session = session_target(request.match_info['id'])
        ticket, resume = request[TERMINAL_TICKET]
        ws = web.WebSocketResponse(timeout=1, autoclose=False, autoping=False, compress=False,
                                   max_msg_size=64 * 1024)
        close_code = WSCloseCode.OK

        async def authorize(activity):
            return await asyncio.to_thread(self.auth.terminal_activity, key, ticket, activity)

        try:
            async with AsyncExitStack() as resources:
                async with self.audit(request, 'terminal.attach', session):
                    if not ws.can_prepare(request).ok:
                        raise bad('A WebSocket upgrade is required')
                    instance = await self.terminal.check(session)
                    if resume is not None and resume != instance:
                        raise ApiError(403, 'locked', 'Unlock before attaching to this session')
                    await authorize(None)
                    master = await resources.enter_async_context(
                        self.terminal.client(session, number(request, 'cols', 80), number(request, 'rows', 24)))
                self.sockets.add(ws)
                await ws.prepare(request)
                try:
                    close_code = await self.terminal.relay(master, ws, authorize)
                except ConnectionError:
                    await asyncio.to_thread(self.auth.terminal_dropped, key, ticket, session, instance)
                    raise
                if close_code in (WSCloseCode.OK, WSCloseCode.GOING_AWAY):
                    await asyncio.to_thread(self.auth.terminal_dropped, key, ticket, session, instance)
        except ConnectionError:
            if not ws.prepared:
                raise
        except ApiError as error:
            if not ws.prepared:
                raise
            if error.code == 'signed_out':
                close_code = SIGNED_OUT
            elif error.code == 'locked':
                close_code = LOCKED
            else:
                close_code = WSCloseCode.INTERNAL_ERROR
                log_failure('Terminal relay failed', error)
        except Exception as error:
            if not ws.prepared:
                raise
            close_code = WSCloseCode.INTERNAL_ERROR
            log_failure('Terminal relay failed', error)
        finally:
            self.sockets.discard(ws)
            await close_socket(ws, close_code)
        return ws

    async def windows_control(self, request):
        if PLATFORM == 'windows':
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'control')

    async def windows_unsupported(self, request):
        raise ApiError(409, 'unsupported', 'This feature is unavailable on Windows')

    async def audits(self, request):
        limit = max(1, min(number(request, 'limit', 200), 200))
        entries = await asyncio.to_thread(self.state.audits, limit + 1)
        if PLATFORM == 'windows' and 'files' not in request[DEVICE]['permissions']:
            for entry in entries:
                if entry['action'].startswith('files.'):
                    entry['target'] = None
        return web.json_response({'entries': entries[:limit], 'more': len(entries) > limit})

    def chat_key(self, request):
        key = request.match_info['id']
        if not THREAD_ID.fullmatch(key):
            raise bad('Invalid conversation ID')
        return key

    async def codex_info(self, request):
        return web.json_response(await self.chat.info())

    async def project_list(self, request):
        return web.json_response(await self.projects.listing())

    async def project_change(self, request):
        async with self.audit(request, 'projects.save', None):
            await asyncio.to_thread(self.projects.change, await body(request, strict=True))
        return web.Response(status=204)

    async def codex_threads(self, request):
        return web.json_response(await self.chat.threads(request.query))

    async def codex_authorize(self, request, access, *, files=False):
        device = await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'agents', False)
        permissions = device['permissions']
        if (access == 'full' and 'terminal' not in permissions) or (files and 'files' not in permissions):
            raise ApiError(403, 'not_permitted', 'This device does not have that permission')

    async def codex_new(self, request):
        result = None
        try:
            data = await body(request, strict=True)
            alert = 'alert' in data
            if alert:
                await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'view', False)
                if set(data) != {'alert', 'access'} or data['access'] != 'read':
                    raise bad('Alert conversations start read-only')
                data = dict(folder=await alert_context.workspace(self, data['alert']), access='read')
            result = await self.chat.create(data, partial(self.codex_authorize, request), alert=alert)
        finally:
            await asyncio.to_thread(self.state.audit, request[DEVICE], 'codex.start',
                                    result['id'] if result else None, 'ok' if result else 'failed')
        return web.json_response(result, status=201)

    async def codex_history(self, request):
        return web.json_response(await self.chat.history(self.chat_key(request), request.query.get('cursor')))

    async def codex_change(self, request):
        key = self.chat_key(request)

        async def authorize():
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'agents', False)

        async with self.audit(request, 'codex.change', key):
            await self.chat.change(key, await body(request, strict=True), authorize)
        return web.Response(status=204)

    async def codex_message(self, request):
        key = self.chat_key(request)
        async with self.audit(request, 'codex.message', key):
            data = await body(request, strict=True)

            check = partial(self.codex_authorize, request, files=bool(data.get('files')))
            await self.chat.message(key, data, check)
        return web.Response(status=204)

    async def codex_stop(self, request):
        key = self.chat_key(request)
        async with self.audit(request, 'codex.stop', key):
            await self.chat.stop(key)
        return web.Response(status=204)

    async def codex_answer(self, request):
        key = self.chat_key(request)
        async with self.audit(request, 'codex.decision', key):
            data = await body(request, strict=True)

            async def check():
                await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'agents',
                                        unlock=data.get('decision') != 'deny')

            await self.chat.answer(key, request.match_info['request'], data, check)
        return web.Response(status=204)

    async def codex_events(self, request):
        key = self.chat_key(request)
        ws = web.WebSocketResponse(timeout=1, heartbeat=60, compress=False, max_msg_size=4096)
        if not ws.can_prepare(request).ok:
            raise bad('A WebSocket upgrade is required')
        room, _ = await self.chat.lookup(key)

        async def check():
            await asyncio.to_thread(self.auth.require, request[AUTH_KEY], 'agents', False)

        self.sockets.add(ws)
        code = 1000
        try:
            await ws.prepare(request)
            code = await self.chat.relay(ws, room, check)
        except (TimeoutError, ConnectionError):
            code = 1001
        finally:
            self.sockets.discard(ws)
            await close_socket(ws, code)
        return ws

    async def claude_remote(self, request):
        return web.json_response(await self.remote.status())

    async def claude_change(self, request):
        async with self.audit(request, 'claude.remote', None):
            await self.remote.change(await body(request, strict=True))
        return web.Response(status=204)

    async def agent_start(self, request):
        data = await body(request)
        agent, folder = string(data, 'agent', 10), string(data, 'folder')
        resume = string(data, 'resume', 128, optional=True)
        async with self.audit(request, 'agent.start', agent):
            result = await self.agents.start(agent, folder, resume)
        return web.json_response(result, status=201)

    async def agent_installed(self, request):
        return web.json_response(await self.agents.installed())

    async def agent_sessions(self, request):
        return web.json_response({'sessions': await self.agents.sessions()})

    async def agent_recent(self, request):
        return web.json_response(await self.agents.recent())

    async def agent_usage(self, request):
        return web.json_response(self.usage.read())

    async def agent_requests(self, request):
        return web.json_response({'requests': self.agents.requests()})

    async def agent_answer(self, request):
        data = await body(request)
        choice = string(data, 'decision', 8)
        key = request[AUTH_KEY]
        device = request[DEVICE] if choice in ('terminal', 'deny') else await asyncio.to_thread(self.auth.require, key, 'agents')
        await self.agents.answer(request.match_info['id'], choice, data.get('answers'), key, device)
        return web.Response(status=204)

    async def event_stream(self, request):
        stream = request.query.get('stream')
        after = number(request, 'after', 0) if 'after' in request.query else None
        if after is not None and after < 0:
            raise bad('after must be a nonnegative counter')
        ws = web.WebSocketResponse(timeout=1, heartbeat=60, compress=False, max_msg_size=4096)
        if not ws.can_prepare(request).ok:
            raise bad('A WebSocket upgrade is required')
        self.sockets.add(ws)
        code = WSCloseCode.OK
        try:
            await ws.prepare(request)
            code = await self.events.relay(ws, request[AUTH_KEY], stream, after)
        except (TimeoutError, ConnectionError):
            code = WSCloseCode.GOING_AWAY
        except Exception as error:
            if not ws.prepared:
                raise
            log_failure('Event stream failed', error)
            code = WSCloseCode.INTERNAL_ERROR
        finally:
            self.sockets.discard(ws)
            await close_socket(ws, code)
        return ws

    async def monitor_events(self, kind, interval):
        while True:
            await self.events.interest.wait()
            try:
                if kind == 'services':
                    self.publish_services(await self.services.list(use_last=True))
                else:
                    if PLATFORM == 'windows':
                        terminals = await self.terminal.sessions()
                        self.events.publish('terminal', {'sessions': terminals[:TERMINAL_LIMIT]},
                                            'terminal', snapshot=True)
                        await asyncio.sleep(interval)
                        continue
                    terminals = await self.agents.terminal_snapshot()
                    agents = await self.agents.sessions()
                    self.terminal_attention(terminals, agents)
                    self.events.publish('terminal', {'sessions': terminals[:TERMINAL_LIMIT]}, 'terminal', snapshot=True)
                    self.events.publish('agents', {'sessions': agents[:TERMINAL_LIMIT]}, 'agents', snapshot=True)
            except ApiError:
                pass
            except Exception as error:
                log_failure('Event snapshot failed', error)
            await asyncio.sleep(interval)

    async def monitor_access(self, version):
        while True:
            await asyncio.sleep(2 if PLATFORM == 'windows' else 5)
            # The Linux CLI also signals the service through the hook socket.
            try:
                current = (await asyncio.to_thread(self.state.one, 'PRAGMA data_version'))[0]
                if current != version:
                    self.events.access_changed()
                version = current
            except Exception as error:
                log_failure('Device access check failed', error)

ROUTES = (
    ('GET', '/hello', None, 'hello'),
    ('POST', '/pair', None, 'pair'),
    ('POST', '/pair/status', None, 'pair_status'),
    ('POST', '/auth/challenge', None, 'challenge'),
    ('POST', '/auth/session', None, 'session'),
    ('POST', '/auth/unlock', 'session', 'unlock'),
    ('POST', '/auth/lock', 'session', 'lock'),
    ('DELETE', '/auth/session', 'session', 'sign_out'),
    ('GET', '/group', 'view', 'group_list'),
    ('POST', '/group', 'view', 'group_submit'),
    ('PUT', '/devices/me/keys', 'session', 'device_rekey'),
    ('DELETE', '/devices/{id}', 'terminal', 'device_revoke'),
    ('PUT', '/join/{id}', 'terminal', 'join_put'),
    ('POST', '/join/{id}', None, 'join_post'),
    ('GET', '/join/{id}', None, 'join_get'),
    ('GET', '/machine', 'view', 'machine'),
    ('GET', '/machine/screen', 'control', 'machine_screen'),
    ('GET', '/machine/history', 'view', 'machine_history'),
    ('GET', '/battery', 'view', 'battery_status'),
    ('PUT', '/battery/shutdown', 'control', 'battery_configure'),
    ('POST', '/battery/shutdown/cancel', 'control', 'battery_cancel'),
    ('GET', '/machine/processes', 'view', 'machine_processes'),
    ('POST', '/wake', 'control', 'wake_machine'),
    ('GET', '/monitor', 'view', 'monitor'),
    ('GET', '/alerts', 'view', 'alert_list'),
    ('GET', '/diagnostics', 'control', 'diagnostic_report'),
    ('GET', '/remedies', 'view', 'remedy_list'),
    ('PUT', '/remedies', 'control', 'remedy_change'),
    ('GET', '/remedies/disk/preview', 'control', 'remedy_preview'),
    ('GET', '/alerts/{id}/context', 'agents', 'alert_context'),
    ('POST', '/alerts/test', 'view', 'alert_test'),
    ('GET', '/alerts/settings', 'view', 'alert_settings'),
    ('PUT', '/alerts/settings', 'control', 'alert_configure'),
    ('GET', '/updates', 'view', 'update_list'),
    ('POST', '/updates/check', 'view', 'update_check'),
    ('GET', '/updates/app/{platform:android|windows}', 'view', 'update_app'),
    ('POST', '/updates/app', 'control', 'update_windows_app'),
    ('POST', '/updates/core', 'control', 'update_core'),
    ('GET', '/jobs/{id:[a-f0-9]{32}}', 'view', 'job'),
    ('GET', '/services', 'view', 'service_list'),
    ('GET', '/logs', 'view', 'merged_logs'),
    ('POST', '/logs/redact', 'view', 'log_export'),
    ('GET', '/logs/live', 'view', 'live_logs'),
    ('GET', '/services/{id}/logs', 'view', 'service_logs'),
    ('POST', '/services/{id}/{action}', 'control', 'service_action'),
    ('GET', '/apps', 'view', 'app_catalog'),
    ('POST', '/apps/{id}', 'control', 'app_install'),
    ('GET', '/docker', 'view', 'docker_overview'),
    ('GET', '/docker/containers', 'view', 'docker_containers'),
    ('GET', '/docker/stats', 'view', 'docker_stats'),
    ('GET', '/docker/updates', 'view', 'image_update_list'),
    ('POST', '/docker/updates/check', 'control', 'image_update_check'),
    ('PUT', '/docker/updates/settings', 'control', 'image_update_settings'),
    ('GET', '/docker/containers/{id:docker:[^/]+}', 'view', 'docker_detail'),
    ('POST', '/docker/containers/{id}/update', 'control', 'docker_image_update'),
    ('POST', '/docker/containers/{id}/{action}', 'control', 'docker_container_change'),
    ('PATCH', '/docker/containers/{id}', 'control', 'docker_container_change'),
    ('DELETE', '/docker/containers/{id}', 'control', 'docker_container_change'),
    ('POST', '/docker/{source}/containers', 'control', 'docker_submit'),
    ('POST', '/docker/{source}/projects/{name}/{action}', 'control', 'docker_submit'),
    ('POST', '/docker/{source}/projects', 'control', 'docker_submit'),
    ('GET', '/docker/{source}/{resource:images|volumes|networks}', 'view', 'docker_resources'),
    ('DELETE', '/docker/{source}/{resource:images|volumes|networks}/{id}', 'control', 'docker_resource_delete'),
    ('POST', '/docker/{source}/images', 'control', 'docker_submit'),
    ('GET', '/docker/{source}/usage', 'view', 'docker_usage'),
    ('POST', '/docker/{source}/prune', 'control', 'docker_submit'),
    ('GET', '/docker/jobs/{id:[a-f0-9]{32}}', 'view', 'docker_job'),
    ('GET', '/backups', 'files', 'backup_status'),
    ('POST', '/backups/repositories', 'control', 'backup_repository_change'),
    ('POST', '/backups/repositories/{id:[a-f0-9]{32}}/confirm', 'control', 'backup_repository_change'),
    ('POST', '/backups/repositories/{id:[a-f0-9]{32}}/password', 'control', 'backup_repository_change'),
    ('DELETE', '/backups/repositories/{id:[a-f0-9]{32}}', 'control', 'backup_repository_change'),
    ('POST', '/backups/plans', 'control', 'backup_plan_change'),
    ('PUT', '/backups/plans/{id:[a-f0-9]{32}}', 'control', 'backup_plan_change'),
    ('DELETE', '/backups/plans/{id:[a-f0-9]{32}}', 'control', 'backup_plan_change'),
    ('POST', '/backups/plans/{id:[a-f0-9]{32}}/run', 'control', 'backup_plan_change'),
    ('POST', '/backups/plans/{id:[a-f0-9]{32}}/cancel', 'control', 'backup_plan_change'),
    ('GET', '/backups/repositories/{id:[a-f0-9]{32}}/snapshots', 'files', 'backup_snapshots'),
    ('GET', '/backups/repositories/{id:[a-f0-9]{32}}/snapshots/{snapshot}/files', 'files', 'backup_snapshot_files'),
    ('POST', '/backups/repositories/{id:[a-f0-9]{32}}/snapshots/{snapshot}/restore', 'control', 'backup_restore'),
    ('GET', '/backup-store', 'view', 'backup_store_status'),
    ('POST', '/backup-store/clients', 'control', 'backup_store_client'),
    ('DELETE', f'/backup-store/clients/{{id:{STORE_CLIENT}}}', 'control', 'backup_store_client'),
    ('POST', f'/backup-store/{{id:{STORE_CLIENT}}}/', 'backup_store', 'backup_store_rest'),
    ('DELETE', f'/backup-store/{{id:{STORE_CLIENT}}}/', 'backup_store', 'backup_store_rest'),
    ('HEAD', f'/backup-store/{{id:{STORE_CLIENT}}}/config', 'backup_store', 'backup_store_rest'),
    ('GET', f'/backup-store/{{id:{STORE_CLIENT}}}/config', 'backup_store', 'backup_store_rest'),
    ('POST', f'/backup-store/{{id:{STORE_CLIENT}}}/config', 'backup_store', 'backup_store_rest'),
    ('GET', f'/backup-store/{{id:{STORE_CLIENT}}}/{{kind:{STORE_KIND}}}/', 'backup_store', 'backup_store_rest'),
    ('HEAD', f'/backup-store/{{id:{STORE_CLIENT}}}/{{kind:{STORE_KIND}}}/{{name:{STORE_NAME}}}',
     'backup_store', 'backup_store_rest'),
    ('GET', f'/backup-store/{{id:{STORE_CLIENT}}}/{{kind:{STORE_KIND}}}/{{name:{STORE_NAME}}}',
     'backup_store', 'backup_store_rest'),
    ('POST', f'/backup-store/{{id:{STORE_CLIENT}}}/{{kind:{STORE_KIND}}}/{{name:{STORE_NAME}}}',
     'backup_store', 'backup_store_rest'),
    ('DELETE', f'/backup-store/{{id:{STORE_CLIENT}}}/{{kind:{STORE_KIND}}}/{{name:{STORE_NAME}}}',
     'backup_store', 'backup_store_rest'),
    ('GET', '/files/places', 'files', 'file_places'),
    ('GET', '/files/list', 'files', 'file_list'),
    ('GET', '/files/search', 'files', 'file_search'),
    ('GET', '/files/text', 'files', 'file_text'),
    ('PUT', '/files/text', 'files', 'file_save'),
    ('PATCH', '/files/item', 'files', 'file_move'),
    ('DELETE', '/files/item', 'files', 'file_trash'),
    ('GET', '/files/content', 'files', 'download'),
    ('PUT', '/files/content', 'files', 'upload'),
    ('POST', '/files/folder', 'files', 'mkdir'),
    ('GET', '/ports', 'ports', 'port_list'),
    ('GET', '/ports/{port}/tunnel', 'ports', 'port_tunnel'),
    ('GET', '/terminal/sessions', 'terminal', 'terminal_list'),
    ('POST', '/terminal/sessions', 'terminal', 'terminal_create'),
    ('PATCH', '/terminal/sessions/{id}', 'terminal', 'terminal_rename'),
    ('DELETE', '/terminal/sessions/{id}', 'terminal', 'terminal_end'),
    ('GET', '/terminal/sessions/{id}/attach', 'terminal', 'attach'),
    ('GET', '/terminal/sessions/{id}/windows', 'terminal', 'terminal_windows'),
    ('POST', '/terminal/sessions/{id}/windows', 'terminal', 'terminal_new_window'),
    ('PATCH', '/terminal/sessions/{id}/windows/{window}', 'terminal', 'terminal_window_rename'),
    ('DELETE', '/terminal/sessions/{id}/windows/{window}', 'terminal', 'terminal_window_close'),
    ('POST', '/terminal/sessions/{id}/windows/{window}/select', 'terminal', 'terminal_window_select'),
    ('GET', '/terminal/sessions/{id}/windows/{window}/panes', 'terminal', 'terminal_panes'),
    ('POST', '/terminal/sessions/{id}/windows/{window}/panes/{pane}/{action}', 'terminal', 'terminal_pane_action'),
    ('DELETE', '/terminal/sessions/{id}/windows/{window}/panes/{pane}', 'terminal', 'terminal_pane_close'),
    ('GET', '/terminal/sessions/{id}/windows/{window}/panes/{pane}/scrollback', 'terminal', 'terminal_scrollback'),
    ('GET', '/codex', 'agents', 'codex_info'),
    ('GET', '/projects', 'agents', 'project_list'),
    ('PUT', '/projects', 'agents', 'project_change'),
    ('GET', '/codex/threads', 'agents', 'codex_threads'),
    ('POST', '/codex/threads', 'agents', 'codex_new'),
    ('GET', '/codex/threads/{id}', 'agents', 'codex_history'),
    ('PATCH', '/codex/threads/{id}', 'agents', 'codex_change'),
    ('POST', '/codex/threads/{id}/messages', 'agents', 'codex_message'),
    ('POST', '/codex/threads/{id}/stop', 'agents', 'codex_stop'),
    ('POST', '/codex/threads/{id}/requests/{request}', 'agents', 'codex_answer'),
    ('GET', '/codex/threads/{id}/events', 'agents', 'codex_events'),
    ('GET', '/claude/remote', 'agents', 'claude_remote'),
    ('PUT', '/claude/remote', 'agents', 'claude_change'),
    ('GET', '/agents/installed', 'agents', 'agent_installed'),
    ('POST', '/agents/start', 'agents', 'agent_start'),
    ('GET', '/agents/sessions', 'agents', 'agent_sessions'),
    ('GET', '/agents/recent', 'agents', 'agent_recent'),
    ('GET', '/agents/requests', 'agents', 'agent_requests'),
    ('POST', '/agents/requests/{id}', 'agents', 'agent_answer'),
    ('GET', '/agents/usage', 'agents', 'agent_usage'),
    ('GET', '/events', 'view', 'event_stream'),
    ('GET', '/audit', 'view', 'audits'),
)


async def collect_battery(app):
    core = app[CORE]
    await core.battery.start(await core.watch.settings())
    await core.battery.tick()
    task = asyncio.create_task(core.battery.run())
    try:
        yield
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


async def collect_metrics(app):
    core = app[CORE]
    metrics = core.metrics
    history = await asyncio.to_thread(History, core.config.data_dir, core.config.history_days,
                                      metrics.seconds, metrics.wall, metrics.clock)
    metrics.history_log = history

    async def observe(sample):
        try:
            await core.battery.health(sample)
        except Exception as error:
            log_failure('Battery health write failed', error)
        try:
            await core.watch.sample(sample, history)
            core.watch.problem = None
        except Exception as error:
            core.watch.problem = 'sample_failed'
            log_failure('Alert sampling failed', error)

    metrics.on_sample = observe
    try:
        await metrics.collect()
        task = asyncio.create_task(metrics.run())
        try:
            yield
        finally:
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task
    finally:
        await disk_work(history.close)


async def close_socket(ws, code):
    if ws.prepared:
        with suppress(TimeoutError, ConnectionError):
            await asyncio.wait_for(ws.close(code=code, drain=False), 2)


async def collect_events(app):
    core = app[CORE]
    await core.alerts.start()
    await core.updates.app.recover()
    try:
        await core.updates.scan()
    except OSError as error:
        log_failure('Release scan failed', error)
    loop = asyncio.get_running_loop()

    def notify():
        loop.call_soon_threadsafe(core.events.access_changed)

    async def maintain_updates():
        while True:
            results = await asyncio.gather(core.updates.scan(), core.updates.recover_periodic(),
                                           core.updates.refresh(), core.updates.resume_app(), return_exceptions=True)
            for result in results:
                if isinstance(result, Exception):
                    log_failure('Update maintenance failed', result)
            await asyncio.sleep(2 if core.updates.app.queued else RECOVERY_SECONDS)

    core.auth.on_access_change = core.state.on_revoke = notify
    try:
        async with core.agents.listen():
            version = (await asyncio.to_thread(core.state.one, 'PRAGMA data_version'))[0]
            tasks = [asyncio.create_task(core.monitor_events('tmux', 5)), asyncio.create_task(core.monitor_access(version))]
            if PLATFORM != 'windows':
                tasks.append(asyncio.create_task(core.monitor_events('services', 15)))
            tasks.append(asyncio.create_task(core.watch.run(core.publish_services, core.events.interest)))
            tasks.append(asyncio.create_task(core.watch.expire_mute()))
            tasks.append(asyncio.create_task(core.remote.run()))
            tasks.append(asyncio.create_task(maintain_updates()))
            try:
                yield
            finally:
                for task in tasks:
                    task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)
    finally:
        core.auth.on_access_change = core.state.on_revoke = None


async def close_sockets(app):
    core = app[CORE]
    await core.usage.close()
    await core.chat.close()
    await asyncio.gather(core.docker.close(), *(close_socket(ws, WSCloseCode.GOING_AWAY) for ws in tuple(core.sockets)),
                         return_exceptions=True)
    if isinstance(core.terminal, TerminalWindows):
        await core.terminal.close()


async def collect_backups_and_image_updates(app):
    core = app[CORE]

    async def keep(worker):
        while True:
            try:
                await worker()
                return
            except Exception as error:
                log_failure('A background worker failed and will start again', error)
                await asyncio.sleep(60)

    workers = (core.backups.scheduler, core.image_updates.schedule, core.docker_update.maintain)
    tasks = [asyncio.create_task(keep(worker)) for worker in workers]
    try:
        yield
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def collect_backup_store(app):
    store = app[CORE].backup_store
    await disk_work(store.expire, True)
    task = asyncio.create_task(store.maintain())
    try:
        yield
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


def create_app(config, state, *, auth=None, metrics=None, services=None, terminal=None):
    app = web.Application(client_max_size=JSON_LIMIT + 1, middlewares=[guard],
                          handler_args={'auto_decompress': False})
    core = Core(config, state, auth if auth is not None else Auth(state),
                metrics if metrics is not None else Metrics(config.sample_seconds),
                services if services is not None else Services(config), terminal)
    app[CORE] = core
    app.cleanup_ctx.append(collect_battery)
    app.cleanup_ctx.append(collect_metrics)
    app.cleanup_ctx.append(collect_events)
    if PLATFORM == 'linux':
        app.cleanup_ctx.append(collect_backups_and_image_updates)
    if config.backup_store is not None:
        app.cleanup_ctx.append(collect_backup_store)
    app.on_shutdown.append(close_sockets)
    for method, path, permission, name in ROUTES:
        unavailable = (PLATFORM == 'windows' and name != 'agent_usage'
                       and path.startswith(('/logs', '/apps', '/docker', '/services/', '/ports', '/agents', '/backups', '/remedies')))
        app.router.add_route(method, PREFIX + path, core.bind(name, permission, unavailable=unavailable))
    return app
