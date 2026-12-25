import json
import logging
import time
from pathlib import Path
from unittest import TestCase
from unittest.mock import patch

from pitocore.diagnostics import Warnings
from pitocore.redact import redact
from test_core_auth import CoreTest


class RedactionTests(TestCase):
    def test_shared(self):
        for case in json.loads(Path(__file__).with_name('redaction.json').read_text()):
            result = redact(case[0])
            for forbidden in case[1]:
                self.assertNotIn(forbidden, result)
            for required in case[2] if len(case) > 2 else []:
                self.assertIn(required, result)
            self.assertEqual(redact(result), result)

    def test_speed_and_local_identity(self):
        with patch('socket.gethostname', return_value='fixture'), patch('getpass.getuser', return_value='example'):
            self.assertEqual(redact('fixture example fixture'), '<host-1> <user-1> <host-1>')
        start = time.perf_counter()
        self.assertLess(len(redact('A' * 1048576)), 32)
        self.assertLess(time.perf_counter() - start, 0.8)

    def test_bounded(self):
        memory = Warnings()
        for n in range(201):
            memory.emit(logging.LogRecord('pitocore', logging.ERROR, 'module.py', n, 'token=fixture', (), None))
        self.assertEqual(len(memory.lines), 200)
        self.assertNotIn('fixture', str(memory.lines))


class DiagnosticsTests(CoreTest):
    async def test_control_and_unlock(self):
        device = await self.register(('view', 'control'))
        auth = await self.sign_in(device)
        with patch('pitocore.diagnostics.doctor', side_effect=lambda results: results.update(Python='ok')) as check:
            await self.request('GET', '/diagnostics', 403, headers=auth)
            check.assert_not_called()
            await self.unlock(device, auth)
            result = await self.request('GET', '/diagnostics', headers=auth)
        self.assertEqual(result['doctor'], {'Python': 'ok'})
        self.assertNotIn('machine_id', result)
