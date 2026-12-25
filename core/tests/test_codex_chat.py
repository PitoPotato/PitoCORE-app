import asyncio
import json
import os
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from urllib.parse import urlencode

from pitocore import codex_rpc
from pitocore.codex_chat import IDLE, inputs
from pitocore.errors import ApiError
from pitocore.http import CORE
from test_core_auth import CoreTest

codex_rpc_executable = codex_rpc.executable  # The tests below replace it.
BASE = '/codex/threads'
THREAD = BASE + '/one'


class Chat(CoreTest):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.core = self.client.server.app[CORE]
        self.chat = self.core.chat
        self.device = await self.register(('agents', 'view', 'files', 'control'))
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)
        spawn = codex_rpc.spawn

        async def fake(program, arg):
            self.assertEqual((program, arg), ('fake', 'app-server'))
            return await spawn(sys.executable, str(Path(__file__).with_name('fake_chat.py')), str(self.root))

        self.enterContext(patch('pitocore.codex_rpc.spawn', fake))
        for module in ('codex_chat', 'codex_rpc'):
            self.enterContext(patch('pitocore.' + module + '.executable', return_value='fake'))

    async def post(self, suffix, status=204, **data):
        return await self.request('POST', THREAD + suffix, status, headers=self.headers,
                                  **({'json': data} if data else {}))

    async def start(self):
        await self.request('POST', BASE, 201, headers=self.headers, json=dict(folder=str(self.root), access='read'))
        await self.post('/messages', text='hello')
        async with asyncio.timeout(8):
            while self.chat.rooms['one'].state != 'waiting':
                await asyncio.sleep(.01)
        return self.chat.rooms['one']

    async def test_usage_is_available_with_independent_background_polls(self):
        route = '/agents/usage'
        release = asyncio.Event()

        async def claude():
            await release.wait()
            raise OSError('Fixture unavailable')

        self.core.usage.read_claude_usage = claude
        first = await self.request('GET', route, headers=self.headers)
        self.assertTrue(all(row['state'] == 'unknown' for row in first.values()))
        await asyncio.wait_for(self.core.usage.tasks['codex'], 8)
        second = await self.request('GET', route, headers=self.headers)
        self.assertEqual(second['claude'], first['claude'])
        self.assertEqual(second['codex']['windows'], {'five_hour': {'used_percent': 12, 'resets_at': 2000}})
        self.assertFalse(self.core.usage.tasks['claude'].done())
        release.set()
        await self.core.usage.tasks['claude']
        await self.request('POST', '/auth/lock', 204, headers=self.headers)
        await self.request('GET', route, 403, headers=self.headers)

    async def test_alert_thread_needs_an_explicit_access_change(self):
        await self.chat.create(dict(folder=str(self.root), access='read'), alert=True)
        self.chat.rooms['one'].settings.clear()
        history = await self.request('GET', THREAD, headers=self.headers)
        self.assertTrue(history['alert_read_only'])
        await self.post('/messages', 400, text='hello', access='ask')
        await self.post('/messages', text='force', access='ask', change_access=True)
        self.assertFalse(await self.chat.alert_read_only('one'))

    async def test_projects_merge_sources_and_forget_names_only(self):
        remote = self.root / 'remote'
        remote.mkdir()
        self.state.run("INSERT INTO meta VALUES ('claude_remote', ?)",
                       json.dumps({str(remote): {'wanted': False}, str(self.root.parent): {'wanted': False}}))
        folder = str(self.root)
        route = '/projects'
        for name, expected in [('Example', 204), ('Bad\nName', 400), ('x' * 81, 400)]:
            await self.request('PUT', route, expected, headers=self.headers,
                               json={'folder': folder, 'saved': True, 'name': name})
        page = await self.request('GET', route, headers=self.headers)
        self.assertEqual(page['projects'], [
            dict(folder=folder, name='Example', saved=True, updated=995, branch='fixture'),
            dict(folder=str(remote), name=None, saved=False, updated=None, branch=None),
        ])
        await self.request('PUT', route, 204, headers=self.headers, json={'folder': folder, 'saved': True, 'name': None})
        page = await self.request('GET', route, headers=self.headers)
        self.assertTrue(page['projects'][0]['saved'])
        self.assertIsNone(page['projects'][0]['name'])
        await self.request('PUT', route, 204, headers=self.headers, json={'folder': folder, 'saved': False})
        page = await self.request('GET', route, headers=self.headers)
        self.assertEqual(page['projects'][0], dict(folder=folder, name=None, saved=False, updated=995, branch='fixture'))
        self.assertTrue(self.root.is_dir())
        self.assertTrue(all(a['target'] is None for a in self.state.audits(20) if a['action'] == 'projects.save'))

    async def test_project_limit_and_missing_codex(self):
        projects = self.core.projects
        self.chat.recent_projects = AsyncMock(side_effect=ApiError(503, 'codex_unavailable', 'Fixture unavailable'))
        for index in range(65):
            directory = self.root / f'project-{index}'
            directory.mkdir()
            data = {'folder': str(directory), 'saved': True}
            if index < 64:
                projects.change(data)
            else:
                with self.assertRaisesRegex(ApiError, 'Too many saved projects'):
                    projects.change(data)
        with self.assertRaises(ApiError):
            projects.change({'folder': str(self.root.parent), 'saved': True})
        page = await self.request('GET', '/projects', headers=self.headers)
        self.assertEqual(len(page['projects']), 64)
        self.assertTrue(all(row['saved'] and row['updated'] is None for row in page['projects']))

    async def test_stream_steer_lock_reconnect_stop(self):
        info = await self.request('GET', '/codex', headers=self.headers)
        self.assertTrue(info['signed_in'])
        self.assertTrue(info['models'][0]['default'])
        room = await self.start()
        for _ in range(2):
            async with self.client.ws_connect('/api/v1' + THREAD + '/events', headers=self.headers) as ws:
                frame = await ws.receive_json(timeout=3)
                self.assertEqual(frame['items'][0]['text'], 'abc')
                self.assertEqual(frame['started'], 1000)
                self.assertIsNone(frame['seconds'])
                request, = frame['requests']
                self.assertTrue(request['complete'])
        await self.post('/messages', text='steer')
        await self.request('POST', '/auth/lock', 204, headers=self.headers)
        async with self.client.ws_connect('/api/v1/events', headers=self.headers) as ws:
            snapshot = (await ws.receive_json(timeout=3))['data']['codex']
            self.assertEqual(snapshot, [dict(id='one', state='waiting', since=self.now)])
        url = '/requests/' + request['id']
        await self.post(url, 403, decision='allow')
        await self.post(url, decision='deny')
        await self.post(url, 409, decision='deny')
        await self.unlock(self.device, self.headers)
        self.assertEqual(await self.chat.rpc.call('probe', {}), {'unknown': 'error', 'cmd': {'decision': 'decline'}})
        await self.post('/stop')
        self.assertEqual(room.state, 'idle')
        self.assertEqual(room.snapshot()['seconds'], 12.345)
        self.assertTrue(all(r['target'] == 'one' for r in self.state.audits(30) if r['action'].startswith('codex.')))

    async def test_thread_management_and_saved_settings(self):
        listed = await self.request('GET', BASE + '?' + urlencode({'folder': str(self.root)}), headers=self.headers)
        self.assertEqual([row['id'] for row in listed['threads']], ['one'])
        self.assertIsNone(listed['threads'][0]['model'])
        await self.request('GET', BASE + '?archived=maybe', 400, headers=self.headers)
        with self.assertRaises(ApiError):
            await self.chat.threads({'folder': str(self.root.parent)})
        summary = await self.request('POST', BASE, 201, headers=self.headers, json={
            'folder': str(self.root), 'access': 'read', 'model': 'custom', 'effort': 'high'})
        self.assertEqual((summary['model'], summary['effort']), ('custom', 'high'))
        self.chat.rooms.clear()
        history = await self.request('GET', THREAD, headers=self.headers)
        self.assertEqual((history['model'], history['effort']), ('custom', 'high'))
        await self.request('PATCH', THREAD, 400, headers=self.headers, json={'name': 'New', 'archived': True})
        await self.request('PATCH', THREAD, 400, headers=self.headers, json={'name': 'Bad\nname'})
        await self.request('PATCH', THREAD, 204, headers=self.headers, json={'name': 'Edited'})
        await self.request('PATCH', THREAD, 204, headers=self.headers, json={'archived': True})
        page = await self.request('GET', BASE, headers=self.headers)
        self.assertEqual(page['threads'], [])
        page = await self.request('GET', BASE + '?archived=true', headers=self.headers)
        self.assertEqual([r['title'] for r in page['threads']], ['Edited'])
        await self.request('PATCH', THREAD, 204, headers=self.headers, json={'archived': False})
        room = self.chat.rooms['one']
        room.begin('fixture')
        result = await self.request('PATCH', THREAD, 409, headers=self.headers, json={'archived': True})
        self.assertEqual(result['error']['code'], 'running')

    async def test_folder_query_checks_returned_rows_and_preserves_cursor(self):
        await self.chat.ready()
        child = self.root / 'other'
        child.mkdir()
        rpc = AsyncMock(return_value={'data': [dict(id='other', cwd=str(child))], 'nextCursor': 'next'})
        with patch.object(self.chat.rpc, 'call', rpc):
            page = await self.chat.threads({'folder': str(self.root), 'cursor': 'previous'})
        self.assertEqual(page, {'threads': [], 'cursor': 'next'})
        self.assertEqual(rpc.await_args.args[1]['cwd'], str(self.root))
        self.assertEqual(rpc.await_args.args[1]['cursor'], 'previous')

    async def test_windows_filter_matches_extended_and_case_changed_stored_paths(self):
        if sys.platform != 'win32':
            self.skipTest('Checks canonical Windows file paths')
        await self.chat.ready()
        prefix = '\\\\?\\'
        rpc = AsyncMock(return_value={'data': [
            dict(id='one', cwd=prefix + str(self.root).swapcase(), updatedAt=995),
        ]})
        with patch.object(self.chat.rpc, 'call', rpc):
            page = await self.chat.threads({'folder': prefix + str(self.root).lower()})
        self.assertEqual([r['id'] for r in page['threads']], ['one'])
        self.assertEqual(rpc.await_args.args[1]['cwd'], str(self.root))

    async def test_live_frames_carry_only_changes(self):
        room = await self.start()
        queue = asyncio.Queue()
        room.listeners.add(queue)

        def frames(*updates):
            for method, params in updates:
                room.update(method, dict(threadId='one', turnId='turn', **params))
            room.flush()
            found = []
            while not queue.empty():
                found.append(json.loads(queue.get_nowait()))
            return found

        delta, output = 'item/agentMessage/delta', 'item/commandExecution/outputDelta'
        self.assertEqual(frames((delta, dict(itemId='item', delta='d')), (delta, dict(itemId='item', delta='e'))),
                         [dict(type='items', turn='turn', items=[], added=[dict(id='item', text='de')])])
        frame, = frames((output, dict(itemId='run', delta='x')), (output, dict(itemId='run', delta='y')))
        self.assertEqual((frame['items'], frame['added']),
                         ([dict(id='run', kind='command', cut=False, output='xy', seconds=None)], []))
        frame, = frames(('item/completed', dict(item=dict(id='run', type='commandExecution', durationMs=45))))
        self.assertEqual(frame['items'][0]['seconds'], .045)
        self.assertEqual(frames(), [])
        frame, = frames((delta, dict(itemId='item', delta='z' * 40000)))
        self.assertEqual((len(frame['items'][0]['text']), frame['items'][0]['cut'], frame['added']), (32768, True, []))
        frame, = frames(('item/completed', dict(item=dict(id='item', type='agentMessage', text='done',
                                                         phase='commentary'))))
        self.assertEqual(frame['items'][0]['text'], 'done')
        self.assertFalse(frame['items'][0]['final'])
        room.change('working')
        self.assertEqual(json.loads(queue.get_nowait())['type'], 'snapshot')

    async def test_roots_external_history_and_approval(self):
        page = await self.request('GET', BASE, headers=self.headers)
        self.assertEqual([r['id'] for r in page['threads']], ['one'])
        await self.request('GET', BASE + '/outside', 403, headers=self.headers)
        await self.request('POST', BASE, 403, headers=self.headers, json=dict(folder=str(self.root.parent)))
        await self.request('POST', BASE, 400, headers=self.headers, json=dict(folder=str(self.root), access='full'))
        history = await self.request('GET', THREAD, headers=self.headers)
        self.assertEqual(history['turns'][0]['id'], 'foreign')
        room = self.chat.rooms['one']
        self.assertFalse(room.loaded)
        self.assertEqual((await self.post('/messages', 409, text='new'))['error']['code'], 'busy_elsewhere')
        await self.post('/messages', 400, text='new', access='full')
        await self.post('/messages', text='force', force=True)
        async with asyncio.timeout(8):
            while not room.pending:
                await asyncio.sleep(.01)
        url = '/requests/' + next(iter(room.pending))
        await self.post(url, decision='allow_session')
        self.assertEqual((await self.chat.rpc.call('probe', {}))['cmd'], {'decision': 'acceptForSession'})

    def test_newest_windows_program(self):
        base = self.root / 'OpenAI/Codex/bin'
        for index, name in enumerate(('b7228721de70d651', '24dcc9f70415adc7')):
            (base / name).mkdir(parents=True)
            program = base / name / 'codex.exe'
            program.write_bytes(b'')
            program.chmod(0o755)
            os.utime(program, (1000 + index, 1000 + index))
        with patch('pitocore.codex_rpc.WINDOWS', True), patch('shutil.which', return_value=None), \
                patch.dict(os.environ, LOCALAPPDATA=str(self.root)):
            found = codex_rpc_executable(SimpleNamespace(codex=self.root / 'missing'), 'codex')
        self.assertEqual(Path(found).parent.name, '24dcc9f70415adc7')

    async def test_child_death_and_idle_stop(self):
        room = await self.start()
        await self.chat.expire()
        self.assertIsNotNone(self.chat.rpc.process)
        await self.post('/messages', 503, text='exit')
        self.assertEqual(room.state, 'failed')
        self.assertFalse(room.pending)
        await self.chat.info()
        self.assertEqual(IDLE, 1800)
        self.assertAlmostEqual(self.chat.timer.when() - asyncio.get_running_loop().time(), IDLE, delta=2)
        await self.chat.expire()
        self.assertIsNone(self.chat.rpc.process)

    async def test_slow_socket_and_attachments(self):
        class Slow:
            async def __aiter__(self):
                await asyncio.sleep(10)
                yield None

            async def send_str(self, value):
                await asyncio.sleep(10)

        room = await self.start()
        with patch('pitocore.codex_chat.SEND_TIMEOUT', .01), self.assertRaises(TimeoutError):
            await self.chat.relay(Slow(), room, AsyncMock())
        self.assertFalse(room.listeners)
        with patch.object(Path, 'home', return_value=self.root):
            for name in ('one.jpg', 'two.txt'):
                await self.request('PUT', '/files/content?codex=true&name=' + name, 201, headers=self.headers, data=b'x')
            paths = [str(self.root / 'Downloads/PitoCORE' / name) for name in ('one.jpg', 'two.txt')]
            result = inputs(self.core.files, dict(text='test', files=paths))
            self.assertEqual(result[1], dict(type='localImage', path=paths[0]))
            self.assertTrue(result[0]['text'].endswith(paths[1]))
            with self.assertRaises(ApiError):
                inputs(self.core.files, dict(text='test', files=[str(self.root)]))
