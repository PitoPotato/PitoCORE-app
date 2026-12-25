"""Run only the official Claude Remote Control command in owned terminals."""
import asyncio
import json
import re
import secrets

from .codex_chat import folder
from .codex_rpc import executable, spawn, terminate
from .errors import ApiError, bad

URL = re.compile(r'https://claude\.ai/code(?:[/?][^\s<>"\x1b]*)?(?=$|[\s<>"])')
ANSI = re.compile(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))')
# Current versions ask with a menu, older ones with a letter.
QUESTION = re.compile(r'workspace not trusted|enter to confirm|trust this folder|enable remote control\?|\btrust .*[\[(]y/n[\])]')
DELAYS = (60, 300, 900)


def classify(screen):
    text = ANSI.sub('', screen[-32768:]).replace('\r', '\n')
    for line in reversed(text.splitlines()):
        lower = line.lower()
        if 'must be logged in' in lower or 'please log in' in lower or 'not logged in' in lower:
            return 'needs_sign_in', None
        if QUESTION.search(lower):
            return 'needs_answer', None
        if any(word in lower for word in ('disconnect', 'reconnecting', 'connection lost', 'error:')):
            return 'starting', None
        if match := URL.search(line):
            return 'on', match[0]
        if lower.strip() in ('remote control is connected', 'remote control connected', 'remote control is enabled'):
            return 'on', None
    return 'starting', None


async def probe(program, *args):
    child = None
    try:
        async with asyncio.timeout(6):
            child = await spawn(program, *args)
            child.stdin.close()
            await child.stdout.readexactly(65537)
            return ''
    except asyncio.IncompleteReadError as end:
        return end.partial.decode('utf-8', errors='replace') if len(end.partial) <= 65536 else ''
    except (OSError, TimeoutError):
        return ''
    finally:
        if child:
            await terminate(child)


class ClaudeRemote:
    def __init__(self, config, state, terminal):
        self.config, self.state, self.terminal = config, state, terminal
        self.lock = asyncio.Lock()
        self.rows = {}
        self.readings = {}
        self.cache = {}
        self.until = 0
        self.program = None
        self.ready = False

    async def load(self):
        if not self.ready:
            record = await asyncio.to_thread(self.state.one, "SELECT value FROM meta WHERE key='claude_remote'")
            self.rows = json.loads(record[0]) if record else {}
            self.ready = True

    async def save(self):
        await asyncio.to_thread(self.state.run, "INSERT OR REPLACE INTO meta VALUES ('claude_remote',?)",
                                json.dumps(self.rows))

    async def info(self, refresh=False):
        now = self.state.clock()
        if refresh or now >= self.until or not self.cache:
            self.program = await asyncio.to_thread(executable, self.config, 'claude')
            version, signed = None, False
            if self.program:
                raw, auth = await asyncio.gather(probe(self.program, '--version'), probe(self.program, 'auth', 'status'))
                if match := re.search(r'\b\d+\.\d+\.\d+\b', raw):
                    version = match[0]
                try:
                    signed = json.loads(auth).get('loggedIn') is True
                except (ValueError, AttributeError):
                    pass
            self.cache = dict(installed=bool(self.program), version=version, signed_in=signed)
            self.until = now + 60
        return self.cache

    def mark(self, row, state):
        if row.get('state') != state:
            row.update(state=state, since=self.state.clock())
        if state == 'on':
            row.update(attempt=0, due=None)

    def retry(self, row):
        self.mark(row, 'failed')
        if row['due'] is None:
            i = min(row['attempt'], len(DELAYS) - 1)
            row.update(attempt=i + 1, due=self.state.clock() + DELAYS[i])

    async def check(self, path, row, start=False, reading=None):
        terminal, text = await self.terminal.remote_screen(row['marker']) if reading is None else reading
        state, url = classify(text)
        if terminal:
            self.mark(row, state)
            return terminal, url
        if state in ('needs_answer', 'needs_sign_in'):
            self.mark(row, state)
        if row['state'] in ('needs_answer', 'needs_sign_in') and not start:
            return None, None
        if not start and (row['due'] is None or row['due'] > self.state.clock()):
            self.retry(row)
            return None, None
        if reading is not None:
            return await self.check(path, row, start=start)
        row['due'] = None
        info = await self.info()
        if not info['installed']:
            self.retry(row)
        elif not info['signed_in']:
            self.mark(row, 'needs_sign_in')
        else:
            try:
                session = await self.terminal.create('claude-' + row['marker'][:12], path,
                                                     (self.program, 'remote-control'), remote=row['marker'])
            except ApiError:
                self.retry(row)
            else:
                self.mark(row, 'starting')
                return session['id'], None
        return None, None

    async def change(self, data):
        if set(data) != {'folder', 'on'} or type(data['on']) is not bool:
            raise bad('Choose a folder and whether to turn on Remote Control')
        path = await asyncio.to_thread(folder, self.terminal.files, data['folder'])
        async with self.lock:
            await self.load()
            if path not in self.rows and len(self.rows) >= 64:
                raise ApiError(409, 'folder_limit', 'Too many Remote Control folders')
            row = self.rows.setdefault(path, dict(marker=secrets.token_hex(16)))
            self.readings.pop(path, None)
            if not data['on']:
                await self.terminal.remote_screen(row['marker'], stop=True)
            row.update(wanted=data['on'], due=None, attempt=0)
            self.mark(row, 'starting' if data['on'] else 'off')
            await self.save()
            if data['on']:
                await self.info(refresh=True)
                await self.check(path, row, start=True)
                await self.save()

    async def status(self, background=False):
        async with self.lock:
            await self.load()
            if background and not any(r['wanted'] for r in self.rows.values()):
                return
            result = []
            before = json.dumps(self.rows)
            now = self.state.clock()
            paths = {}
            markers = set()
            for path, row in self.rows.items():
                try:
                    if await asyncio.to_thread(folder, self.terminal.files, path) != path:
                        continue
                except ApiError:
                    continue
                paths[path] = row
                last = self.readings.get(path)
                if row['wanted'] and (row['state'] != 'on' or row['due'] is not None or last is None
                                      or not 0 <= now - last[0] < 15):
                    markers.add(row['marker'])
            try:
                screens = await self.terminal.remote_screens(markers) if markers else {}
            except (ApiError, OSError) as error:
                screens = dict.fromkeys(markers, error)
            for path, row in paths.items():
                terminal = url = None
                if row['wanted']:
                    try:
                        if row['marker'] in screens:
                            screen = screens[row['marker']]
                            if isinstance(screen, Exception):
                                raise screen
                            terminal, url = await self.check(path, row, reading=screen)
                            self.readings[path] = now, terminal, url
                        else:
                            _, terminal, url = self.readings[path]
                    except (ApiError, OSError):
                        self.mark(row, 'failed')
                result.append(dict(folder=path, wanted=row['wanted'], state=row['state'], since=row['since'],
                                   url=url, terminal=terminal, message='Remote Control stopped' if
                                   row['state'] == 'failed' else None))
            if before != json.dumps(self.rows):
                await self.save()
            if not background:
                return await self.info() | {'folders': result}

    async def run(self):
        while True:
            await self.status(background=True)
            await asyncio.sleep(5)
