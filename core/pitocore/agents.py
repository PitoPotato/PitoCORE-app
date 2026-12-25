"""Agent discovery, local hooks, and one-shot human decisions."""
import asyncio
import hashlib
import json
import math
import os
import re
import secrets
import socket
import stat
import struct
import sys
import time
from contextlib import asynccontextmanager, suppress
from datetime import UTC, datetime
from pathlib import Path

from . import codex
from .config import AGENTS
from .errors import ApiError, bad, missing
from .events import wake_on
from .hooks import APPROVAL_SECONDS, CLAUDE_EVENTS, CODEX_EVENTS, HOOK_LIMIT, SCRIPT, SOCKET_NAME
from .process import run
from .terminal import CONTROL, ID, is_shell

SESSION_ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}')
TOOL = re.compile(r'[A-Za-z0-9_.:-]{1,200}')
DISPLAY_LIMIT = 48 * 1024
USAGE_TTL = 300
CLAUDE_USAGE = re.compile(
    r'(Current session|Current week \(all models\)): ([0-9]+(?:\.[0-9]+)?)% used (?:.* )?'
    r'resets ([A-Z][a-z]{2}) ([0-9]{1,2}), ([0-9]{1,2})(?::([0-9]{2}))?(am|pm) \(UTC\)')
MONTHS = {month: number for number, month in enumerate('Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(), 1)}
LISTENER_GRACE = 15
STATES = {'SessionStart': 'unknown', 'UserPromptSubmit': 'working', 'Stop': 'idle', 'StopFailure': 'unknown',
          'Interrupt': 'idle', 'SessionEnd': 'finished', 'PermissionRequest': 'waiting_permission',
          'PreToolUse': 'waiting_answer', 'PostToolUse': 'working', 'PostToolUseFailure': 'working',
          'PermissionDenied': 'working'}
TOOL_COMPLETED = ('PostToolUse', 'PostToolUseFailure', 'PermissionDenied')
WAITING = ('waiting_permission', 'waiting_answer')


def json_text(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=True, allow_nan=False)


def known_path(value):
    return value if isinstance(value, str) and len(value) <= 4096 and value.isprintable() and Path(value).is_absolute() else None


def rate_window(percent, reset):
    if (type(percent) not in (int, float) or not 0 <= percent <= 100 or not math.isfinite(percent)
            or type(reset) is not int or reset < 0):
        return None
    return {'used_percent': percent, 'resets_at': reset}


def claude_windows(result, now):
    year = datetime.fromtimestamp(now, UTC).year
    windows = {}
    for line in result.splitlines():
        match = CLAUDE_USAGE.fullmatch(line)
        if not match:
            continue
        label, percent, month, day, hour, minute, meridiem = match.groups()
        if month not in MONTHS or not 1 <= int(hour) <= 12:
            continue
        hour = int(hour) % 12 + (12 if meridiem == 'pm' else 0)
        resets = []
        # Four years each way also cover leap day around a skipped century leap year.
        for candidate in range(year - 4, year + 5):
            with suppress(ValueError):
                reset = datetime(candidate, MONTHS[month], int(day), hour, int(minute or 0), tzinfo=UTC)
                resets.append(int(reset.timestamp()))
        window = rate_window(float(percent), min(resets, key=lambda reset: abs(reset - now), default=None))
        if window:
            windows['five_hour' if label == 'Current session' else 'seven_day'] = window
    return windows


def complete_input(agent, tool, value):
    if agent == 'claude' and tool == 'ExitPlanMode':
        return isinstance(value, dict)
    fields = {
        ('claude', 'Bash'): ('command',), ('codex', 'Bash'): ('command',),
        ('codex', 'apply_patch'): ('command',), ('claude', 'Write'): ('file_path', 'content'),
        ('claude', 'Edit'): ('file_path', 'old_string', 'new_string'),
    }.get((agent, tool))
    return fields is None or (isinstance(value, dict) and all(isinstance(value.get(key), str) for key in fields)
                              and bool(value[fields[0]]))


def question_answers(tool_input, submitted):
    questions = tool_input.get('questions') if isinstance(tool_input, dict) else None
    if not isinstance(questions, list) or not 1 <= len(questions) <= 4 or not isinstance(submitted, dict):
        raise bad('Answer each displayed question')
    answers = {}
    for question in questions:
        if not isinstance(question, dict):
            raise bad('The agent did not provide a supported question')
        text = question.get('question')
        if not isinstance(text, str) or text in answers or text not in submitted:
            raise bad('Answer each displayed question once')
        value = submitted[text]
        if isinstance(value, list):
            options = question.get('options')
            if question.get('multiSelect') is not True or not isinstance(options, list):
                raise bad('This question expects one answer')
            labels = {entry['label'] for entry in options if isinstance(entry, dict)
                      and isinstance(entry.get('label'), str)}
            if not value or any(not isinstance(item, str) or item not in labels for item in value):
                raise bad('Select the labels shown in the question')
            if len(set(value)) != len(value):
                raise bad('Select each label only once')
            value = ', '.join(value)
        if not isinstance(value, str) or not value.strip() or len(value) > 8192 or CONTROL.search(value):
            raise bad('Each answer must be nonempty text')
        answers[text] = value
    if answers.keys() != submitted.keys():
        raise bad('An answer does not match a displayed question')
    return answers


class Agents:
    def __init__(self, config, state, terminal, events, clock=time.monotonic, wait=APPROVAL_SECONDS, rpc=codex.read):
        self.config, self.state, self.terminal, self.events = config, state, terminal, events
        self.clock, self.wait, self.rpc = clock, wait, rpc
        self.pending, self.connections = {}, set()
        self.claude_usage = {'windows': {}, 'read_at': None, 'state': 'unknown'}
        self.codex_usage = {'windows': {}, 'read_at': None, 'state': 'unknown'}
        self.usage_due = None
        self.usage_lock, self.panes_lock, self.start_lock = asyncio.Lock(), asyncio.Lock(), asyncio.Lock()
        self.transitions = asyncio.Lock()
        self.panes_until, self.panes_cache = None, {}
        self.panes_changed = asyncio.Event()
        self.starting = {}

    def executable(self, agent):
        if agent not in AGENTS:
            raise bad('agent must be claude or codex')
        return getattr(self.config, agent)

    async def installed(self):
        async def version(agent):
            try:
                code, output = await run(str(self.executable(agent)), '--version', timeout=5, limit=4096)
                return {'installed': True, 'version': CONTROL.sub('', output.splitlines()[0])[:160]
                        if code == 0 and output.strip() else None}
            except ApiError as error:
                return {'installed': error.code != 'unavailable', 'version': None}
        return dict(zip(AGENTS, await asyncio.gather(*(version(agent) for agent in AGENTS))))

    async def panes(self, fresh=False):
        async with self.panes_lock:
            now = self.clock()
            if fresh or self.panes_until is None or now >= self.panes_until:
                try:
                    listed = await self.terminal.agent_panes()
                except ApiError as error:
                    if error.code != 'unavailable':
                        raise
                    listed = []
                self._observe_panes(listed)
            return self.panes_cache

    def _observe_panes(self, listed):
        panes = {(p['server'], p['id']): p for p in listed}
        previous = {(key, p['pid'], is_shell(p['program'])) for key, p in self.panes_cache.items()}
        present = {(key, p['pid'], is_shell(p['program'])) for key, p in panes.items()}
        if present != previous:
            self.panes_changed.set()
            self.panes_changed = asyncio.Event()
        self.starting = {key: entry for key, entry in self.starting.items()
                         if key in panes and entry[1] == panes[key]['pid']}
        self.panes_cache = panes
        self.panes_until = self.clock() + 5

    async def terminal_snapshot(self):
        async with self.panes_lock:
            sessions, listed = await self.terminal.event_snapshot()
            self._observe_panes(listed)
        return sessions

    def _active(self, panes):
        active = {}
        with self.state.lock:
            for key, pane in panes.items():
                if is_shell(pane['program']):
                    continue
                row = self.state.one(
                    'SELECT * FROM agent_sessions WHERE server=? AND pane=? AND pid=? ORDER BY updated DESC LIMIT 1',
                    *key, pane['pid'])
                if row:
                    active[key] = row
        return active

    async def sessions(self):
        panes = await self.panes()
        active = await asyncio.to_thread(self._active, panes)
        result = []
        for key, pane in panes.items():
            row = active.get(key)
            program = pane['program']
            starting = self.starting.get(key)
            if starting and starting[1] == pane['pid']:
                agent = starting[0]
            else:
                starting = None
                agent = next((name for name in AGENTS if program in (name, self.executable(name).name)), None)
            if row and row['state'] != 'finished':
                result.append({'agent': row['agent'], 'id': row['id'], 'folder': row['folder'],
                               'state': row['state'], 'since': row['since'], 'session': pane['session'],
                               'window': pane['window'], 'pane': pane['id']})
            elif agent and (not row or starting):
                result.append({'agent': agent, 'id': starting[2] if starting else None,
                               'folder': pane.get('folder'), 'state': 'unknown',
                               'since': None, 'session': pane['session'], 'window': pane['window'], 'pane': pane['id']})
        return result

    async def recent(self):
        active = await asyncio.to_thread(self._active, await self.panes())
        running = {(row['agent'], row['id']) for row in active.values() if row['state'] != 'finished'}
        rows = await asyncio.to_thread(self.state.all, 'SELECT * FROM agent_sessions ORDER BY updated DESC LIMIT ?',
                                       51 + len(running))
        inactive = [row for row in rows if (row['agent'], row['id']) not in running]
        return {'sessions': [{key: row[key] for key in ('agent', 'id', 'folder', 'state', 'since', 'updated')}
                             for row in inactive[:50]], 'more': len(inactive) > 50}

    async def start(self, agent, folder, resume):
        executable = self.executable(agent)
        if resume is not None and not SESSION_ID.fullmatch(resume):
            raise bad('The agent session id is invalid')
        async with self.start_lock:
            if resume is not None:
                row = await asyncio.to_thread(self.state.one,
                                              'SELECT * FROM agent_sessions WHERE agent=? AND id=?', agent, resume)
                if row is None:
                    raise missing('This saved agent conversation is unknown')
                if any(entry['id'] == resume and entry['agent'] == agent for entry in await self.sessions()):
                    raise ApiError(409, 'already_running', 'This conversation already has a running agent')
                if not row['folder']:
                    raise ApiError(409, 'unknown_folder', 'The saved conversation folder is unknown')
                expected = await asyncio.to_thread(self.terminal.files.resolve, row['folder'])
                if await asyncio.to_thread(self.terminal.files.resolve, folder) != expected:
                    raise ApiError(409, 'different_folder', 'Resume in the saved conversation folder')
                transcript = row['transcript']
                if not transcript:
                    raise ApiError(409, 'unknown_transcript', 'The tool did not report a saved conversation file')
                if not await asyncio.to_thread(Path(transcript).is_file):
                    raise missing('The saved conversation file is unavailable')
            elif not await asyncio.to_thread(executable.is_file):
                raise ApiError(503, 'unavailable', 'The configured agent executable is unavailable')
            if not await asyncio.to_thread(os.access, executable, os.X_OK):
                raise ApiError(503, 'unavailable', 'The configured agent executable is unavailable')
            args = (('--resume' if agent == 'claude' else 'resume'), resume) if resume is not None else ()
            command = (sys.executable, '-I', SCRIPT, 'launch', str(executable), *args)
            # Record the launch before its first hook can save a state for the pane.
            async with self.transitions:
                session = await self.terminal.create(f'{agent}-{secrets.token_hex(5)}', folder, command)
                for key, pane in (await self.panes(fresh=True)).items():
                    if pane['session'] == session['id']:
                        self.starting[key] = (agent, pane['pid'], resume)
            return {'agent': agent, 'session': session['id']}

    def _save(self, agent, session, pane, event, state):
        with self.state.lock, self.state.db:
            old = self.state.one('SELECT * FROM agent_sessions WHERE agent=? AND id=?', agent, session)
            if event.get('agent_id') or (
                    event.get('hook_event_name') in TOOL_COMPLETED and (not old or old['state'] not in WAITING)):
                if old:
                    return dict(old, server=pane['server'], pane=pane['id'], pid=pane['pid']), False
                state = 'unknown'
            now = self.state.clock()
            changed = old is None or state != old['state']
            updated = {
                'agent': agent, 'id': session, 'folder': (old and old['folder']) or known_path(event.get('cwd')),
                'transcript': known_path(event.get('transcript_path')) or (old and old['transcript']),
                'state': state, 'since': now if changed else old['since'], 'updated': now,
                'server': pane['server'], 'pane': pane['id'], 'pid': pane['pid'],
            }
            self.state.db.execute('INSERT OR REPLACE INTO agent_sessions '
                                  '(agent,id,folder,transcript,state,since,updated,server,pane,pid) '
                                  'VALUES (:agent,:id,:folder,:transcript,:state,:since,:updated,:server,:pane,:pid)', updated)
        return updated, changed

    async def hook(self, message, disconnected, approval=True, deliver=None):
        agent, event = message.get('agent'), message.get('event')
        if not isinstance(event, dict):
            return {}
        if agent == 'status':
            windows = {}
            for name in ('five_hour', 'seven_day'):
                window = event.get(name)
                if isinstance(window, dict):
                    parsed = rate_window(window.get('used_percentage'), window.get('resets_at'))
                    if parsed:
                        windows[name] = parsed
            if windows:
                self.claude_usage = {'windows': windows, 'read_at': self.state.clock(), 'state': 'known'}
            return {}
        if agent not in AGENTS:
            return {}
        name, session = event.get('hook_event_name'), event.get('session_id')
        scope = event.get('agent_id')
        if (name not in (CLAUDE_EVENTS if agent == 'claude' else CODEX_EVENTS) or
                not isinstance(session, str) or not SESSION_ID.fullmatch(session) or
                (scope is not None and (not isinstance(scope, str) or not scope))):
            return {}
        tool = event.get('tool_name')
        if name == 'PreToolUse' and tool != 'AskUserQuestion':
            return {}
        if name in TOOL_COMPLETED and not isinstance(tool, str):
            return {}
        if scope and name not in ('PermissionRequest', 'PreToolUse'):
            if name in (*TOOL_COMPLETED, 'SessionEnd', 'Stop', 'StopFailure', 'Interrupt', 'UserPromptSubmit'):
                self.finish_requests(agent, session, name, event)
            return {}
        pane_id, server = message.get('pane'), message.get('server')
        if (not isinstance(server, str) or not ID.fullmatch(server) or not isinstance(pane_id, str)
                or not pane_id.startswith('%') or not ID.fullmatch(pane_id[1:])):
            return {}
        key = int(server), pane_id
        pane = (await self.panes()).get(key)
        if pane is None:
            pane = (await self.panes(fresh=True)).get(key)
        if pane is None:
            return {}
        if name == 'Notification':
            notification = event.get('notification_type')
            status = {'idle_prompt': 'idle', 'permission_prompt': 'waiting_permission'}.get(
                notification) if isinstance(notification, str) else None
            if status is None:
                return {}
        else:
            status = STATES[name]
        async with self.transitions:
            starting = self.starting.get(key)
            if starting and starting[:2] == (agent, pane['pid']):
                del self.starting[key]
            saved, changed = await asyncio.to_thread(self._save, agent, session, pane, event, status)
            if changed:
                self.events.publish('agent', {key: saved[key] for key in ('agent', 'state', 'since')})
            if name in ('SessionEnd', 'Stop', 'StopFailure', 'Interrupt', 'UserPromptSubmit', *TOOL_COMPLETED):
                self.finish_requests(agent, session, name, event)
        if (approval and name in ('PermissionRequest', 'PreToolUse') and 'tool_input' in event
                and not (agent == 'claude' and name == 'PermissionRequest' and tool == 'AskUserQuestion')
                and isinstance(tool, str) and TOOL.fullmatch(tool)
                and len(self.pending) < 32 and await self.events.approving_listener()):
            if agent == 'codex' or name == 'PreToolUse':
                try:
                    if await self.terminal.recent_input(pane['session']):
                        return {}
                except ApiError:
                    return {}  # Leave the native prompt available if we cannot check the keyboard.
            return await self.wait_for_answer(saved, event, disconnected, deliver)
        return {}

    def finish_requests(self, agent, session, event, payload):
        for item in tuple(self.pending.values()):
            if item['agent'] != agent or item['session'] != session:
                continue
            scope = payload.get('agent_id')
            if item['scope'] != scope and not (event == 'SessionEnd' and not scope):
                continue
            if event in TOOL_COMPLETED:
                if payload.get('tool_name') != item['tool']:
                    continue
                same_call = item['call_id'] is not None and payload.get('tool_use_id') == item['call_id']
                if not same_call and ('tool_input' not in payload
                        or hashlib.sha256(json_text(payload['tool_input']).encode()).hexdigest() != item['hash']):
                    continue
            self.finish(item)

    def finish(self, item):
        if self.pending.pop(item['id'], None) is not None:
            if not item['result'].done():
                item['result'].set_result(None)
            self.publish_pending()

    def publish_pending(self):
        self.events.publish('requests', [{'id': item['id'], 'agent': item['agent'], 'kind': item['kind']}
                                        for item in self.pending.values()], 'agent_notices', snapshot=True)

    async def wait_for_answer(self, saved, event, disconnected, deliver):
        listeners = await self.events.approving_keys()
        if not listeners or disconnected.done() or len(self.pending) >= 32:
            return {}
        offline_until = None
        request_id = secrets.token_hex(16)
        rendered = json_text(event['tool_input'])
        item = {'id': request_id, 'agent': saved['agent'], 'session': saved['id'], 'folder': saved['folder'],
                'tool': event['tool_name'], 'kind': 'question' if event['hook_event_name'] == 'PreToolUse' else 'permission',
                'scope': event.get('agent_id'),
                'call_id': event.get('tool_use_id'), 'server': saved['server'], 'pane': saved['pane'], 'pid': saved['pid'],
                'input': rendered[:DISPLAY_LIMIT], 'truncated': len(rendered) > DISPLAY_LIMIT,
                'complete': complete_input(saved['agent'], event['tool_name'], event['tool_input']),
                'hash': hashlib.sha256(rendered.encode()).hexdigest(), 'claimed': False,
                'deadline': self.clock() + self.wait, 'result': asyncio.get_running_loop().create_future(),
                'disconnected': disconnected}
        self.pending[request_id] = item
        self.publish_pending()
        try:
            while True:
                signals = self.events.listeners_changed, self.panes_changed
                if disconnected.done():
                    return {}
                active = await self.events.approving_keys()
                now = self.clock()
                if offline_until is not None and now >= offline_until:
                    return {}
                if offline_until is not None or not active:
                    listeners = await self.events.permitted_agents(listeners)
                    if not listeners:
                        return {}
                if active:
                    listeners, offline_until = active, None
                elif offline_until is None:
                    offline_until = now + LISTENER_GRACE
                match = self.panes_cache.get((item['server'], item['pane']))
                if (self.clock() >= item['deadline'] or match is None or match['pid'] != item['pid']
                        or is_shell(match['program'])):
                    return {}
                if item['result'].done():
                    result = item['result'].result()
                    if result is None or not result[0]:
                        return {}
                    wire, key, requires_unlock = result
                    match = (await self.panes(fresh=True)).get((item['server'], item['pane']))
                    if (not match or match['pid'] != item['pid'] or is_shell(match['program'])
                            or not await asyncio.to_thread(self.events.allowed, key, 'agents', requires_unlock)
                            or self.clock() >= item['deadline'] or disconnected.done()):
                        return {}
                    if deliver is not None:
                        await deliver(wire)
                    if not item['scope']:
                        await self.working(saved)
                    return wire
                deadline = min(item['deadline'], offline_until) if offline_until is not None else item['deadline']
                remaining = max(0, deadline - self.clock())
                if offline_until is not None:
                    # Permission changes by another database client may have no event listener to detect them.
                    remaining = min(remaining, 0.25)
                await wake_on(signals, (item['result'], disconnected), remaining)
        finally:
            self.finish(item)

    async def working(self, saved):
        async with self.transitions:
            now = self.state.clock()
            changed = await asyncio.to_thread(
                self.state.run, "UPDATE agent_sessions SET state='working', since=?, updated=? "
                "WHERE agent=? AND id=? AND updated=? AND server=? AND pane=? "
                "AND state IN ('waiting_permission','waiting_answer')",
                now, now, saved['agent'], saved['id'], saved['updated'], saved['server'], saved['pane'])
            if changed:
                self.events.publish('agent', {'agent': saved['agent'], 'state': 'working', 'since': now})

    def requests(self):
        return [{key: item[key] for key in ('id', 'agent', 'session', 'folder', 'pane', 'tool',
                                           'kind', 'input', 'truncated', 'complete')}
                for item in self.pending.values() if not item['result'].done()
                and not item['disconnected'].done() and item['deadline'] > self.clock()]

    @staticmethod
    def decision(item, choice, answers):
        if choice == 'terminal' and answers is None:
            return {}
        if choice not in ('allow', 'deny'):
            raise bad('decision must be allow, deny, or terminal without answers')
        if choice == 'deny' and answers is not None:
            raise bad('A denial cannot include answers')
        if item['truncated'] and choice == 'allow':
            raise ApiError(409, 'truncated', 'Open the terminal to review the complete request')
        if not item['complete'] and choice == 'allow':
            raise ApiError(409, 'unknown_input', 'The agent did not provide the complete tool input')
        if item['kind'] == 'question':
            output = {'hookEventName': 'PreToolUse', 'permissionDecision': choice}
            if choice == 'allow':
                original = json.loads(item['input'])
                output['updatedInput'] = dict(original, answers=question_answers(original, answers))
        else:
            if answers is not None:
                raise bad('This request does not take answers')
            output = {'hookEventName': 'PermissionRequest', 'decision': {'behavior': choice}}
            if choice == 'allow' and item['agent'] == 'claude' and item['tool'] == 'ExitPlanMode':
                output['decision']['updatedInput'] = json.loads(item['input'])
        return {'hookSpecificOutput': output}

    async def answer(self, request_id, choice, answers, key, device):
        item = self.pending.get(request_id)
        if (not item or item['claimed'] or item['result'].done() or item['disconnected'].done()
                or self.clock() >= item['deadline']):
            raise ApiError(409, 'request_closed', 'The tool request is no longer waiting')
        wire = self.decision(item, choice, answers)
        item['claimed'] = True
        try:
            if not await self.events.approving_listener():
                raise ApiError(409, 'listener_required', 'Reconnect to events before answering')
            await asyncio.to_thread(self.state.audit, device, 'agent.answer', f"{item['tool']} {item['hash']}", choice)
            requires_unlock = choice == 'allow'
            if (not await asyncio.to_thread(self.events.allowed, key, 'agents', requires_unlock)
                    or item['result'].done() or item['disconnected'].done() or self.clock() >= item['deadline']):
                self.finish(item)
                raise ApiError(409, 'request_closed', 'The tool request is no longer waiting')
            item['result'].set_result((wire, key, requires_unlock))
        finally:
            item['claimed'] = False

    async def usage(self):
        async with self.usage_lock:
            now = self.clock()
            if self.usage_due is None or now >= self.usage_due:
                self.usage_due = now + USAGE_TTL
                await asyncio.gather(self.read_claude_usage(), self.read_codex_usage(), return_exceptions=True)
        return {'claude': self.claude_usage, 'codex': self.codex_usage}

    async def read_claude_usage(self):
        executable = self.config.claude
        if sys.platform != 'linux' or not await asyncio.to_thread(executable.is_file):
            return
        code, output = await run(str(executable), '-p', '/usage', '--safe-mode', '--output-format', 'json',
                                 '--no-session-persistence', '--tools', '', timeout=15, cwd=self.config.data_dir,
                                 env=dict(os.environ, TZ='UTC', DISABLE_AUTOUPDATER='1'))
        if code:
            return
        reply = json.loads(output)
        if not isinstance(reply, dict) or reply.get('is_error') is not False or not isinstance(reply.get('result'), str):
            return
        now = self.state.clock()
        windows = claude_windows(reply['result'], now)
        if windows:
            self.claude_usage = {'windows': windows, 'read_at': now, 'state': 'known'}

    async def read_codex_usage(self):
        if not await asyncio.to_thread(self.config.codex.is_file):
            return
        result = await self.rpc(self.config.codex, 'account/rateLimits/read', {})
        if not isinstance(result, dict):
            return
        block = result.get('rateLimits', {})
        individual = block.get('individualLimit') if isinstance(block, dict) else None
        windows = {}
        if isinstance(block, dict):
            for position in ('primary', 'secondary'):
                window = block.get(position)
                if not isinstance(window, dict):
                    continue
                minutes = window.get('windowDurationMins')
                if type(minutes) is int and minutes > 0:
                    name = {300: 'five_hour', 10080: 'seven_day'}.get(minutes, f'{minutes}_minutes')
                    used, reset = window.get('usedPercent'), window.get('resetsAt')
                    if type(used) is int and used >= 0 and (reset is None or type(reset) is int and reset >= 0):
                        windows.setdefault(name, {'used_percent': used, 'resets_at': reset})
        if isinstance(individual, dict) and individual.get('unit') in (None, 'usd'):
            remaining = individual.get('remainingPercent')
            limit = individual.get('limit')
            if type(remaining) is int and isinstance(limit, str) and limit != 'unlimited':
                monthly = rate_window(100 - remaining, individual.get('resetsAt'))
                if monthly:
                    windows['monthly'] = monthly
        self.codex_usage = {'windows': windows, 'read_at': self.state.clock(), 'state': 'known' if windows else 'unknown'}

    async def _connection(self, reader, writer):
        task = asyncio.current_task()
        self.connections.add(task)
        disconnected = None
        try:
            sock = writer.get_extra_info('socket')
            _, uid, _ = struct.unpack('3i', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
            if uid != os.getuid() or len(self.connections) > 64:
                return
            line = await asyncio.wait_for(reader.readline(), 0.3)
            if not line or len(line) > HOOK_LIMIT:
                return
            message = json.loads(line)
            if not isinstance(message, dict):
                return
            if message.get('agent') == 'access_changed':
                self.events.access_changed()
                return
            disconnected = asyncio.create_task(reader.read(1))
            event = message.get('event')
            waiting = isinstance(event, dict) and event.get('hook_event_name') in ('PermissionRequest', 'PreToolUse')
            if waiting and not await self.events.approving_listener():
                writer.write(b'{}\n')
                await asyncio.wait_for(writer.drain(), 0.2)
                await self.hook(message, disconnected, approval=False)
                return
            delivered = False

            async def send(result):
                nonlocal delivered
                writer.write((json_text(result) + '\n').encode())
                await asyncio.wait_for(writer.drain(), 0.2)
                delivered = True

            result = await self.hook(message, disconnected, deliver=send)
            if not delivered and not disconnected.done():
                await send(result)
        except (ApiError, OSError, ValueError, RecursionError, TimeoutError):
            pass
        finally:
            if disconnected is not None:
                disconnected.cancel()
                await asyncio.gather(disconnected, return_exceptions=True)
            writer.close()
            self.connections.discard(task)
            with suppress(OSError):
                await writer.wait_closed()

    @asynccontextmanager
    async def listen(self):
        if sys.platform != 'linux':
            yield
            return
        path = self.config.data_dir / SOCKET_NAME
        if path.exists() or path.is_symlink():
            info = path.lstat()
            if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
                raise ValueError('The hook socket path is already in use')
            try:
                _, writer = await asyncio.wait_for(asyncio.open_unix_connection(path), 0.2)
            except ConnectionRefusedError:
                path.unlink()
            else:
                writer.close()
                await writer.wait_closed()
                raise ValueError('A hook server is already running')
        server = await asyncio.start_unix_server(self._connection, path=path, limit=HOOK_LIMIT)
        inode = path.lstat().st_ino
        try:
            path.chmod(0o600)
            yield
        finally:
            server.close()
            for item in tuple(self.pending.values()):
                self.finish(item)
            tasks = tuple(self.connections)
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await server.wait_closed()
            with suppress(FileNotFoundError):
                if path.lstat().st_ino == inode:
                    path.unlink()
