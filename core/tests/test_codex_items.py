import unittest

from pitocore.codex_items import TEXT, decision, item, request, turn
from pitocore.errors import ApiError


class Items(unittest.TestCase):
    def test_only_reasoning_summary_and_command_tail(self):
        row = item(dict(type='reasoning', content=['private'], summary=['brief']))
        self.assertEqual(row['text'], 'brief')
        self.assertNotIn('private', str(row))
        row = item(dict(type='commandExecution', aggregatedOutput='x' * TEXT + 'last'))
        self.assertTrue(row['cut'])
        self.assertTrue(row['output'].endswith('last'))
        self.assertEqual(turn({'items': [{'type': 'futureType'}]})['items'][0]['kind'], 'other')

    def test_failed_turn_has_a_message(self):
        self.assertEqual(turn({'items': [], 'error': {'message': 'm' * 900}})['error'], 'm' * 500)
        for error in (None, 'text', {}, {'message': 5}):
            self.assertIsNone(turn({'items': [], 'error': error})['error'])

    def test_decisions(self):
        command = request('command', {'command': 'test'}, None)
        for choice, expected in [('allow', 'accept'), ('allow_session', 'acceptForSession'), ('deny', 'decline')]:
            self.assertEqual(decision(command, choice, None), {'decision': expected})
        grants = {'fileSystem': {'write': ['example']}, 'network': {'enabled': True}}
        permissions = request('permissions', {'permissions': grants}, None)
        self.assertEqual(decision(permissions, 'allow', None), dict(permissions=grants, scope='turn'))
        self.assertEqual(decision(permissions, 'deny', None), dict(permissions={}, scope='turn'))
        question = request('question', dict(questions=[dict(id='test', question='Which?')]), None)
        self.assertEqual(decision(question, 'allow', {'test': 'one'}), {'answers': {'test': {'answers': ['one']}}})
        with self.assertRaises(ApiError):
            decision(question, 'allow', {})
        for row in (permissions, question, request('command', dict(command='x', availableDecisions=['accept']), None)):
            with self.assertRaises(ApiError):
                decision(row, 'allow_session', None)

    def test_complete_file_changes_and_deny_only(self):
        files = item(dict(type='fileChange', changes=[dict(path='a', kind={'type': 'add'}, diff='+line')]))
        change = request('files', {}, files)
        self.assertIn('+line', change['detail'])
        self.assertEqual(decision(change, 'allow_session', None), {'decision': 'acceptForSession'})
        for row in (request('command', {}, None), request('command', {'command': 'x' * TEXT}, None),
                    request('command', {'command': 'x', 'kind': 'stdin'}, None),
                    request('files', {}, None), request('files', {}, files | {'cut': True})):
            for choice in ('allow', 'allow_session'):
                with self.assertRaises(ApiError):
                    decision(row, choice, None)
            self.assertEqual(decision(row, 'deny', None), {'decision': 'decline'})
