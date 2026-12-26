"""One local Codex app-server shared by authorized chat clients."""
import asyncio
import json
import re
from pathlib import Path

from . import PLATFORM
from .codex_items import DELTAS, REQUESTS, cap, decision, item, problem, request, timing, turn
from .codex_rpc import Rpc, executable
from .errors import ApiError, bad, missing
from .events import wake_on

ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}')
IDLE = 1800
SEND_TIMEOUT = 3
FRAMES = 64
ACCESS = ('read', 'ask', 'auto', 'full')


def folder(files, raw):
    path = files.resolve(raw)
    if not path.is_dir():
        raise bad('Choose a folder')
    return str(path)


def one_line(value, limit):
    if not isinstance(value, str) or not value.strip() or len(value) > limit or not value.isprintable():
        raise bad(f'Enter a name of 1 to {limit} characters on one line')


def codex_folder(files, raw):
    if PLATFORM == 'windows' and isinstance(raw, str):
        raw = raw.removeprefix('\\\\?\\')
    return folder(files, raw)


def label(value):
    return value if isinstance(value, str) and value and len(value) <= 256 else None


def inputs(files, data):
    text = data.get('text')
    paths = data.get('files', [])
    if not isinstance(text, str) or not text.strip() or len(text) > 32768:
        raise bad('A message of up to 32768 characters is required')
    if not isinstance(paths, list) or len(paths) > 16:
        raise bad('Attach up to 16 files')
    images = []
    for raw in paths:
        path = files.resolve(raw)
        if path.parent != Path.home() / 'Downloads' / 'PitoCORE' or not path.is_file():
            raise bad('Choose a file uploaded for chat')
        if path.suffix.lower() in ('.png', '.jpg', '.jpeg', '.webp', '.gif'):
            images.append(dict(type='localImage', path=str(path)))
        else:
            text += '\n' + str(path)
    return [dict(type='text', text=text), *images]


def options(data, allowed):
    if data.keys() - {'access', 'model', 'effort'} - allowed or data.get('access', 'ask') not in ACCESS:
        raise bad('Invalid chat settings')
    if 'force' in data and type(data['force']) is not bool:
        raise bad('force must be a boolean')
    for key in ('model', 'effort'):
        if key in data and (not isinstance(data[key], str) or not 0 < len(data[key]) <= 256):
            raise bad('Invalid model or effort')


def policy(path, settings, message=False):
    access = settings.get('access', 'ask')
    args = dict(cwd=path, approvalPolicy='never' if access == 'full' else 'on-request',
                approvalsReviewer='auto_review' if access == 'auto' else 'user')
    if settings.get('model'):
        args['model'] = settings['model']
    if message:
        if access == 'full':
            args['sandboxPolicy'] = dict(type='dangerFullAccess')
        elif access == 'read':
            args['sandboxPolicy'] = dict(type='readOnly', networkAccess=False)
        else:
            args['sandboxPolicy'] = dict(type='workspaceWrite', networkAccess=False, writableRoots=[path])
        if settings.get('effort'):
            args['effort'] = settings['effort']
    else:
        args['sandbox'] = {'read': 'read-only', 'full': 'danger-full-access'}.get(access, 'workspace-write')
        config = {}
        if access in ('ask', 'auto'):
            config['sandbox_workspace_write'] = {'network_access': False}
        if settings.get('effort'):
            config['model_reasoning_effort'] = settings['effort']
        if config:
            args['config'] = config
    return args


class Room:
    def __init__(self, chat, key, path):
        self.chat, self.key, self.path = chat, key, path
        self.state, self.since = 'idle', chat.state.clock()
        self.turn = self.last = self.timer = self.error = None
        self.started = self.seconds = None
        self.loaded = self.new = self.starting = self.cut = False
        self.items, self.pending, self.settings = {}, {}, {}
        self.changes = {}  # Item ID to the text added since the last frame, or None to send the whole item.
        self.listeners = set()

    def change(self, state):
        if self.state != state:
            self.state, self.since = state, self.chat.state.clock()
            self.chat.publish()
        self.flush(full=True)

    def snapshot(self):
        return dict(type='snapshot', state=self.state, turn=self.turn or self.last, items=list(self.items.values()),
                    requests=[entry[1] for entry in self.pending.values()], cut=self.cut,
                    error=self.error, started=self.started, seconds=self.seconds)

    def flush(self, full=False):
        if self.timer:
            self.timer.cancel()
            self.timer = None
        size = 0
        for key in reversed(list(self.items)):
            size += len(json.dumps(self.items[key], ensure_ascii=False).encode())
            if size > 512 * 1024:
                del self.items[key]
                self.cut = full = True
        changes, self.changes = self.changes, {}
        if self.listeners and (full or changes):
            frame = self.snapshot() if full else dict(
                type='items', turn=self.turn,
                items=[self.items[key] for key, added in changes.items() if added is None],
                added=[dict(id=key, text=added) for key, added in changes.items() if added is not None])
            frame = json.dumps(frame, ensure_ascii=False)
            for queue in self.listeners:
                if queue.full():
                    while not queue.empty():
                        queue.get_nowait()
                    queue.put_nowait(None)
                else:
                    queue.put_nowait(frame)

    def begin(self, key, started=None):
        if self.turn == key:
            if self.started is None and started is not None:
                self.started = started
                self.flush(full=True)
            return
        self.items.clear()
        self.changes.clear()
        self.cut = False
        self.turn, self.last, self.error = key, key, None
        self.started, self.seconds = started, None
        self.new = False
        self.change('working')

    def end(self, state):
        self.turn = None
        self.pending.clear()
        self.change(state)
        self.chat.touch()

    def update(self, method, p):
        if method == 'turn/started':
            if self.starting or p['turn']['id'] == self.turn:
                self.begin(p['turn']['id'], timing(p['turn'])[0])
            return
        if not self.turn or p.get('turnId', self.turn) != self.turn:
            return
        if method == 'turn/completed' and p['turn']['id'] == self.turn:
            self.error = problem(p['turn'])
            self.started, self.seconds = timing(p['turn'], self.started)
            self.end('failed' if p['turn'].get('status') == 'failed' else 'idle')
            return
        if method == 'serverRequest/resolved':
            for key, (rpc_id, _) in list(self.pending.items()):
                if rpc_id == p.get('requestId'):
                    del self.pending[key]
                    self.change('waiting' if self.pending else 'working')
            return
        if method in ('item/started', 'item/completed'):
            row = item(p['item'])
            self.items[row['id']] = row
            self.changes[row['id']] = None
        elif method in DELTAS:
            kind, key, delta = DELTAS[method], p['itemId'], p.get('delta') or ''
            if key not in self.items:
                self.items[key] = dict(id=key, kind=kind, cut=False)
                if kind == 'assistant':
                    self.items[key]['final'] = True
                elif kind == 'command':
                    self.items[key]['seconds'] = None
                self.changes[key] = None
            row, field = self.items[key], 'output' if kind == 'command' else 'text'
            before, cut = row.get(field, ''), row['cut']
            row[field] = cap(row, before + delta, tail=field == 'output')
            if row['cut'] and not cut:
                self.changes[key] = None
            elif self.changes.get(key, '') is not None:
                # The app keeps the tail of the output itself. A full text takes nothing more.
                self.changes[key] = self.changes.get(key, '') + (delta if field == 'output' else row[field][len(before):])
        elif method == 'turn/plan/updated':
            text = '\n'.join(f"{s.get('status', '')} · {s.get('step', '')}" for s in p.get('plan') or [])
            self.items['plan'] = item(dict(type='plan', id='plan', text=text))
            self.changes['plan'] = None
        else:
            return
        while len(self.items) > 256:
            oldest = next(iter(self.items))
            del self.items[oldest]
            self.changes.pop(oldest, None)
            self.cut = True
        if not self.timer:
            self.timer = asyncio.get_running_loop().call_later(.1, self.flush)


class CodexChat:
    def __init__(self, config, state, files, events):
        self.state, self.files, self.events = state, files, events
        self.rpc = Rpc(config, self.receive, self.lost)
        self.rooms = {}
        self.lock = asyncio.Lock()
        self.timer = None

    def touch(self):
        if self.timer:
            self.timer.cancel()
        self.timer = asyncio.get_running_loop().call_later(IDLE, lambda: asyncio.create_task(self.expire()))

    async def expire(self):
        if self.rpc.pending or self.lock.locked() or any(r.turn or r.pending or r.listeners for r in self.rooms.values()):
            self.touch()
        else:
            await self.close()

    async def close(self):
        await self.rpc.close()
        if self.timer:
            self.timer.cancel()
        for room in self.rooms.values():
            if room.timer:
                room.timer.cancel()

    def publish(self):
        rows = [dict(id=r.key, state=r.state, since=r.since) for r in self.rooms.values() if r.last]
        self.events.publish('codex', rows, 'agent_notices', snapshot=True)

    def lost(self):
        for room in self.rooms.values():
            room.loaded = False
            if room.turn or room.starting:
                room.end('failed')

    def receive(self, packet):
        p = packet.get('params') or {}
        method = packet['method']
        room = self.rooms.get(p.get('threadId'))
        if 'id' in packet:
            kind = REQUESTS.get(method)
            if (room and kind and room.turn and room.turn == p.get('turnId') and len(room.pending) < 8
                    and not any(key == packet['id'] for key, _ in room.pending.values())):
                row = request(kind, p, room.items.get(p.get('itemId')))
                room.pending[row['id']] = packet['id'], row
                room.change('waiting')
            else:
                return {'id': packet['id'], 'error': {'code': -32601, 'message': 'Unsupported request'}}
        elif room:
            room.update(method, p)

    async def ready(self):
        await self.rpc.start()
        self.touch()

    async def info(self):
        if not executable(self.rpc.config, 'codex'):
            return dict(installed=False, signed_in=False, version=None, models=[])
        await self.ready()
        signed = bool((await self.rpc.call('account/read', {'refreshToken': False})).get('account'))
        models = []
        if signed:
            page = await self.rpc.call('model/list', {'limit': 100})
            for m in page.get('data', [])[:100]:
                if m.get('id') and not m.get('hidden'):
                    models.append(dict(id=m['id'], name=m.get('displayName') or m['id'],
                                       efforts=[e['reasoningEffort'] for e in m.get('supportedReasoningEfforts') or []
                                                if e.get('reasoningEffort')],
                                       default_effort=m.get('defaultReasoningEffort'), default=bool(m.get('isDefault'))))
        return dict(installed=True, signed_in=signed, version=self.rpc.version, models=models)

    def room(self, key, path):
        room = self.rooms.get(key)
        if room:
            if room.path != path:
                raise ApiError(409, 'changed', 'The thread folder changed')
            return room
        if len(self.rooms) >= 32:
            for old, r in self.rooms.items():
                if not (r.turn or r.listeners or r.starting or r.pending):
                    del self.rooms[old]
                    break
            else:
                raise ApiError(429, 'busy', 'Too many open conversations')
        self.rooms[key] = room = Room(self, key, path)
        if len(self.rooms) == 32:
            self.publish()
        return room

    def summary(self, raw):
        key = raw['id']
        if not isinstance(key, str) or not ID.fullmatch(key):
            raise bad('Invalid Codex thread')
        path = codex_folder(self.files, raw.get('cwd'))
        room = self.rooms.get(key)
        title = raw.get('name') or raw.get('preview') or ''
        state = 'working' if (raw.get('status') or {}).get('type') == 'active' else 'idle'
        git = raw.get('gitInfo')
        return dict(id=key, folder=path, title=title[:240], updated=raw.get('updatedAt') or 0,
                    state=room.state if room and room.state != 'idle' else state,
                    branch=label(git.get('branch')) if isinstance(git, dict) else None,
                    **self.preferences(raw))

    def preferences(self, raw):
        row = self.state.one('SELECT value FROM meta WHERE key=?', 'codex_settings:' + raw['id'])
        saved = json.loads(row[0]) if row else {}
        return dict(model=label(raw.get('model')) or label(saved.get('model')),
                    effort=label(raw.get('reasoningEffort', raw.get('effort'))) or label(saved.get('effort')))

    def save_preferences(self, key, settings):
        choices = {name: settings[name] for name in ('model', 'effort') if settings.get(name)}
        if choices:
            self.state.run('INSERT OR REPLACE INTO meta VALUES (?,?)', 'codex_settings:' + key, json.dumps(choices))

    async def recent_projects(self):
        await self.ready()
        if not (await self.rpc.call('account/read', {'refreshToken': False})).get('account'):
            return []
        page = await self.rpc.call('thread/list', dict(limit=100, sortKey='updated_at', sortDirection='desc'))
        return await self.summaries(page.get('data', [])[:100])

    async def summaries(self, entries):
        def visible():
            rows = []
            for raw in entries:
                try:
                    rows.append(self.summary(raw))
                except (ApiError, OSError):
                    pass
            return rows

        return await asyncio.to_thread(visible)

    async def threads(self, query):
        archived = query.get('archived', 'false')
        if archived not in ('true', 'false'):
            raise bad('archived must be true or false')
        path = await asyncio.to_thread(codex_folder, self.files, query['folder']) if 'folder' in query else None
        await self.ready()
        params = dict(limit=30, sortKey='updated_at', sortDirection='desc', searchTerm=query.get('search'),
                      archived=archived == 'true', cursor=query.get('cursor'))
        if path is not None:
            params['cwd'] = path
        page = await self.rpc.call('thread/list', params)
        rows = await self.summaries(page.get('data', [])[:30])
        if path is not None:
            rows = [row for row in rows if row['folder'] == path]
        return dict(threads=rows, cursor=page.get('nextCursor'))

    async def create(self, data, authorize, *, alert=False):
        options(data, {'folder'})
        access = data.get('access', 'ask')
        path = await asyncio.to_thread(folder, self.files, data.get('folder'))
        async with self.lock:
            await authorize(access)
            await self.ready()
            await authorize(access)
            result = await self.rpc.call('thread/start', policy(path, data))
            summary = await asyncio.to_thread(self.summary, result['thread'])
            if summary['folder'] != path or not ID.fullmatch(summary['id']):
                raise bad('Invalid Codex thread')
            room = self.room(summary['id'], path)
            if alert:
                await asyncio.to_thread(self.state.run, "INSERT OR REPLACE INTO meta VALUES (?, 'read')",
                                        'alert_chat:' + summary['id'])
            room.loaded = room.new = True
            room.settings = {k: v for k, v in data.items() if k != 'folder'}
            for name, field in (('model', 'model'), ('effort', 'reasoningEffort')):
                value = label(result.get(field)) or summary[name]
                if value:
                    room.settings[name] = value
            await asyncio.to_thread(self.save_preferences, room.key, room.settings)
            summary.update({name: room.settings.get(name) for name in ('model', 'effort')})
            return summary

    async def read_thread(self, key):
        raw = (await self.rpc.call('thread/read', dict(threadId=key, includeTurns=False)))['thread']
        if raw.get('id') != key:
            raise missing('Unknown conversation')
        return raw

    async def lookup(self, key):
        await self.ready()
        room = self.rooms.get(key)
        if room and (room.new or room.turn):
            await asyncio.to_thread(folder, self.files, room.path)
            return room, 0
        raw = await self.read_thread(key)
        path = await asyncio.to_thread(codex_folder, self.files, raw.get('cwd'))
        room = self.room(key, path)
        choices = await asyncio.to_thread(self.preferences, raw)
        for name, value in choices.items():
            if value is not None:
                room.settings.setdefault(name, value)
        return room, raw.get('updatedAt') or 0

    async def change(self, key, data, authorize):
        if data.keys() == {'name'}:
            one_line(data['name'], 240)
            method, params = 'thread/name/set', dict(threadId=key, name=data['name'])
        elif data.keys() == {'archived'} and type(data['archived']) is bool:
            method = 'thread/archive' if data['archived'] else 'thread/unarchive'
            params = dict(threadId=key)
        else:
            raise bad('Choose a name or archived state')
        async with self.lock:
            await self.ready()
            raw = await self.read_thread(key)
            await asyncio.to_thread(codex_folder, self.files, raw.get('cwd'))
            room = self.rooms.get(key)
            if data.get('archived') and ((room and room.turn) or (raw.get('status') or {}).get('type') == 'active'):
                raise ApiError(409, 'running', 'Stop the conversation before archiving it')
            await authorize()
            await self.rpc.call(method, params)

    async def alert_read_only(self, key):
        return await asyncio.to_thread(self.state.one, 'SELECT 1 FROM meta WHERE key=?', 'alert_chat:' + key) is not None

    async def history(self, key, cursor):
        room, _ = await self.lookup(key)
        page = {} if room.new else await self.rpc.call('thread/turns/list', dict(
            threadId=key, limit=10, cursor=cursor, itemsView='full', sortDirection='desc'))
        result = dict(turns=[turn(t) for t in page.get('data', [])[:10]], cursor=page.get('nextCursor'),
                      model=room.settings.get('model'), effort=room.settings.get('effort'))
        if await self.alert_read_only(key):
            result['alert_read_only'] = True
        return result

    async def message(self, key, data, authorize):
        options(data, {'text', 'files', 'force', 'change_access'})
        if 'change_access' in data and (data['change_access'] is not True
                                        or data.get('access') not in ('ask', 'auto', 'full')):
            raise bad('Invalid access change')
        async with self.lock:
            current = self.rooms.get(key)
            running = current.turn if current else None
            remembered = current.settings.get('access', 'ask') if current else 'ask'
            access = remembered if running else data.get('access', remembered)
            protected = not running and await self.alert_read_only(key)
            if protected and not data.get('change_access'):
                if data.get('access', 'read') != 'read':
                    raise bad('Change access in this chat first')
                access = 'read'
            await authorize(access)
            content = await asyncio.to_thread(inputs, self.files, data)
            room, updated = await self.lookup(key)
            if running:
                await authorize(access)
                if room.turn != running:
                    raise ApiError(409, 'not_running', 'No running turn')
                await self.rpc.call('turn/steer', dict(threadId=key, expectedTurnId=running, input=content))
                return
            if updated > self.state.clock() - 120 and not data.get('force') and not room.new:
                page = await self.rpc.call('thread/turns/list', dict(threadId=key, limit=1, sortDirection='desc'))
                recent = page.get('data') or []
                if recent and (not room.last or recent[0].get('id') != room.last):
                    raise ApiError(409, 'busy_elsewhere', 'This conversation was recently active elsewhere')
            settings = room.settings | {k: data[k] for k in ('effort', 'model') if k in data}
            settings['access'] = access
            if 'model' in data and data['model'] != room.settings.get('model') and 'effort' not in data:
                settings.pop('effort', None)
            if not room.loaded:
                await authorize(access)
                result = await self.rpc.call('thread/resume', dict(threadId=key, **policy(room.path, settings)))
                if result['thread']['id'] != key or await asyncio.to_thread(
                        codex_folder, self.files, result['thread'].get('cwd')) != room.path:
                    raise ApiError(409, 'changed', 'The thread folder changed')
                room.loaded = True
            await authorize(access)
            room.starting = True
            try:
                result = await self.rpc.call('turn/start', dict(threadId=key, input=content,
                                                                **policy(room.path, settings, True)))
                room.settings = settings
                await asyncio.to_thread(self.save_preferences, key, settings)
                if protected and data.get('change_access'):
                    await asyncio.to_thread(self.state.run, 'DELETE FROM meta WHERE key=?', 'alert_chat:' + key)
                started, _ = timing(result['turn'])
                if room.last != result['turn']['id'] or room.turn == result['turn']['id']:
                    room.begin(result['turn']['id'], started)
            finally:
                room.starting = False

    async def stop(self, key):
        room = self.rooms.get(key)
        if not room or not room.turn:
            raise ApiError(409, 'not_running', 'No running turn')
        await asyncio.to_thread(folder, self.files, room.path)
        await self.rpc.call('turn/interrupt', dict(threadId=key, turnId=room.turn))

    async def answer(self, key, token, data, authorize):
        room = self.rooms.get(key)
        if room:
            await asyncio.to_thread(folder, self.files, room.path)
        await authorize()
        if not room or token not in room.pending:
            raise ApiError(409, 'request_closed', 'This request has closed')
        rpc_id, row = room.pending[token]
        result = decision(row, data.get('decision'), data.get('answers'))
        del room.pending[token]
        room.change('waiting' if room.pending else 'working')
        await self.rpc.send({'id': rpc_id, 'result': result})

    async def relay(self, ws, room, authorize):
        async def read():
            async for _ in ws:
                pass

        queue = asyncio.Queue(FRAMES)
        room.listeners.add(queue)
        reader = asyncio.create_task(read())
        queue.put_nowait(json.dumps(room.snapshot(), ensure_ascii=False))
        try:
            while not reader.done():
                access = self.events.authorization
                try:
                    await authorize()
                except ApiError:
                    return 4001
                if access.is_set():
                    continue
                if not queue.empty():
                    frame = queue.get_nowait()
                    if frame is None:
                        return 1001
                    await asyncio.wait_for(ws.send_str(frame), SEND_TIMEOUT)
                    continue
                incoming = asyncio.create_task(queue.get())
                try:
                    await wake_on([access], (reader, incoming), 2)
                    if incoming.done():
                        frame = incoming.result()
                        if frame is None:
                            return 1001
                        try:
                            await authorize()
                        except ApiError:
                            return 4001
                        await asyncio.wait_for(ws.send_str(frame), SEND_TIMEOUT)
                finally:
                    incoming.cancel()
        finally:
            room.listeners.discard(queue)
            reader.cancel()
            await asyncio.gather(reader, return_exceptions=True)
            self.touch()
