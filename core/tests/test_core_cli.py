import contextlib
import io
import json
import os
import tempfile
import time
import tomllib
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.parse import parse_qsl, urlsplit

import segno
from cryptography.hazmat.primitives.asymmetric import ec

from pitocore.__main__ import check, main, pair, pair_app
from pitocore.auth import Auth, check_code, digest
from pitocore.config import Config
from pitocore.state import State
from test_core_auth import key_text, signature


class CommandTests(unittest.IsolatedAsyncioTestCase):
    async def test_drives_outside_windows_fails_before_loading_settings(self):
        with (patch('sys.platform', 'linux'), patch.object(Config, 'load') as load,
              contextlib.redirect_stderr(io.StringIO()) as error):
            self.assertEqual(main(['drives', '--app']), 1)
        load.assert_not_called()
        self.assertIn('requires Windows', error.getvalue())
    async def test_check_uses_fakes_and_reports_sources(self):
        config = Config.parse({'docker': [{'name': 'local', 'host': 'unix:///fake/socket'}]})

        async def runner(*args, **options):
            self.assertIn(args[0], ('docker', 'systemctl', 'systemd-run', 'tmux'))
            return (1, 'synthetic failure') if args[0] == 'docker' else (0, '')

        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.assertEqual(await check(config, runner), 1)
        self.assertEqual(output.getvalue().splitlines(), [
            'Settings: ok', 'Docker local: unavailable', 'systemd --user: ok', 'tmux: ok',
        ])

    async def test_cli_pair_accepts_only_after_confirmation_and_revoke(self):
        root = self.enterContext(tempfile.TemporaryDirectory())
        config = Config(Path(root) / 'data', public_url='https://host.example.invalid:8445')
        state = State(config.data_dir)
        self.addCleanup(state.close)
        secret = 'synthetic-cli-pairing-secret'
        keys = [ec.generate_private_key(ec.SECP256R1()) for _ in range(2)]
        hashed = digest(secret)
        shown = io.StringIO()

        def claim(_):
            code = Auth(state).pair(secret, 'Fixture', *[key_text(k) for k in keys],
                                    *[signature(k, 'pair', state.machine_id, hashed) for k in keys])
            self.assertEqual(code, check_code(secret, *[key_text(k) for k in keys]))

        def approve(prompt):
            self.assertEqual(state.devices(), [])
            self.assertIn('Type yes', prompt)
            return 'yes'

        with (contextlib.redirect_stdout(shown), patch('sys.stdin.isatty', return_value=True),
              patch.object(shown, 'isatty', return_value=True), patch('secrets.token_urlsafe', return_value=secret),
              patch('segno.make_qr', wraps=segno.make_qr) as qr,
              patch('builtins.input', side_effect=approve), patch('time.sleep', side_effect=claim)):
            self.assertEqual(pair(config, state, ('view',)), 0)
        device = state.devices()[0]
        self.assertEqual(device['permissions'], ['view'])
        link = next(line for line in shown.getvalue().splitlines() if line.startswith('pitocore://pair?'))
        qr.assert_called_once_with(link)
        self.assertIn('█', shown.getvalue())
        settings = Path(root) / 'config.toml'
        settings.write_text(f'data_dir = "{config.data_dir.as_posix()}"\n', encoding='utf-8')
        with patch.dict(os.environ, {'PITOCORE_CONFIG': str(settings)}), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(main(['devices']), 0)
            changed = []
            state.on_revoke = lambda: changed.append(True)
            self.assertEqual(main(['allow', device['id'], 'agents,files']), 0)
            self.assertEqual(state.devices()[0]['permissions'], ['view', 'files', 'agents'])
            with contextlib.redirect_stdout(io.StringIO()) as listed:
                self.assertEqual(main(['devices', '--app']), 0)
            self.assertEqual(json.loads(listed.getvalue()), [
                {'id': device['id'], 'name': 'Fixture', 'permissions': ['view', 'files', 'agents']}])
            self.assertEqual(main(['allow', device['id']]), 0)
            self.assertEqual(state.devices()[0]['permissions'], ['view'])
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(main(['allow', 'unknown', 'files']), 1)
                with self.assertRaises(SystemExit):
                    main(['allow', device['id'], 'root'])
            self.assertEqual(state.devices()[0]['permissions'], ['view'])
            self.assertEqual(main(['revoke', device['id']]), 0)
        self.assertEqual(state.devices(), [])
        for key in keys:
            self.assertIsNotNone(state.one('SELECT 1 FROM revoked_keys WHERE key=?', key_text(key)))

    def app_pairing(self, answers, during=None, claim=True):
        """Runs `pair --app` with a pipe on each side; answers are given once the code is shown."""
        root = self.enterContext(tempfile.TemporaryDirectory())
        config = Config(Path(root) / 'data', public_url='https://host.example.invalid:8445')
        state = State(config.data_dir)
        self.addCleanup(state.close)
        incoming, reply = os.pipe()
        source, writer = os.fdopen(incoming, encoding='utf-8'), os.fdopen(reply, 'w', encoding='utf-8')
        self.addCleanup(source.close)
        self.addCleanup(writer.close)
        messages, test = [], self
        keys = [key_text(ec.generate_private_key(ec.SECP256R1())) for _ in range(2)]

        class Sink:
            def write(self, text):
                if not text.strip():
                    return
                message = json.loads(text)
                messages.append(message)
                if 'link' in message:
                    if during:
                        during(state, writer)
                    if claim:
                        hashed = digest(dict(parse_qsl(urlsplit(message['link']).query))['secret'])
                        test.assertTrue(state.claim_pairing(hashed, 'Fixture', *keys, '123456'))
                if 'code' in message:
                    test.assertEqual(state.devices(), [])
                    if answers is None:
                        writer.close()
                    else:
                        writer.write(answers)
                        writer.flush()

            def flush(self):
                pass

        with patch('pitocore.doctor.local_hello', return_value=True):
            result = pair_app(config, state, ('view', 'files'), source, Sink())
        return result, messages, state

    async def test_app_pairing_needs_a_yes_after_the_code(self):
        result, messages, state = self.app_pairing('yes\n')
        self.assertEqual((result, messages[1:]), (0, [{'name': 'Fixture', 'code': '123456'}, {'paired': True}]))
        self.assertEqual(len(messages[0]['qr']), len(messages[0]['qr'][0]))
        self.assertEqual(state.devices()[0]['permissions'], ['view', 'files'])
        for answers in ('no\n', None):
            result, messages, state = self.app_pairing(answers)
            self.assertEqual((result, state.devices(), len(messages)), (1, [], 2))

    async def test_app_pairing_ignores_an_early_yes_and_ends_with_the_app(self):
        def early(state, writer):
            writer.write('yes\n')
            writer.flush()
            time.sleep(0.1)

        result, _, state = self.app_pairing('no\n', early)
        self.assertEqual((result, state.devices()), (1, []))
        result, messages, state = self.app_pairing(None, lambda state, writer: writer.close(), claim=False)
        self.assertEqual((result, len(messages), state.devices()), (1, 1, []))

    async def test_app_pairing_says_why_it_cannot_start(self):
        state = Mock()
        for config, hello, problem in ((Config(Path('unused')), True, 'no_address'),
                                       (Config(Path('unused'), public_url='https://host.example.invalid'), False, 'stopped')):
            sink = io.StringIO()
            with patch('pitocore.doctor.local_hello', return_value=hello):
                self.assertEqual(pair_app(config, state, ('view',), io.StringIO(), sink), 1)
            self.assertEqual(json.loads(sink.getvalue()), {'problem': problem})
        state.open_pairing.assert_not_called()

    async def test_empty_settings_and_listen_override(self):
        with tempfile.TemporaryDirectory() as root:
            settings = Path(root) / 'empty.toml'
            settings.touch()
            self.assertEqual(Config.load(settings).port, 8765)
        with self.assertRaisesRegex(ValueError, 'Unknown settings'):
            Config.parse({'host': 'fixture'})

    async def test_check_warns_when_tmux_cannot_get_a_scope(self):
        async def runner(*args, **options):
            return (1, 'fixture failure') if args[0] == 'systemd-run' else (0, '')

        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.assertEqual(await check(Config(Path('unused')), runner), 0)
        self.assertIn('Warning: tmux sessions may end when PitoCORE stops', output.getvalue())

    async def test_pair_requires_public_origin_before_opening_pairing(self):
        state = Mock()
        with patch('sys.stdin.isatty', return_value=True), patch('sys.stdout.isatty', return_value=True):
            with self.assertRaisesRegex(ValueError, 'Set public_url'):
                pair(Config(Path('unused')), state, ('view',))
        state.open_pairing.assert_not_called()

    def test_guide_checks_port_ownership_and_unit_uses_default_umask(self):
        core = Path(__file__).resolve().parents[1]
        guide = (core.parent / 'docs/core-setup.md').read_text(encoding='utf-8')
        self.assertLess(guide.index('tailscale serve status'), guide.index('tailscale serve --bg --https=8445'))
        self.assertIn('tailscale serve --https=8445 off', guide)
        self.assertNotIn('8443', guide)
        self.assertNotIn('UMask=', (core / 'deploy/pitocore.service').read_text(encoding='utf-8'))
        dependencies = tomllib.loads((core / 'pyproject.toml').read_text(encoding='utf-8'))
        self.assertTrue(any(d.startswith('segno') for d in dependencies['project']['optional-dependencies']['core']))
