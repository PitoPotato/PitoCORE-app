import io
import json
import sqlite3
import tempfile
import unittest
from contextlib import closing, redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.error import HTTPError

from pitocore.__main__ import main
from pitocore.doctor import HTTPSRedirects, paired, serve_matches, source_status


class DoctorTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.config = self.folder / 'config.toml'
        self.data = self.folder / 'state'
        self.host = 'synthetic.example.invalid'
        self.origin = f'https://{self.host}:8445'
        self.email = 'synthetic@example.invalid'
        self.config.write_text(
            f'data_dir = "{self.data.as_posix()}"\npublic_url = "{self.origin}"\ntailscale_user = "{self.email}"\n'
            '[[docker]]\nname = "private-fixture"\nhost = "unix:///private-fixture.sock"\n', encoding='utf-8')
        self.serve = {
            'TCP': {'8445': {'HTTPS': True}},
            'Web': {f'{self.host}:8445': {'Handlers': {'/': {'Proxy': 'http://127.0.0.1:8765'}}}},
        }

    def command(self, *args):
        if args == ('tailscale', 'status', '--json'):
            return json.dumps({'BackendState': 'Running', 'Self': {'DNSName': self.host}})
        if args == ('tailscale', 'serve', 'status', '--json'):
            return json.dumps(self.serve)
        return {'systemctl': '', 'loginctl': 'yes', 'timedatectl': 'yes', 'w32tm': 'time status',
                'tmux': 'tmux 3.2a', 'restic': 'restic 0.18.1 compiled on linux', 'docker': '27.0'}[args[0]]

    def run_doctor(self, platform, *args, hello=True):
        output = io.StringIO()
        with (patch.dict('os.environ', {'PITOCORE_CONFIG': str(self.config), 'APPDATA': str(self.folder),
                                       'LOCALAPPDATA': str(self.folder)}),
              patch('pitocore.doctor.sys.platform', platform),
              patch('pitocore.doctor.os.getuid', return_value=12345, create=True),
              patch('pitocore.doctor.command', side_effect=self.command) as command,
              patch('pitocore.doctor.shutil.which', return_value='tailscale'),
              patch('pitocore.doctor.local_hello', return_value=hello),
              patch('pitocore.doctor.certificate', return_value=True),
              patch('pitocore.doctor.source_status', return_value='ok'), redirect_stdout(output)):
            result = main(['doctor', *args])
        report = output.getvalue()
        for private in (self.host, self.email, 'private-fixture', '127.0.0.1'):
            self.assertNotIn(private, report)
        return result, report, [call.args[0] for call in command.call_args_list]

    def test_linux_report_and_localized_problem_never_initialize_state(self):
        code, report, commands = self.run_doctor('linux')
        self.assertEqual(code, 0, report)
        self.assertIn('tmux 3.2+: ok', report)
        self.assertIn('Paired devices: warning', report)
        self.assertIn('Docker sources: ok', report)
        self.assertIn('loginctl', commands)
        code, report, _ = self.run_doctor('linux', '--lang', 'vi', hello=False)
        self.assertEqual(code, 1, report)
        self.assertIn('Core phản hồi qua loopback: có lỗi', report)
        self.assertIn('systemctl --user restart pitocore.service', report)
        self.assertFalse(self.data.exists())

    def test_windows_report_checks_local_core_and_skips_linux_commands(self):
        code, report, commands = self.run_doctor('win32')
        self.assertEqual(code, 0, report)
        self.assertIn('Core answers on loopback: ok', report)
        self.assertIn('Clock synchronization: ok', report)
        self.assertEqual(commands, ['tailscale', 'tailscale', 'w32tm'])

    def test_invalid_settings_redact_validator_output(self):
        self.config.write_text(f'"{self.email}" = "invalid"\n')
        code, report, _ = self.run_doctor('win32')
        self.assertEqual(code, 1)
        self.assertIn('Settings: problem', report)

    def test_serve_uses_configured_host_port_and_root(self):
        self.assertTrue(serve_matches(self.origin, 8765, self.serve))
        self.assertFalse(serve_matches(self.origin, 8766, self.serve))
        self.assertFalse(serve_matches(self.origin.replace('8445', '8446'), 8765, self.serve))

    def test_paired_count_does_not_create_database_or_sidecars(self):
        self.data.mkdir()
        self.assertEqual(paired(self.data), 'warning')
        self.assertEqual(list(self.data.iterdir()), [])
        database = self.data / 'pitocore.db'
        with closing(sqlite3.connect(database)) as connection:
            connection.execute('CREATE TABLE devices (id)')
            connection.execute('INSERT INTO devices VALUES (1)')
            connection.commit()
        old = database.read_bytes()
        self.assertEqual(paired(self.data), 'ok')
        self.assertEqual(list(self.data.iterdir()), [database])
        self.assertEqual(database.read_bytes(), old)

    def test_unpublished_source_is_ok_and_http_redirect_is_blocked(self):
        with patch('pitocore.doctor.build_opener') as opener:
            opener.return_value.open.side_effect = HTTPError(self.origin, 404, '', {}, io.BytesIO())
            self.assertEqual(source_status(self.origin), 'ok')
        with self.assertRaises(OSError):
            HTTPSRedirects().redirect_request(Mock(), None, 302, '', {}, 'http://synthetic.invalid')
