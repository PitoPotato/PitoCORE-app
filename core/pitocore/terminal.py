"""List and create tmux sessions, and relay one attached client's PTY."""
import asyncio
import errno
import json
import os
import re
import secrets
import shlex
import signal
import struct
import sys
import tempfile
import time
from collections import defaultdict
from contextlib import asynccontextmanager, suppress

import psutil
from aiohttp import WSCloseCode, WSMsgType

from .errors import ApiError, bad, missing
from .files import directory, disk_context
from .process import run

NAME = re.compile(r'[A-Za-z0-9_-]{1,64}')
ID = re.compile(r'[0-9]{1,20}')
CONTROL = re.compile(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]')
SHELLS = {'sh', 'bash', 'dash', 'zsh', 'fish', 'ksh', 'mksh', 'ash', 'csh', 'tcsh', 'nu', 'elvish', 'xonsh'}
FORMAT = ('#{session_id}\t#{session_windows}\t#{session_attached}\t#{session_created}\t'
          '#{session_activity}\t#{pid}\t#{s/[\x01-\x1f\x7f]/?/:session_name}')
PANES = ('#{session_id}\t#{window_id}\t#{pane_id}\t#{window_index}\t#{pane_index}\t'
         '#{window_active}\t#{pane_active}\t#{window_zoomed_flag}\t#{window_bell_flag}\t'
         '#{window_activity}\t#{pane_dead}\t#{pane_dead_time}\t#{pane_pid}\t'
         '#{s/[\x01-\x1f\x7f]/?/:window_name}\t#{s/[\x01-\x1f\x7f]/?/:pane_title}\t'
         '#{s/[\x01-\x1f\x7f]/?/:pane_current_path}\t#{s/[\x01-\x1f\x7f]/?/:pane_current_command}')
LIMIT = 1000
SCROLLBACK_LIMIT = 5000
PANE_INPUT = '#{pid}:#{pane_pid}:#{pane_dead}:#{pane_input_off}'
SCOPE = ('systemd-run', '--scope', '--user', '--quiet', '--collect')
SIGNED_OUT = 4001
LOCKED = 4003
SESSION_ENDED = 4004
TERMINAL_REPLACED = 4005


def no_server(output):
    return 'no server running' in output or 'No such file or directory' in output


def session_target(value):
    return '$' + value if ID.fullmatch(value) else value


def shell_path(path):
    # A literal line feed could submit the command in a pane without bracketed paste.
    if not path.replace('\n', ' ').isprintable():
        raise bad('This path cannot be pasted safely')
    return "$'\\n'".join(shlex.quote(part) for part in path.split('\n'))


def target(value, prefix):
    if not value.startswith(prefix) or not ID.fullmatch(value[1:]):
        raise missing('This tmux target does not exist')
    return value


def name_value(name):
    if not NAME.fullmatch(name):
        raise bad('Use letters, digits, - and _ for the name')
    return name


def is_shell(program):
    return program.lstrip('-') in SHELLS


def running_program(pane):
    if pane['dead']:
        return False
    if not is_shell(pane['program']) or not pane['pid']:
        return True
    try:
        process = psutil.Process(pane['pid'])
        return any(not is_shell(child.name()) for child in process.children(recursive=True))
    except psutil.Error:
        return True


def environment():
    env = {k: v for k, v in os.environ.items() if k not in ('TMUX', 'TMUX_PANE')}
    env['TERM'] = 'xterm-256color'
    if 'utf' not in (env.get('LC_ALL') or env.get('LC_CTYPE') or env.get('LANG') or '').lower():
        env['LC_ALL'] = 'C.UTF-8'
    return env


def window_size(cols, rows):
    if type(cols) is not int or type(rows) is not int:
        raise bad('The size of the terminal is not valid')
    return max(10, min(cols, 500)), max(4, min(rows, 300))


def resize(master, cols, rows):
    import fcntl
    import termios

    fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))


class Terminal:
    def __init__(self, files, tmux=('tmux',), runner=run, clock=time.time):
        self.files, self.tmux = files, tuple(tmux)
        self.run, self.clock = runner, clock
        self.creating = asyncio.Lock()
        self.managing = asyncio.Lock()
        self.attention = {}

    async def _tmux(self, *args, cwd=None, prefix=(), existing=False, **options):
        flags = ('-N', '-u') if existing else ('-u',)
        return await self.run(*prefix, *self.tmux, *flags, *args, env=environment(), cwd=cwd, **options)

    async def _new_session(self, name, cwd, command=(), remote=None):
        args = ('new-session', '-d', '-s', name, '-P', '-F', '#{session_id}')
        if command:
            args += ('--', *command)
        if remote:
            args += (';', 'set-option', '-t', '=' + name + ':', '@pitocore_remote', remote,
                     ';', 'set-option', '-p', '-t', '=' + name + ':', 'remain-on-exit', 'on')
        async with self.creating:
            code, output = await self._tmux('show-options', '-sv', 'exit-empty', existing=True)
            if not code:
                code, output = await self._tmux(*args, cwd=cwd, existing=True)
                if not code or not no_server(output):
                    return code, output
            elif not no_server(output):
                return code, output
            try:
                code, output = await self._tmux(*args, cwd=cwd, prefix=SCOPE)
                if not code or not any(line.startswith('Failed to connect to ') for line in output.splitlines()):
                    return code, output
            except ApiError as error:
                if error.code != 'unavailable':
                    raise
            return await self._tmux(*args, cwd=cwd)

    async def _sessions(self):
        code, out = await self._tmux('list-sessions', '-F', FORMAT)
        if code:
            if no_server(out) or out.strip() == 'no sessions':
                return []
            raise ApiError(502, 'tmux_failed', 'The tmux sessions cannot be read')
        return self._session_fields(out.splitlines())

    @staticmethod
    def _session_fields(lines):
        found = []
        for line in lines:
            try:
                session, windows, attached, created, activity, pid, name = line.split('\t', 6)
                if session.startswith('$') and ID.fullmatch(session[1:]):
                    found.append({'id': session, 'name': CONTROL.sub('', name), 'windows': int(windows),
                                  'attached': int(attached), 'created': int(created), 'activity': int(activity),
                                  'server_pid': int(pid)})
            except ValueError:
                continue
        return sorted(found, key=lambda item: -item['activity'])

    async def sessions(self):
        sessions = await self._sessions()
        panes = await self._panes() if sessions else []
        return self._session_rows(sessions, panes)

    def _session_rows(self, sessions, panes):
        grouped = defaultdict(list)
        for pane in panes:
            grouped[pane['session']].append(pane)
        now, observed = int(self.clock()), {}
        for session in sessions:
            key = (session['id'], session['server_pid'], session['created'])
            group = grouped[session['id']]
            running = any(not pane['dead'] and not is_shell(pane['program']) for pane in group)
            bells = [pane['activity'] for pane in group if pane['bell']]
            deaths = [pane['dead_since'] or now for pane in group if pane['dead']]
            prior = self.attention.get(key, {})
            finished = None if running else prior.get('finished')
            if deaths:
                finished = max(deaths)
            elif not running and prior.get('running'):
                finished = now
            bell = (prior.get('bell') or (min(bells) or now)) if bells else None
            observed[key] = {'running': running, 'finished': finished, 'bell': bell}
            session['attention'] = ({'kind': 'bell', 'since': bell} if bell is not None else
                                    {'kind': 'finished', 'since': finished} if finished is not None else None)
            del session['server_pid']
        self.attention = observed
        return sessions

    async def create(self, name, folder, command=(), *, remote=None):
        name_value(name)
        async with self._working_directory(folder) as cwd:
            code, out = await self._new_session(name, cwd, command, remote)
        if code:
            if 'duplicate session' in out:
                raise ApiError(409, 'exists', 'A session with this name already exists')
            raise ApiError(502, 'tmux_failed', 'The session could not be started')
        session = out.strip()
        for entry in await self._sessions():
            if entry['id'] == session:
                with suppress(ApiError, OSError):
                    await self._tmux('set-option', '-t', session, 'mouse', 'on', existing=True)
                del entry['server_pid']
                entry['attention'] = None
                return entry
        raise missing('This session ended before it could be attached')

    async def remote_screen(self, marker, stop=False):
        result = (await self.remote_screens({marker}, stop=stop))[marker]
        if isinstance(result, Exception):
            raise result
        return result

    async def remote_screens(self, markers, *, stop=False):
        async with self.managing:
            marked, panes = await self._snapshot('#{session_id}\t#{s/[\x01-\x1f\x7f]/?/:@pitocore_remote}')
            sessions = {}
            for line in marked:
                key, _, marker = line.partition('\t')
                if marker in markers and key.startswith('$') and ID.fullmatch(key[1:]):
                    sessions.setdefault(marker, key)
            first_panes = {}
            for pane in sorted(panes, key=lambda p: (p['window_index'], p['index'])):
                first_panes.setdefault(pane['session'], pane)
            results = dict.fromkeys(markers, (None, ''))
            for marker, key in sessions.items():
                pane = first_panes.get(key)
                try:
                    if pane is None and not stop:
                        raise missing('Remote Control has no pane')
                    screen = '' if stop else await self._change('capture-pane', '-p', '-J', '-t', pane['id'], tail=True)
                    if stop or pane['dead']:
                        if (await self._change('show-options', '-qv', '-t', key, '@pitocore_remote')).strip() == marker:
                            await self._change('kill-session', '-t', key)
                        results[marker] = None, screen
                    else:
                        results[marker] = key, screen
                except (ApiError, OSError) as error:
                    results[marker] = error
            return results

    async def agent_panes(self):
        sessions = await self._sessions()
        return self._agent_panes(sessions, await self._panes() if sessions else [])

    @staticmethod
    def _agent_panes(sessions, panes):
        servers = {entry['id']: entry['server_pid'] for entry in sessions}
        return [dict(pane, server=servers[pane['session']]) for pane in panes
                if pane['session'] in servers and not pane['dead']]

    async def event_snapshot(self):
        lines, panes = await self._snapshot(FORMAT)
        sessions = self._session_fields(lines)
        agents = self._agent_panes(sessions, panes)
        return self._session_rows(sessions, panes), agents

    async def _snapshot(self, session_format):
        code, out = await self._tmux('list-sessions', '-F', 's\t' + session_format, ';',
                                     'list-panes', '-a', '-F', 'p\t' + PANES, existing=True)
        if code:
            if no_server(out) or out.strip() == 'no sessions':
                return [], []
            raise ApiError(502, 'tmux_failed', 'The tmux snapshot cannot be read')
        lines = out.splitlines()
        return ([line[2:] for line in lines if line.startswith('s\t')],
                self._pane_fields(line[2:] for line in lines if line.startswith('p\t')))

    async def recent_input(self, session):
        code, output = await self._tmux(
            'list-clients', '-t', target(session, '$'), '-F',
            '#{session_id}\t#{client_created}\t#{client_activity}\t#{client_control_mode}', existing=True)
        if code:
            raise ApiError(502, 'tmux_failed', 'The tmux clients cannot be read')
        now = self.clock()
        for line in output.splitlines():
            try:
                connected, created, activity, control = line.split('\t')
                created, activity = float(created), float(activity)
                if connected == session and control != '1' and activity > created and 0 <= now - activity < 60:
                    return True
            except ValueError:
                continue
        return False

    async def _session(self, session):
        target(session, '$')
        for entry in await self._sessions():
            if entry['id'] == session:
                return entry
        raise missing('This session does not exist any more')

    async def check(self, session):
        if sys.platform != 'linux':
            raise ApiError(503, 'unavailable', 'Terminal attachment requires Linux')
        entry = await self._session(session)
        return entry['server_pid'], entry['created']

    async def _panes(self, session=None):
        flags = ('-a',) if session is None else ('-s', '-t', target(session, '$'))
        code, out = await self._tmux('list-panes', *flags, '-F', PANES, existing=True)
        if code:
            if session is None and (no_server(out) or out.strip() == 'no sessions'):
                return []
            raise missing('These tmux panes do not exist any more')
        return self._pane_fields(out.splitlines())

    @staticmethod
    def _pane_fields(lines):
        result = []
        for line in lines:
            try:
                (sid, wid, pid, wi, pi, wa, pa, zoom, bell, activity,
                 dead, dead_since, process, window_title, title, folder, program) = line.split('\t', 16)
                result.append({'session': target(sid, '$'), 'window': target(wid, '@'), 'id': target(pid, '%'),
                               'window_index': int(wi), 'index': int(pi), 'window_active': wa == '1',
                               'active': pa == '1', 'zoomed': zoom == '1', 'bell': bell == '1',
                               'activity': int(activity or 0), 'dead': dead == '1',
                               'dead_since': int(dead_since or 0), 'pid': int(process or 0),
                               'window_title': CONTROL.sub('', window_title), 'title': CONTROL.sub('', title),
                               'folder': CONTROL.sub('', folder), 'program': CONTROL.sub('', program)})
            except (ApiError, ValueError):
                continue
        return result

    @staticmethod
    def _window(panes, window):
        target(window, '@')
        found = [pane for pane in panes if pane['window'] == window]
        if not found:
            raise missing('This window does not exist in this session')
        return found

    @classmethod
    def _pane(cls, panes, window, pane):
        target(pane, '%')
        for candidate in cls._window(panes, window):
            if candidate['id'] == pane:
                return candidate
        raise missing('This pane does not exist in this window')

    @staticmethod
    def _pane_view(pane):
        return {key: pane[key] for key in ('id', 'index', 'active', 'title', 'folder', 'program', 'dead')}

    async def windows(self, session):
        panes = await self._panes(session)
        return [{'id': pane['window'], 'index': pane['window_index'], 'title': pane['window_title'],
                 'active': pane['window_active'], 'zoomed': pane['zoomed'],
                 'folder': pane['folder'], 'program': pane['program']} for pane in panes if pane['active']]

    async def panes(self, session, window):
        return [self._pane_view(pane) for pane in self._window(await self._panes(session), window)]

    async def _change(self, *args, **options):
        code, out = await self._tmux(*args, existing=True, **options)
        if code:
            if 'duplicate session' in out:
                raise ApiError(409, 'exists', 'A session with this name already exists')
            if no_server(out) or 'can\'t find ' in out:
                raise missing('This tmux target does not exist any more')
            raise ApiError(502, 'tmux_failed', 'The tmux action failed')
        return out

    async def upload_pane(self, pane):
        target(pane, '%')
        identity = (await self._change('display-message', '-p', '-t', pane, PANE_INPUT)).strip()
        fields = identity.split(':')
        if fields[2:] != ['0', '0'] or not all(ID.fullmatch(value) for value in fields[:2]):
            raise missing('This pane cannot take input')
        return identity

    async def paste_path(self, pane, identity, path, authorize):
        name = 'pitocore-' + secrets.token_hex(12)
        guard = f'#{{==:{PANE_INPUT},{identity}}}'
        loaded = False
        try:
            with tempfile.TemporaryFile() as data:
                data.write(shell_path(path).encode('utf-8'))
                data.seek(0)
                await self._change('load-buffer', '-b', name, '-', stdin=data)
                loaded = True
            await authorize()
            failed = await self._change('if-shell', '-F', '-t', pane, guard,
                                        f'paste-buffer -dpr -b {name} -t {pane}', 'display-message -p ended')
            if failed.strip():
                raise missing('This pane cannot take input')
            loaded = False
        finally:
            if loaded:
                with suppress(ApiError):
                    await self._change('delete-buffer', '-b', name)

    async def rename(self, session, name):
        name_value(name)
        async with self.managing:
            await self._session(session)
            await self._change('rename-session', '-t', session, '--', name)

    async def end(self, session, confirm, audit):
        async with self.managing:
            entry = await self._session(session)
            async with audit('terminal.end', f"{session} {entry['name']}"):
                if confirm != entry['name']:
                    panes = await self._panes(session)
                    if not panes or await asyncio.to_thread(lambda: any(map(running_program, panes))):
                        raise ApiError(409, 'confirm_name', 'Type the session name to end its running programs')
                current = await self._session(session)
                if any(current[key] != entry[key] for key in ('name', 'created', 'server_pid')):
                    raise ApiError(409, 'changed', 'The session changed. Refresh the list.')
                await self._change('kill-session', '-t', session)

    async def new_window(self, session, name, folder):
        name_value(name)
        async with self.managing:
            async with self._working_directory(folder) as cwd:
                await self._session(session)
                out = await self._change('new-window', '-d', '-t', session + ':', '-n', name,
                                         '-c', '#{client_cwd}', '-P', '-F', '#{window_id}', cwd=cwd)
            return {'id': target(out.strip(), '@')}

    @asynccontextmanager
    async def _working_directory(self, folder):
        path = await asyncio.to_thread(self.files.resolve, folder)
        try:
            async with disk_context(directory(path)) as fd:
                yield f'/proc/{os.getpid()}/fd/{fd}' if fd is not None else str(path)
        except NotADirectoryError:
            raise bad('This is not a folder') from None
        except OSError:
            raise ApiError(403, 'denied', 'This folder cannot be opened safely') from None

    async def change_window(self, session, window, action, name=None, audit=None):
        async with self.managing:
            panes = await self._panes() if action == 'close' else await self._panes(session)
            members = self._window([pane for pane in panes if pane['session'] == session], window)
            if action == 'close':
                async with audit('terminal.window.close', f"{window} {members[0]['window_title']}"):
                    self._require_surviving_window(panes, window)
                    await self._change('kill-window', '-t', window)
            elif action == 'rename':
                await self._change('rename-window', '-t', window, '--', name_value(name))
            else:
                await self._change('select-window', '-t', session + ':' + window)

    @staticmethod
    def _require_surviving_window(panes, window):
        linked = {pane['session'] for pane in panes if pane['window'] == window}
        remaining = {pane['session'] for pane in panes if pane['window'] != window}
        if linked - remaining:
            raise ApiError(409, 'last_window', 'End the session to close its last window')

    async def change_pane(self, session, window, pane, action, folder=None, direction=None, title=None, audit=None):
        async with self.managing:
            if action == 'split':
                if direction not in ('horizontal', 'vertical'):
                    raise bad('direction must be horizontal or vertical')
                async with self._working_directory(folder) as cwd:
                    self._pane(await self._panes(session), window, pane)
                    flag = '-h' if direction == 'horizontal' else '-v'
                    out = await self._change('split-window', '-d', flag, '-t', pane, '-c', '#{client_cwd}',
                                             '-P', '-F', '#{pane_id}', cwd=cwd)
                return {'id': target(out.strip(), '%')}
            panes = await self._panes() if action == 'close' else await self._panes(session)
            selected = [entry for entry in panes if entry['session'] == session]
            member = self._pane(selected, window, pane)
            if action == 'close':
                async with audit('terminal.pane.close', f"{pane} {member['title']}"):
                    if len(self._window(selected, window)) == 1:
                        self._require_surviving_window(panes, window)
                    await self._change('kill-pane', '-t', pane)
            elif action == 'rename':
                if not title.isprintable() or '#' in title:
                    raise bad('The pane title must be plain text without #')
                await self._change('select-pane', '-t', pane, '-T', title)
            elif action == 'zoom':
                await self._change('resize-pane', '-Z', '-t', pane)
            else:
                await self._change('select-pane', '-t', pane)

    async def scrollback(self, session, window, pane, lines):
        if not 1 <= lines <= SCROLLBACK_LIMIT:
            raise bad('lines must be between 1 and 5000')
        self._pane(await self._panes(session), window, pane)
        out = await self._change('capture-pane', '-p', '-S', '-' + str(lines), '-t', pane, tail=True)
        captured = out.removesuffix('\n').split('\n')
        return {'text': CONTROL.sub('', '\n'.join(captured[-lines:])), 'more': len(captured) > lines}

    @asynccontextmanager
    async def client(self, session, cols, rows):
        import pty

        master, slave = pty.openpty()
        proc = None
        try:
            resize(master, *window_size(cols, rows))
            # Establish a controlling terminal in the child without preexec_fn in the threaded API.
            proc = await asyncio.wait_for(asyncio.create_subprocess_exec(
                sys.executable, '-m', 'pitocore.terminal', *self.tmux, '-N', '-u', '-T', 'RGB,clipboard,sync',
                'attach-session', '-t', session,
                stdin=slave, stdout=slave, stderr=slave, env=environment(), start_new_session=True), timeout=5)
            os.close(slave)
            slave = None
            os.set_blocking(master, False)
            yield master
        finally:
            if slave is not None:
                os.close(slave)
            os.close(master)
            if proc and proc.returncode is None:
                with suppress(ProcessLookupError):
                    proc.send_signal(signal.SIGHUP)
                try:
                    await asyncio.wait_for(proc.wait(), 3)
                except TimeoutError:
                    with suppress(ProcessLookupError):
                        proc.kill()
                    await proc.wait()

    async def relay(self, master, ws, authorize):
        return await self.relay_io(master, ws, authorize)

    @staticmethod
    async def relay_io(master, ws, authorize, *, stream=None):
        loop = asyncio.get_running_loop()
        pong_at = time.monotonic()
        blocked, unlocked = asyncio.Event(), asyncio.Event()

        async def allow_input():
            if await authorize('input'):
                return True
            blocked.set()
            return False

        async def ready(add, remove):
            future = loop.create_future()
            add(master, lambda: future.done() or future.set_result(None))
            try:
                await future
            finally:
                remove(master)

        async def output():
            while True:
                if stream is not None:
                    data = await stream.read()
                else:
                    await ready(loop.add_reader, loop.remove_reader)
                    try:
                        data = os.read(master, 32768)
                    except BlockingIOError:
                        continue
                    except OSError as error:
                        if error.errno == errno.EIO:  # The slave PTY closed.
                            return SESSION_ENDED
                        raise
                if not data:
                    return SESSION_ENDED
                await authorize('output')
                await ws.send_bytes(data)

        async def write(data):
            remaining = memoryview(data)
            while remaining:
                try:
                    remaining = remaining[os.write(master, remaining):]
                except BlockingIOError:
                    await ready(loop.add_writer, loop.remove_writer)
                    if not await allow_input():
                        return

        async def input_():
            nonlocal pong_at
            async for msg in ws:
                if msg.type == WSMsgType.PING:
                    await ws.pong(msg.data)
                elif msg.type == WSMsgType.PONG:
                    pong_at = time.monotonic()
                elif msg.type in (WSMsgType.BINARY, WSMsgType.TEXT):
                    if not await allow_input():
                        continue
                    if msg.type == WSMsgType.BINARY:
                        if stream is not None:
                            await stream.write(msg.data)
                        else:
                            await write(msg.data)
                    else:
                        try:
                            dimensions = json.loads(msg.data)
                            size = window_size(dimensions['cols'], dimensions['rows'])
                            if stream is not None:
                                await stream.resize(*size)
                            else:
                                resize(master, *size)
                        except (ValueError, KeyError, TypeError, ApiError, RecursionError):
                            continue
                elif msg.type == WSMsgType.ERROR:
                    return WSCloseCode.INTERNAL_ERROR

        async def watch():
            while True:
                active = await authorize('unlock_status')
                if active and blocked.is_set():
                    unlocked.set()
                await asyncio.sleep(0.25)

        async def notices():
            while True:
                await blocked.wait()
                await ws.send_json({'locked': True})
                await unlocked.wait()
                await ws.send_json({'locked': False})
                blocked.clear()
                unlocked.clear()

        async def ping():
            while True:
                await asyncio.sleep(20)
                if time.monotonic() - pong_at > 40:
                    return WSCloseCode.GOING_AWAY
                await ws.ping()

        async def takeover():
            await stream.replaced.wait()
            return TERMINAL_REPLACED

        tasks = [asyncio.create_task(job()) for job in (output, input_, watch, notices, ping)]
        if stream is not None:
            tasks.insert(0, asyncio.create_task(takeover()))
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            if stream is not None and stream.replaced.is_set():
                return TERMINAL_REPLACED
            codes = [task.result() for task in tasks if task in done]
            return next((code for code in codes if code is not None), WSCloseCode.OK)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


if __name__ == '__main__':
    import fcntl
    import termios

    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    os.execvp(sys.argv[1], sys.argv[1:])
