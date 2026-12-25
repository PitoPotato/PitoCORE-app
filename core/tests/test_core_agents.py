import asyncio
import hashlib
import io
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from datetime import UTC, datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from aiohttp import WSMsgType

from pitocore.agents import Agents
from pitocore.ai_usage import Usage
from pitocore.auth import SESSION_IDLE, UNLOCK_IDLE, digest
from pitocore.config import Config
from pitocore.errors import ApiError
from pitocore.files import Files
from pitocore.hook_config import command, configure, definitions
from pitocore.hooks import SCRIPT
from pitocore.http import CORE
from pitocore.process import run
from pitocore.terminal import Terminal
from test_core_auth import CoreTest


CLAUDE_USAGE_TEXT = """You are currently using your subscription to power your Claude Code usage

Current session: 15% used · 1h 42m of 5h · resets Dec 24, 9:20pm (UTC)
Current week (all models): 3% used · day 4 of 7 · resets Dec 27, 11pm (UTC)

What's contributing to your usage?
"""


async def eventually(predicate, seconds=4):
    async with asyncio.timeout(seconds):
        while not (value := predicate()):
            await asyncio.sleep(0.01)
    return value


async def event_of(ws, kind, predicate=None):
    async with asyncio.timeout(4):
        while True:
            item = await ws.receive_json()
            if item['type'] == kind and (predicate is None or predicate(item)):
                return item


class AgentTerminal:
    def __init__(self, config):
        self.files = Files(config)
        self.launches = []
        self.keyboard = False
        self.targets = [dict(server=123, id='%3', session='$1', window='@2', pid=432, program='claude',
                             folder=str(config.roots[0]))]

    async def sessions(self):
        return [{'id': '$1', 'name': 'sandbox-test', 'created': 123, 'attention': None}]

    async def agent_panes(self):
        return list(self.targets)

    async def event_snapshot(self):
        return await self.sessions(), await self.agent_panes()

    async def recent_input(self, session):
        return self.keyboard

    async def create(self, name, folder, command=()):
        self.launches.append((name, str(folder), command))
        return {'id': '$1'}


class UsageTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.config = Config(root, claude=root / 'fake-claude', codex=root / 'fake-codex')
        self.config.claude.touch()
        self.config.codex.touch()
        self.now = self.utc(2026, 12, 24, 19)
        self.rpc = AsyncMock(return_value={'rateLimits': {}})
        state = SimpleNamespace(clock=lambda: self.now)
        chat = SimpleNamespace(ready=AsyncMock(), rpc=SimpleNamespace(call=self.rpc))
        self.usage = Usage(self.config, state, chat, clock=lambda: self.now)
        self.addAsyncCleanup(self.usage.close)
        self.agents = Agents(self.config, state, None, None, self.usage)
        self.enterContext(patch('pitocore.ai_usage.executable', side_effect=
                                lambda config, name: str(config.claude) if config.claude.is_file() else None))
        self.run = self.enterContext(patch('pitocore.ai_usage.run'))
        self.reply(CLAUDE_USAGE_TEXT)

    async def reading(self):
        self.usage.read()
        await asyncio.gather(*self.usage.tasks.values())
        return self.usage.read()

    @staticmethod
    def utc(*args):
        return int(datetime(*args, tzinfo=UTC).timestamp())

    def reply(self, result, *, is_error=False):
        self.run.return_value = 0, json.dumps({'is_error': is_error, 'result': result}, ensure_ascii=False)

    async def test_claude_usage_reads_exact_output_and_caches_for_five_minutes(self):
        with patch.dict(os.environ, {'TZ': 'fixture-timezone', 'DISABLE_AUTOUPDATER': '0', 'PITO_TEST': 'fixture'}):
            first = (await self.reading())['claude']
        self.assertEqual(first, {'state': 'known', 'read_at': self.now, 'windows': {
            'five_hour': {'used_percent': 15, 'resets_at': self.utc(2026, 12, 24, 21, 20)},
            'seven_day': {'used_percent': 3, 'resets_at': self.utc(2026, 12, 27, 23)},
        }})
        args, options = self.run.await_args
        self.assertEqual(args, (str(self.config.claude), '-p', '/usage', '--safe-mode', '--output-format', 'json',
                                '--no-session-persistence', '--tools', ''))
        self.assertEqual((options['timeout'], options['cwd']), (15, self.config.data_dir))
        self.assertNotIn('stdin', options)
        self.assertEqual({key: options['env'][key] for key in ('TZ', 'DISABLE_AUTOUPDATER', 'PITO_TEST')},
                         {'TZ': 'UTC', 'DISABLE_AUTOUPDATER': '1', 'PITO_TEST': 'fixture'})
        self.reply('Current session: 21% used resets Dec 24, 10pm (UTC)')
        self.now += 299
        self.assertEqual((await self.reading())['claude'], first)
        self.assertEqual((self.run.await_count, self.rpc.await_count), (1, 1))
        self.now += 1
        updated = (await self.reading())['claude']
        self.assertEqual(updated, {'state': 'known', 'read_at': self.now, 'windows': {
            'five_hour': {'used_percent': 21, 'resets_at': self.utc(2026, 12, 24, 22)},
        }})
        self.assertEqual((self.run.await_count, self.rpc.await_count), (2, 2))

    async def test_claude_dates_use_nearest_year_and_only_valid_utc_lines(self):
        self.now = self.utc(2027, 12, 31, 20)
        self.reply("""Current session: 15.5% used · extra text · resets Jan 1, 12am (UTC)
Current week (all models): 10% used · resets Feb 29, 12pm (UTC)
Current week (all models): 1% used · no reset available
Current week (all models): 2% used · resets Jan 1, 1pm (PST)
Current week (all models): 3% used · resets Feb 30, 1pm (UTC)
Current week (all models): 4% used · resets Xxx 1, 1pm (UTC)
Current week (all models): 5% used · resets Jan 1, 14pm (UTC)
Current week (all models): 6% used · resets Jan 1, 1:60pm (UTC)
Current week (all models): 7% used · resets Jan 1, 1pm (UTC) trailing text
Other: 8% used · resets Jan 1, 1pm (UTC)
 Current week (all models): 9% used · resets Jan 1, 1pm (UTC)
""")
        windows = (await self.reading())['claude']['windows']
        self.assertEqual(windows, {
            'five_hour': {'used_percent': 15.5, 'resets_at': self.utc(2028, 1, 1)},
            'seven_day': {'used_percent': 10, 'resets_at': self.utc(2028, 2, 29, 12)},
        })
        self.now = self.utc(2100, 3, 2)
        self.reply('Current session: 5% used · resets Feb 29, 1pm (UTC)')
        windows = (await self.reading())['claude']['windows']
        self.assertEqual(windows, {'five_hour': {'used_percent': 5, 'resets_at': self.utc(2104, 2, 29, 13)}})

    async def test_failed_claude_polls_keep_the_last_reading(self):
        first = (await self.reading())['claude']
        for code, reply in (
            (0, '{"is_error": false, "result": "unfamiliar text"}'),
            (0, json.dumps({'is_error': True, 'result': CLAUDE_USAGE_TEXT})),
            (0, json.dumps({'is_error': 0, 'result': CLAUDE_USAGE_TEXT})),
            (0, '{"is_error": false, "result": {}}'),
            (0, 'partial JSON'),
            (1, self.run.return_value[1]),
        ):
            with self.subTest(code=code, reply=reply):
                self.now += 300
                self.run.return_value = code, reply
                self.assertEqual((await self.reading())['claude'], first)
        self.run.side_effect = ApiError(504, 'timeout', 'Fixture process timed out')
        self.now += 300
        self.assertEqual((await self.reading())['claude'], first)
        self.config.claude.unlink()
        self.now += 300
        calls = self.run.await_count
        self.assertEqual((await self.reading())['claude'], first)
        self.assertEqual(self.run.await_count, calls)

    async def test_claude_and_codex_poll_together_and_fail_independently(self):
        claude_started, codex_started = asyncio.Event(), asyncio.Event()

        async def claude(*args, **kwargs):
            claude_started.set()
            await codex_started.wait()
            return self.run.return_value

        async def codex(*args):
            codex_started.set()
            await claude_started.wait()
            raise OSError('Fixture process was unavailable')

        self.run.side_effect, self.rpc.side_effect = claude, codex
        result = await asyncio.wait_for(self.reading(), 3)
        self.assertEqual((result['claude']['state'], result['codex']['state']), ('known', 'unknown'))

    async def test_empty_or_invalid_status_report_keeps_the_last_reading(self):
        first = (await self.reading())['claude']
        self.now += 1
        for event in ({}, {'five_hour': {'used_percentage': 1}}):
            await self.agents.hook({'agent': 'status', 'event': event}, None)
            self.assertEqual((await self.reading())['claude'], first)
        await self.agents.hook({'agent': 'status', 'event': {
            'seven_day': {'used_percentage': 8, 'resets_at': self.now + 200},
        }}, None)
        self.assertEqual((await self.reading())['claude'],
                         {'state': 'known', 'read_at': self.now, 'windows': {
                             'seven_day': {'used_percent': 8, 'resets_at': self.now + 200},
                         }})


@unittest.skipUnless(sys.platform == 'linux', 'Agent routes use Linux agent hooks')
class AgentTests(CoreTest):
    def settings(self):
        claude, codex = self.root / 'fake-claude', self.root / 'fake-codex'
        claude.touch()
        codex.touch()
        claude.chmod(0o700)
        codex.chmod(0o700)
        return Config(self.root / 'private', roots=(self.root,), claude=claude, codex=codex)

    def app_options(self):
        self.terminal = AgentTerminal(self.config)
        return {'terminal': self.terminal}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.core = self.client.server.app[CORE]
        self.core.agents.wait = 1
        self.owner, self.headers = await self.identity(('view', 'agents', 'terminal'))
        self.transcript = self.root / 'fixture-transcript.jsonl'
        self.transcript.write_text('fixture', encoding='utf-8')

    async def identity(self, permissions, unlock=True):
        self.state.run("DELETE FROM pairings WHERE status='approved'")
        device = await self.register(permissions)
        headers = await self.sign_in(device)
        if unlock:
            await self.unlock(device, headers)
        return device, headers

    async def listener(self, headers=None, **query):
        ws = await self.client.ws_connect('/api/v1/events', headers=headers or self.headers, params=query)
        self.addAsyncCleanup(ws.close)
        await eventually(lambda: ws and len(self.core.events.listeners) > 0)
        return ws

    def packet(self, event='PermissionRequest', agent='claude', **fields):
        defaults = dict(hook_event_name=event, session_id='fixture-session',
                        cwd=str(self.root), transcript_path=str(self.transcript),
                        tool_name='Bash', tool_input={'command': 'echo fixture'})
        return {'agent': agent, 'server': '123', 'pane': '%3', 'event': dict(defaults, **fields)}

    async def hook(self, event='PermissionRequest', **fields):
        peer = asyncio.get_running_loop().create_future()
        return await self.core.agents.hook(self.packet(event, **fields), peer)

    async def pending(self, event='PermissionRequest', **fields):
        peer = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(self.core.agents.hook(self.packet(event, **fields), peer))

        async def cleanup():
            if not peer.done():
                peer.set_result(b'')
            await asyncio.gather(task, return_exceptions=True)

        self.addAsyncCleanup(cleanup)
        entry = await eventually(lambda: next(iter(self.core.agents.pending.values()), None))
        return task, entry['id'], peer

    async def answer(self, identifier, label, *, expected=204, **fields):
        return await self.request('POST', f'/agents/requests/{identifier}', expected,
                                  headers=self.headers, json={'decision': label, **fields})

    async def test_allow_and_deny_are_one_shot_and_audit_hashes_the_exact_input(self):
        ws = await self.listener()
        data = {'command': 'echo fixture-private'}
        for label, agent in (('allow', 'claude'), ('deny', 'codex')):
            task, identifier, _ = await self.pending(agent=agent, tool_input=data)
            response = await self.request('GET', '/agents/requests', headers=self.headers)
            self.assertEqual(json.loads(response['requests'][0]['input']), data)
            await self.answer(identifier, label)
            self.assertEqual(await task, {'hookSpecificOutput': {
                'hookEventName': 'PermissionRequest', 'decision': {'behavior': label}}})
            self.assertEqual(self.state.one('SELECT state FROM agent_sessions WHERE agent=?', agent)[0], 'working')
            await self.answer(identifier, label, expected=409)
        log = (await self.request('GET', '/audit', headers=self.headers))['entries']
        decisions = [row for row in log if row['action'] == 'agent.answer']
        self.assertEqual([row['result'] for row in decisions], ['deny', 'allow'])
        hashed = hashlib.sha256(b'{"command":"echo fixture-private"}').hexdigest()
        self.assertTrue(all(row['target'] == f'Bash {hashed}' for row in decisions))
        self.assertNotIn('fixture-private', str(log))
        self.assertFalse(ws.closed)

    async def test_two_devices_cannot_answer_the_same_request(self):
        await self.listener()
        _, second = await self.identity(('view', 'agents'))
        await self.listener(second)
        task, identifier, _ = await self.pending()
        results = await asyncio.gather(*(
            self.client.post(f'/api/v1/agents/requests/{identifier}', headers=headers, json={'decision': label})
            for headers, label in ((self.headers, 'allow'), (second, 'deny'))))
        for response in results:
            await response.read()
        self.assertEqual(sorted(response.status for response in results), [204, 409])
        decision = (await task)['hookSpecificOutput']['decision']['behavior']
        self.assertEqual(decision, 'allow' if results[0].status == 204 else 'deny')

    async def test_no_listener_timeout_revoke_and_disconnect_all_defer(self):
        self.assertEqual(await self.hook(), {})
        await self.listener()
        self.core.agents.wait = 0.35
        task, identifier, _ = await self.pending()
        self.assertEqual(await asyncio.wait_for(task, 2), {})
        await self.answer(identifier, 'allow', expected=409)
        self.core.agents.wait = 3
        task, _, peer = await self.pending()
        peer.set_result(b'')
        self.assertEqual(await task, {})
        task, _, _ = await self.pending()
        self.assertTrue(self.state.revoke(self.owner))
        self.assertEqual(await asyncio.wait_for(task, 2), {})

    async def test_pending_request_survives_network_change_and_reaches_reconnected_listener(self):
        ws = await self.listener()
        self.core.agents.wait = 5
        task, identifier, _ = await self.pending()
        await ws.close()
        await eventually(lambda: not self.core.events.listeners)
        await self.answer(identifier, 'allow', expected=409)
        self.assertIn(identifier, self.core.agents.pending)
        self.assertEqual(await self.hook(session_id='new-request-without-listener'), {})
        await self.listener()
        await self.answer(identifier, 'deny')
        self.assertEqual((await task)['hookSpecificOutput']['decision']['behavior'], 'deny')

    async def test_pending_request_defers_when_reconnect_grace_ends(self):
        ws = await self.listener()
        self.core.agents.wait = 5
        with patch('pitocore.agents.LISTENER_GRACE', 0.1):
            task, identifier, _ = await self.pending()
            await ws.close()
            self.assertEqual(await asyncio.wait_for(task, 2), {})
        self.assertNotIn(identifier, self.core.agents.pending)

    async def test_revoked_or_unpermitted_disconnected_device_gets_no_grace(self):
        for revoke in (False, True):
            with self.subTest(revoke=revoke):
                ws = await self.listener()
                self.core.agents.wait = 10
                task, identifier, _ = await self.pending()
                await ws.close()
                await eventually(lambda: not self.core.events.listeners)
                self.assertIn(identifier, self.core.agents.pending)
                if revoke:
                    self.state.revoke(self.owner)
                else:
                    self.state.run('UPDATE devices SET permissions=? WHERE id=?', '["view"]', self.owner)
                self.assertEqual(await asyncio.wait_for(task, 2), {})
                if not revoke:
                    self.state.run('UPDATE devices SET permissions=? WHERE id=?',
                                   '["view","agents","terminal"]', self.owner)

    async def test_native_completion_closes_request_and_unknown_event_does_not_guess(self):
        self.assertEqual(await self.hook('UnknownEvent'), {})
        self.assertEqual((await self.request('GET', '/agents/sessions', headers=self.headers))['sessions'][0]['state'],
                         'unknown')
        await self.listener()
        task, identifier, _ = await self.pending()
        await self.hook('PostToolUse', tool_input={'command': 'another fixture'})
        self.assertIn(identifier, self.core.agents.pending)
        await self.hook('PostToolUse')
        self.assertEqual(await task, {})
        await self.answer(identifier, 'allow', expected=409)

    async def test_ended_pane_closes_pending(self):
        await self.listener()
        self.core.agents.wait = 3
        task, _, _ = await self.pending()
        self.terminal.targets.clear()
        await self.core.agents.terminal_snapshot()
        self.assertEqual(await asyncio.wait_for(task, 2), {})

    async def test_waiting_hook_sleeps_until_a_change(self):
        await self.listener()
        self.core.agents.wait = 3
        with patch.object(self.core.events, 'approving_keys', wraps=self.core.events.approving_keys) as eligible:
            task, identifier, _ = await self.pending()
            await asyncio.sleep(0.05)
            calls = eligible.await_count
            await asyncio.sleep(0.6)
            self.assertEqual(eligible.await_count, calls)
            await self.answer(identifier, 'terminal')
            self.assertEqual(await task, {})

    async def test_large_input_cannot_be_allowed_and_control_characters_are_visible(self):
        await self.listener()
        task, identifier, _ = await self.pending(tool_input={'command': 'x' * (64 * 1024)})
        response = await self.request('GET', '/agents/requests', headers=self.headers)
        self.assertTrue(response['requests'][0]['truncated'])
        await self.answer(identifier, 'allow', expected=409)
        await self.answer(identifier, 'deny')
        await task

    async def test_missing_documented_command_cannot_be_allowed(self):
        await self.listener()
        task, identifier, _ = await self.pending(tool_input={'description': 'fixture with no command'})
        response = await self.request('GET', '/agents/requests', headers=self.headers)
        self.assertFalse(response['requests'][0]['complete'])
        await self.answer(identifier, 'allow', expected=409)
        await self.answer(identifier, 'deny')
        await task
        task, identifier, _ = await self.pending(tool_input={'command': 'fixture\x1b[31m\x08\n'})
        response = await self.request('GET', '/agents/requests', headers=self.headers)
        display = response['requests'][0]['input']
        self.assertNotIn('\x1b', display)
        self.assertIn('\\u001b[31m', display)
        self.assertEqual(json.loads(display)['command'], 'fixture\x1b[31m\x08\n')
        await self.answer(identifier, 'deny')
        await task

    async def test_claude_questions_accept_choices_multiselect_and_free_text(self):
        await self.listener()
        questions = {'questions': [{'question': 'Select', 'options': [{'label': 'a'}, {'label': 'b'}],
                                   'multiSelect': True},
                                  {'question': 'Describe', 'options': [{'label': 'c'}]}]}
        task, identifier, _ = await self.pending('PreToolUse', tool_name='AskUserQuestion', tool_input=questions)
        await self.answer(identifier, 'allow', expected=400, answers={'Select': ['other'], 'Describe': 'details'})
        await self.answer(identifier, 'allow', answers={'Select': ['a', 'b'], 'Describe': 'free fixture answer'})
        wire = (await task)['hookSpecificOutput']
        self.assertEqual(wire['permissionDecision'], 'allow')
        self.assertEqual(wire['updatedInput']['questions'], questions['questions'])
        self.assertEqual(wire['updatedInput']['answers'], {'Select': 'a, b', 'Describe': 'free fixture answer'})
        audit = await self.request('GET', '/audit', headers=self.headers)
        self.assertNotIn('free fixture answer', str(audit))

    async def test_ended_agent_stays_gone_until_a_new_launch_in_its_pane(self):
        launch = {'agent': 'claude', 'folder': str(self.root)}
        await self.request('POST', '/agents/start', 201, headers=self.headers, json=launch)
        await self.hook('SessionStart')
        self.assertEqual(self.core.agents.starting, {})
        await self.hook('Notification', notification_type='idle_prompt')
        running = await self.request('GET', '/agents/sessions', headers=self.headers)
        self.assertEqual(running['sessions'][0]['state'], 'idle')
        await self.hook('SessionEnd')
        self.assertEqual(await self.request('GET', '/agents/sessions', headers=self.headers), {'sessions': []})

        launch['resume'] = 'fixture-session'
        await self.request('POST', '/agents/start', 201, headers=self.headers, json=launch)
        running = await self.request('GET', '/agents/sessions', headers=self.headers)
        self.assertEqual((running['sessions'][0]['id'], running['sessions'][0]['state']), ('fixture-session', 'unknown'))

    async def test_first_hook_can_arrive_while_the_terminal_is_being_created(self):
        agents = self.core.agents
        listed = agents.panes
        creating, hook_observed_pane = asyncio.Event(), asyncio.Event()

        async def create(*_):
            creating.set()
            await hook_observed_pane.wait()
            return {'id': '$1'}

        async def panes(fresh=False):
            result = await listed(fresh)
            if not fresh:
                hook_observed_pane.set()
            return result

        async def first_hook():
            await creating.wait()
            await self.hook('SessionStart')

        with patch.object(self.terminal, 'create', create), patch.object(agents, 'panes', panes):
            async with asyncio.timeout(5), asyncio.TaskGroup() as tasks:
                tasks.create_task(agents.start('claude', str(self.root), None))
                tasks.create_task(first_hook())
        self.assertEqual(agents.starting, {})

    async def test_saved_conversation_can_resume_in_its_own_folder_only(self):
        await self.hook('SessionStart')
        await self.hook('SessionEnd')
        recent = await self.request('GET', '/agents/recent', headers=self.headers)
        self.assertEqual(recent['sessions'][0]['id'], 'fixture-session')
        self.assertEqual(recent['sessions'][0]['state'], 'finished')
        folder = self.root / 'other'
        folder.mkdir()
        await self.request('POST', '/agents/start', 409, headers=self.headers,
                           json={'agent': 'claude', 'resume': 'fixture-session', 'folder': str(folder)})
        result = await self.request('POST', '/agents/start', 201, headers=self.headers,
                                    json={'agent': 'claude', 'resume': 'fixture-session', 'folder': str(self.root)})
        self.assertEqual(result['session'], '$1')
        self.assertEqual(self.terminal.launches[-1][2][:4], (sys.executable, '-I', SCRIPT, 'launch'))
        self.assertEqual(self.terminal.launches[-1][2][-3:],
                         (str(self.config.claude), '--resume', 'fixture-session'))
        self.terminal.targets.clear()
        self.core.agents.panes_until = None
        self.transcript.unlink()
        await self.request('POST', '/agents/start', 404, headers=self.headers,
                           json={'agent': 'claude', 'resume': 'fixture-session', 'folder': str(self.root)})

    async def test_usage_uses_documented_values_and_polls_codex_at_most_every_five_minutes(self):
        self.enterContext(patch('pitocore.ai_usage.run', return_value=(1, '')))
        self.core.usage.clock = lambda: self.now
        self.core.chat.ready = AsyncMock()
        self.core.chat.rpc.call = AsyncMock(return_value={'rateLimits': {
            'individualLimit': {'limit': '30', 'remainingPercent': 67, 'resetsAt': 1200},
            'primary': {'usedPercent': 42, 'resetsAt': None, 'windowDurationMins': 10080},
            'secondary': {'usedPercent': 16, 'resetsAt': 1100, 'windowDurationMins': 300}}})
        await self.core.agents.hook({'agent': 'status', 'event': {
            'five_hour': {'used_percentage': 37.5, 'resets_at': 1200},
            'seven_day': {'used_percentage': None}}}, None)
        usage = await self.request('GET', '/agents/usage', headers=self.headers)
        await asyncio.gather(*self.core.usage.tasks.values())
        usage = await self.request('GET', '/agents/usage', headers=self.headers)
        self.assertEqual(usage['claude']['windows'], {'five_hour': {'used_percent': 37.5, 'resets_at': 1200}})
        self.assertEqual(usage['codex']['windows'], {
            'monthly': {'used_percent': 33, 'resets_at': 1200},
            'seven_day': {'used_percent': 42, 'resets_at': None},
            'five_hour': {'used_percent': 16, 'resets_at': 1100}})
        self.core.chat.rpc.call.return_value = {'rateLimits': {
            'primary': {'usedPercent': 88, 'resetsAt': 1500, 'windowDurationMins': 45},
            'secondary': {'usedPercent': 2}}}
        for offset in (299, 1):
            self.now += offset
            usage = await self.request('GET', '/agents/usage', headers=self.headers)
        await asyncio.gather(*self.core.usage.tasks.values())
        usage = await self.request('GET', '/agents/usage', headers=self.headers)
        self.assertEqual(usage['codex']['windows'], {'45_minutes': {'used_percent': 88, 'resets_at': 1500}})
        self.assertEqual(self.core.chat.rpc.call.await_count, 2)
        self.core.chat.rpc.call.assert_awaited_with('account/rateLimits/read', {})

    async def test_view_stream_filters_details_and_replays_visible_changes(self):
        owner_ws = await self.listener()
        _, view = await self.identity(('view',))
        ws = await self.listener(view)
        initial = await event_of(ws, 'reset')
        self.core.events.publish('terminal', {'fixture': 'private terminal target'}, 'terminal', snapshot=True)
        self.core.events.publish('agent', {'agent': 'claude', 'state': 'working'})
        frames = []
        async with asyncio.timeout(3):
            while True:
                item = await ws.receive_json()
                frames.append(item)
                if item['type'] == 'agent':
                    break
        self.assertNotIn('private terminal target', str(frames))
        frame = await event_of(owner_ws, 'terminal', lambda item: 'fixture' in item['data'])
        self.assertEqual(frame['data'], {'fixture': 'private terminal target'})
        await ws.close()
        self.core.events.publish('agent', {'agent': 'claude', 'state': 'idle'})
        resumed = await self.listener(view, stream=initial['stream'], after=frames[-1]['counter'])
        self.assertEqual((await event_of(resumed, 'agent'))['data']['state'], 'idle')

    async def test_expired_event_cursor_resets_and_locked_listener_sees_only_request_notice(self):
        _, locked = await self.identity(('view', 'agents'), unlock=False)
        ws = await self.listener(locked)
        initial = await event_of(ws, 'reset')
        await ws.close()
        notice = {'id': 'fixture-request', 'agent': 'claude', 'kind': 'permission'}
        self.core.events.publish('requests', [notice], 'agent_notices', snapshot=True)
        self.core.events.publish('agents', {'sessions': [{'folder': 'fixture-private'}]}, 'agents', snapshot=True)
        for index in range(130):
            self.core.events.publish('agent', {'fixture': index})
        resumed = await self.listener(locked, stream=initial['stream'], after=initial['counter'])
        reset = await event_of(resumed, 'reset')
        self.assertGreater(reset['counter'], initial['counter'])
        self.assertEqual(reset['data']['requests'], [notice])
        self.assertNotIn('agents', reset['data'])
        await self.request('GET', '/agents/requests', 403, headers=locked)

    async def test_locked_listener_keeps_request_waiting_and_can_defer_to_terminal(self):
        device, locked = await self.identity(('view', 'agents'), unlock=False)
        listener = await self.listener(locked)
        task, identifier, _ = await self.pending()
        notice = await event_of(listener, 'requests')
        self.assertEqual(notice['data'], [{'id': identifier, 'agent': 'claude', 'kind': 'permission'}])
        await self.request('GET', '/agents/requests', 403, headers=locked)
        await self.request('POST', f'/agents/requests/{identifier}', 403,
                           headers=locked, json={'decision': 'allow'})
        await self.request('POST', f'/agents/requests/{identifier}', 204,
                           headers=locked, json={'decision': 'terminal'})
        self.assertEqual(await task, {})
        self.assertEqual(self.state.one('SELECT state FROM agent_sessions')[0], 'waiting_permission')
        audit = await self.request('GET', '/audit', headers=locked)
        self.assertEqual(audit['entries'][0]['result'], 'terminal')
        denial, denied, _ = await self.pending()
        await self.request('POST', f'/agents/requests/{denied}', 400,
                           headers=locked, json={'decision': 'deny', 'answers': {}})
        await self.request('POST', f'/agents/requests/{denied}', 204,
                           headers=locked, json={'decision': 'deny'})
        self.assertEqual((await denial)['hookSpecificOutput']['decision']['behavior'], 'deny')
        task, identifier, _ = await self.pending()
        await self.unlock(device, locked)
        self.assertEqual((await self.request('GET', '/agents/requests', headers=locked))['requests'][0]['id'], identifier)
        await self.request('POST', f'/agents/requests/{identifier}', 204,
                           headers=locked, json={'decision': 'allow'})
        self.assertEqual((await task)['hookSpecificOutput']['decision']['behavior'], 'allow')
        self.assertEqual(self.state.one('SELECT state FROM agent_sessions')[0], 'working')

    async def test_recent_keyboard_input_leaves_codex_and_claude_questions_in_terminal(self):
        await self.listener()
        self.terminal.keyboard = True
        self.assertEqual(await self.hook(agent='codex'), {})
        self.assertEqual(self.state.one('SELECT state FROM agent_sessions WHERE agent=?', 'codex')[0],
                         'waiting_permission')
        self.assertEqual(await self.hook('PreToolUse', tool_name='AskUserQuestion'), {})
        self.assertEqual(self.state.one('SELECT state FROM agent_sessions WHERE agent=?', 'claude')[0], 'waiting_answer')
        self.assertFalse(self.core.agents.requests())
        task, identifier, _ = await self.pending()
        await self.answer(identifier, 'terminal')
        self.assertEqual(await task, {})

    async def test_allowing_exit_plan_mode_returns_original_tool_input(self):
        await self.listener()
        plan = {'plan': 'Fixture plan', 'planFilePath': '/fixture/plan'}
        task, identifier, _ = await self.pending(tool_name='ExitPlanMode', tool_input=plan)
        await self.answer(identifier, 'allow')
        wire = (await task)['hookSpecificOutput']
        self.assertEqual(wire['decision'], {'behavior': 'allow', 'updatedInput': plan})

    async def test_late_tool_completion_cannot_overwrite_stop_and_subagent_stop_is_scoped(self):
        await self.listener()
        task, identifier, _ = await self.pending()
        await self.hook('Stop', agent_id='fixture-subagent')
        self.assertIn(identifier, self.core.agents.pending)
        self.assertEqual(self.state.one('SELECT state FROM agent_sessions')[0], 'waiting_permission')
        await self.hook('PostToolUse', agent_id='fixture-subagent')
        self.assertIn(identifier, self.core.agents.pending)
        await self.hook('Stop')
        await self.hook('PostToolUse')
        self.assertEqual(await task, {})
        self.assertEqual(self.state.one('SELECT state FROM agent_sessions')[0], 'idle')

    async def test_event_stream_sleeps_until_access_changes(self):
        # Polling cannot be hidden by suppressing duplicate frames.
        with patch.object(self.auth, 'event_access', wraps=self.auth.event_access) as access:
            ws = await self.listener()
            await event_of(ws, 'reset')
            await asyncio.sleep(0.1)
            calls = access.call_count
            await asyncio.sleep(0.6)
            self.assertEqual(access.call_count, calls)
            await self.request('POST', '/auth/lock', 204, headers=self.headers)
            await event_of(ws, 'reset')
            self.assertGreater(access.call_count, calls)
            self.assertTrue(self.state.revoke(self.owner))
            async with asyncio.timeout(1):
                while (message := await ws.receive()).type != WSMsgType.CLOSE:
                    self.assertFalse(ws.closed)
            self.assertEqual(message.data, 4001)

    async def test_event_unlock_deadline_wakes_without_a_publish(self):
        self.auth.clock = time.monotonic
        _, headers = await self.identity(('view', 'agents'))
        raw = headers['Authorization'].split()[1]
        key = digest(raw)
        self.core.events.publish('agents', {'sessions': []}, 'agents', snapshot=True)
        ws = await self.listener(headers)
        self.assertIn('agents', (await event_of(ws, 'reset'))['data'])
        self.auth.sessions[key]['unlocked'] = time.monotonic() - UNLOCK_IDLE + 0.3
        self.core.events.access_changed()
        self.assertNotIn('agents', (await event_of(ws, 'reset'))['data'])

    async def test_event_session_idle_deadline_closes_without_a_publish(self):
        self.auth.clock = time.monotonic
        _, headers = await self.identity(('view',))
        key = digest(headers['Authorization'].split()[1])
        ws = await self.listener(headers)
        await event_of(ws, 'reset')
        self.auth.sessions[key]['used'] = self.auth.clock() - SESSION_IDLE + 0.15
        self.core.events.access_changed()
        async with asyncio.timeout(1):
            while (message := await ws.receive()).type != WSMsgType.CLOSE:
                self.assertFalse(ws.closed)
        self.assertEqual(message.data, 4001)


class HookSettingsTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.config = Config(self.root / 'private')
        self.claude = self.root / '.claude/settings.json'
        self.codex = self.root / '.codex/hooks.json'

    def configure(self, install, answer='yes'):
        output = io.StringIO()
        with redirect_stdout(output):
            result = configure(self.config, install, self.root, lambda _: answer)
        return result, output.getvalue()

    def put(self, path, data):
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps(data), encoding='utf-8')

    def test_missing_settings_and_confirmation(self):
        self.assertEqual(self.configure(True, 'no')[0], 1)
        self.assertFalse(self.claude.exists())
        result, output = self.configure(True)
        self.assertEqual(result, 0)
        self.assertIn('review and trust', output)
        self.assertTrue(self.codex.exists())
        self.assertIn('PreToolUse', json.loads(self.claude.read_bytes())['hooks'])
        self.assertIn('already match', self.configure(True)[1])
        self.configure(False)
        self.assertEqual(json.loads(self.claude.read_bytes()), {})
        self.assertEqual(json.loads(self.codex.read_bytes()), {})

    def test_preserves_owner_hooks_settings_and_status_line(self):
        owner_hook = {'hooks': [{'type': 'command', 'command': 'fixture-existing-hook'}]}
        claude = {'theme': 'fixture-theme', 'hooks': {'PermissionRequest': [owner_hook]},
                  'statusLine': {'type': 'command', 'command': 'fixture-original-status', 'padding': 3}}
        codex = {'hooks': {'Stop': [owner_hook]}, 'description': 'fixture'}
        self.put(self.claude, claude)
        self.put(self.codex, codex)
        _, output = self.configure(True)
        wrapped = json.loads(self.claude.read_bytes())
        self.assertEqual(wrapped['statusLine']['padding'], 3)
        self.assertIn('fixture-original-status', wrapped['statusLine']['command'])
        self.assertNotIn('fixture-original-status', output)
        self.assertEqual(wrapped['hooks']['PermissionRequest'][0], owner_hook)
        self.assertEqual(json.loads(next(self.claude.parent.glob('*.bak')).read_bytes()), claude)
        self.configure(False)
        self.assertEqual(json.loads(self.claude.read_bytes()), claude)
        self.assertEqual(json.loads(self.codex.read_bytes()), codex)

    def test_malformed_file_is_left_alone_and_prevents_partial_install(self):
        self.codex.parent.mkdir()
        self.codex.write_bytes(b'{ invalid fixture JSON')
        with self.assertRaisesRegex(ValueError, 'valid JSON object'):
            self.configure(True)
        self.assertFalse(self.claude.exists())
        self.assertEqual(self.codex.read_bytes(), b'{ invalid fixture JSON')

    def test_isolated_hook_command_stays_stable_on_reinstall(self):
        stop = dict(definitions(self.config, 'codex'))['Stop']['hooks'][0]
        owner = {'type': 'command', 'command': 'fixture-owner'}
        self.put(self.codex, {'hooks': {'Stop': [{'hooks': [owner]}]}})
        self.put(self.claude, {'statusLine': {'type': 'command', 'command': 'fixture-owner'}})
        self.assertEqual(self.configure(True)[0], 0)
        installed = self.codex.read_bytes()
        result = json.loads(installed)['hooks']['Stop']
        self.assertEqual(result[0]['hooks'], [owner])
        self.assertEqual(result[1]['hooks'], [stop])
        self.assertEqual(shlex.split(stop['command'])[:3], [sys.executable, '-I', SCRIPT])
        self.assertIn('already match', self.configure(True)[1])
        self.assertEqual(self.codex.read_bytes(), installed)
        self.configure(False)
        self.assertEqual(json.loads(self.codex.read_bytes()), {'hooks': {'Stop': [{'hooks': [owner]}]}})
        self.assertEqual(json.loads(self.claude.read_bytes())['statusLine']['command'], 'fixture-owner')


class HookHelperTests(unittest.TestCase):
    def test_missing_socket_invalid_and_oversized_input_never_returns_permission(self):
        fixture = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'missing.sock'
        argv = [sys.executable, '-I', SCRIPT, 'hook', 'claude', str(fixture)]
        for body in (b'{invalid', b'x' * (1024 * 1024 + 100), b'{"hook_event_name":"PermissionRequest"}'):
            result = subprocess.run(argv, input=body, capture_output=True, timeout=3, check=True)
            self.assertEqual(result.stdout, b'')
            self.assertEqual(result.stderr, b'')

    def test_status_wrapper_preserves_its_owners_standard_input(self):
        fixture = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'missing.sock'
        payload = b'{ "rate_limits": { "five_hour": { "used_percentage": 12, "resets_at": 500 } } }'
        result = subprocess.run([sys.executable, '-I', SCRIPT, 'hook', 'status', str(fixture), '--passthrough'],
                                input=payload, capture_output=True, timeout=3, check=True)
        self.assertEqual(result.stdout, payload)


FIXTURE_AGENT = r'''
import json
import os
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).parent
fixture = json.loads((root / 'fixture.json').read_text())
agent = Path(sys.argv[0]).name
if '--version' in sys.argv:
    print(f'{agent} fixture 1.0')
    raise SystemExit
if sys.argv[1:3] == ['-p', '/usage']:
    print(json.dumps({'is_error': False, 'result': 'Current session: 12% used resets Jan 1, 1pm (UTC)'}))
    raise SystemExit
if len(sys.argv) > 1 and sys.argv[1] == 'app-server':
    for line in sys.stdin:
        req = json.loads(line)
        if req['method'] == 'initialize':
            result = {}
        elif req['method'] == 'account/rateLimits/read':
            with (root / 'rpc-calls').open('a') as calls:
                calls.write('read\n')
            result = {'rateLimits': {'individualLimit': {'unit': 'usd', 'limit': '20',
                                                        'remainingPercent': 75, 'resetsAt': 2000}}}
        else:
            continue
        print(json.dumps({'id': req['id'], 'result': result}), flush=True)
    raise SystemExit

conversation = root / (agent + '-transcript.jsonl')
conversation.write_text('fixture')
common = {'session_id': 'fixture-' + agent, 'cwd': os.getcwd(), 'transcript_path': str(conversation)}

def hook(event, **extra):
    data = dict(common, hook_event_name=event, **extra)
    start = time.monotonic()
    result = subprocess.run([fixture['python'], '-I', fixture['script'], 'hook', agent, fixture['socket']],
                            input=json.dumps(data), capture_output=True, text=True,
                            timeout=12)
    return result.stdout, time.monotonic() - start

_, elapsed = hook('SessionStart', source='startup')
(root / (agent + '-elapsed')).write_text(str(elapsed))
response, _ = hook('PermissionRequest', tool_name='Bash', tool_input={'command': 'echo fixture'})
(root / (agent + '-result')).write_text(response)
sys.stdin.readline()
hook('SessionEnd', reason='other')
'''


@unittest.skipUnless(sys.platform == 'linux', 'Linux Unix-domain hook socket and real tmux with a dedicated socket')
class AgentIntegrationTests(CoreTest):
    def settings(self):
        config = Config(self.root / 'private', roots=(self.root,), claude=self.root / 'claude',
                        codex=self.root / 'codex')
        (self.root / 'fixture.json').write_text(json.dumps({
            'script': SCRIPT, 'python': sys.executable,
            'socket': str(config.data_dir / 'hooks.sock'),
        }), encoding='utf-8')
        for path in (config.claude, config.codex):
            path.write_text('#!/usr/bin/env -S python3 -I\n' + FIXTURE_AGENT, encoding='utf-8')
            path.chmod(0o700)
        return config

    def app_options(self):
        self.tmux = ('tmux', '-L', 'pitocore-agents-' + uuid4().hex, '-f', '/dev/null')
        return {'terminal': Terminal(Files(self.config), self.tmux)}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.addAsyncCleanup(run, *self.tmux, 'kill-server', timeout=5)
        self.core = self.client.server.app[CORE]
        self.device = await self.register()
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)

    async def start(self, agent, folder=None):
        return await self.request('POST', '/agents/start', 201, headers=self.headers,
                                  json={'agent': agent, 'folder': str(folder or self.root)})

    async def listen(self):
        ws = await self.client.ws_connect('/api/v1/events', headers=self.headers)
        self.addAsyncCleanup(ws.close)
        await eventually(lambda: self.core.events.listeners)
        return ws

    async def test_real_unix_socket_and_tmux_fake_claude_and_codex_answers(self):
        await self.listen()
        self.assertEqual((self.config.data_dir / 'hooks.sock').stat().st_mode & 0o777, 0o600)
        detected = await self.request('GET', '/agents/installed', headers=self.headers)
        self.assertTrue(all(data['installed'] and 'fixture' in data['version'] for data in detected.values()))
        for agent, decision in (('claude', 'allow'), ('codex', 'deny')):
            created = await self.start(agent)
            code, output = await run(*self.tmux, 'show-options', '-v', '-t', created['session'], 'mouse')
            self.assertEqual((code, output.strip()), (0, 'on'))
            queue = await eventually(lambda: self.core.agents.requests(), seconds=8)
            self.assertEqual((queue[0]['agent'], queue[0]['session']), (agent, 'fixture-' + agent))
            await self.request('POST', f"/agents/requests/{queue[0]['id']}", 204,
                               headers=self.headers, json={'decision': decision})
            result = self.root / (agent + '-result')
            await eventually(lambda: result.exists() and result.stat().st_size)
            self.assertEqual(json.loads(result.read_text())['hookSpecificOutput']['decision']['behavior'], decision)
            code, _ = await run(*self.tmux, 'send-keys', '-t', created['session'], 'Enter')
            self.assertEqual(code, 0)

    async def test_core_shutdown_releases_a_waiting_hook_without_permission(self):
        await self.listen()
        await self.start('claude')
        await eventually(lambda: self.core.agents.requests(), seconds=8)
        await asyncio.wait_for(self.client.server.close(), 5)
        result = self.root / 'claude-result'
        await eventually(result.exists, seconds=8)
        self.assertEqual(result.read_text(), '')

    async def test_usage_reads_local_claude_and_codex_fixtures(self):
        first = await self.request('GET', '/agents/usage', headers=self.headers)
        await asyncio.gather(*self.core.usage.tasks.values())
        first = await self.request('GET', '/agents/usage', headers=self.headers)
        self.assertEqual(first['claude']['windows']['five_hour']['used_percent'], 12)
        self.assertEqual(first['codex']['windows']['monthly'], {'used_percent': 25, 'resets_at': 2000})
        await self.request('GET', '/agents/usage', headers=self.headers)
        self.assertEqual((self.root / 'rpc-calls').read_text().splitlines(), ['read'])

    async def test_hook_without_listener_returns_to_native_prompt(self):
        await self.start('claude')
        result = self.root / 'claude-result'
        await eventually(result.exists, seconds=8)
        self.assertEqual(result.read_text(), '')
        self.assertEqual(self.core.agents.requests(), [])

    async def test_launch_hook_and_status_ignore_project_import_shadows(self):
        project = self.root / 'project'
        project.mkdir()
        package = project / 'pitocore'
        package.mkdir()
        marker = project / 'imported'
        trap = f'from pathlib import Path\nPath({str(marker)!r}).touch()\nraise RuntimeError("fixture shadow")\n'
        for path in (project / 'json.py', project / 'socket.py', package / '__init__.py', package / '__main__.py'):
            path.write_text(trap, encoding='utf-8')
        await self.listen()
        await self.start('claude', project)
        queue = await eventually(lambda: self.core.agents.requests(), seconds=8)
        self.assertEqual(queue[0]['folder'], str(project))
        await self.request('POST', f"/agents/requests/{queue[0]['id']}", 204,
                           headers=self.headers, json={'decision': 'allow'})
        result = self.root / 'claude-result'
        await eventually(lambda: result.exists() and result.stat().st_size)
        argv = shlex.split(command(self.config, 'status'))
        await asyncio.to_thread(subprocess.run, argv, cwd=project, check=True, timeout=3,
                                input=b'{"rate_limits":{"five_hour":{"used_percentage":12,"resets_at":123}}}')
        await eventually(lambda: self.core.usage.readings['claude']['windows'])
        self.assertFalse(marker.exists())

    async def test_cli_revoke_wakes_stream_and_releases_pending_hook(self):
        from aiohttp import WSMsgType

        ws = await self.listen()
        await self.start('claude')
        await eventually(lambda: self.core.agents.requests(), seconds=8)
        settings = self.root / 'config.toml'
        settings.write_text('data_dir = ' + json.dumps(str(self.config.data_dir)), encoding='utf-8')
        env = dict(os.environ, PITOCORE_CONFIG=str(settings))
        core = Path(__file__).resolve().parents[1]
        await asyncio.to_thread(subprocess.run, [sys.executable, '-m', 'pitocore', 'revoke', self.device],
                                cwd=core, env=env, capture_output=True, timeout=4, check=True)
        async with asyncio.timeout(3):
            while (message := await ws.receive()).type != WSMsgType.CLOSE:
                self.assertFalse(ws.closed)
        self.assertEqual(message.data, 4001)
        result = self.root / 'claude-result'
        await eventually(result.exists, seconds=3)
        self.assertEqual(result.read_text(), '')
