"""Installer integration tests. Every privileged or remote command is faked."""
import base64
import bz2
import hashlib
import json
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

SCRIPT = Path(__file__).resolve().parents[1] / 'deploy/linux/install.sh'
RELEASE_POINT = '3cbsKavBNjwmGSS34MCDmOEy6yUtC0kyRllJnanu1dDByzX3cGahfDgzskQetfp821hbS3UP0uuKgWeUQA6YWw=='
HOST = 'fixture.example.ts.net'

FAKE = r'''
import json, os, subprocess, sys
from pathlib import Path

name, *args = sys.argv[1:]
fixture = Path(os.environ['INSTALL_FIXTURE'])
home = Path(os.environ['HOME'])
unit = home / '.config/systemd/user/pitocore.service'
env = home / '.local/share/pitocore-venv'
python = os.environ['INSTALL_PYTHON']

def read(name, default=''):
    path = fixture / name
    return path.read_text() if path.exists() else default

def write(name, value=''):
    (fixture / name).write_text(value)

def clear(name):
    (fixture / name).unlink(missing_ok=True)

def launcher(path, name):
    path.write_text((fixture / 'launcher').read_text().replace('@NAME@', name))
    path.chmod(0o700)

def call(*args):
    with (fixture / 'calls').open('a') as log:
        log.write(json.dumps(args) + '\n')

if name.startswith('python3') or name == 'venv-python':
    if name != 'venv-python' and read('no-python'):
        sys.exit(1)
    if args == ['-I', '-c', 'import ensurepip, venv']:
        sys.exit(0)
    if args[:3] == ['-I', '-m', 'venv']:
        path = Path(args[3])
        (path / 'bin').mkdir(parents=True)
        launcher(path / 'bin/python', 'venv-python')
        launcher(path / 'bin/pitocore', 'pitocore')
    elif args[:3] == ['-I', '-m', 'pip']:
        call('pip', 'download' if 'download' in args else 'install', str('--no-index' in args))
        if '--no-index' in args:
            wheel = Path(args[-1].removesuffix('[core]'))
            (env / 'version').write_text(wheel.name.split('-')[1])
    elif args[:3] == ['-I', '-m', 'pitocore']:
        sys.exit((env / 'version').read_text() != args[-1])
    elif args[:3] == ['-I', '-', 'hello']:
        sys.exit(not (read('active') and read('fail-hello') != (env / 'version').read_text()))
    else:
        sys.exit(subprocess.run([python, *args], input=sys.stdin.buffer.read() if '-' in args else None).returncode)
elif name == 'id':
    print('12345' if args == ['-u'] else 'fixture')
elif name == 'uname':
    print(read('arch', 'x86_64'))
elif name == 'cat':
    if args == ['/etc/os-release']:
        print(read('os-release', 'ID=ubuntu\nVERSION_ID="22.04"\nPRETTY_NAME="Ubuntu fixture"'))
    else:
        for path in args:
            if path != '--':
                print(Path(path).read_text(), end='')
elif name == 'tmux':
    assert args == ['-V']
    print(read('tmux-version', 'tmux 3.2a'))
elif name == 'restic':
    assert args == ['version']
    print(read('restic-version', 'restic 0.17.0 compiled with go on linux/amd64'))
elif name == 'docker':
    sys.exit(1)
elif name == 'apt-cache':
    print('  Candidate: ' + read('candidate', '0.16.4-1'))
elif name == 'pacman' and args[0] == '-Si':
    print('Version         : ' + read('candidate', '0.18.1-1'))
elif name == 'dnf' and '-C' in args:
    print('restic.x86_64 ' + read('candidate', '0.18.1-1') + ' repo')
elif name == 'zypper' and '--no-refresh' in args:
    print('  | restic | package | ' + read('candidate', '0.16.4-1') + ' | x86_64 | repo')
elif name in ('apt-get', 'dnf', 'pacman', 'zypper', 'sudo'):
    call(name, *args)
    if name == 'sudo':
        sys.exit(subprocess.run(args).returncode)
    if 'install' in args or '-S' in args:
        clear('no-python')
        clear('tmux-version')
        if 'restic' in args:
            clear('restic-version')
elif name == 'loginctl':
    if args[0] == 'show-user':
        print(read('linger', 'no'))
    else:
        call(name, *args)
        write('linger', 'yes')
elif name == 'systemctl':
    operation = args[1]
    if operation == 'show':
        print(unit.as_posix() if unit.is_file() else '')
    elif operation == 'is-active':
        sys.exit(not read('active'))
    elif operation == 'is-enabled':
        sys.exit(not read('enabled'))
    elif operation != 'show-environment':
        call(name, *args)
        if operation in ('start', 'restart'):
            version = (env / 'version').read_text()
            if version == read('fail-start'):
                sys.exit(1)
            write('active', version)
        if operation == 'enable':
            write('enabled', 'yes')
        if operation == 'disable':
            clear('enabled')
        if operation == 'stop' or '--now' in args:
            clear('active')
elif name == 'tailscale':
    state = json.loads(read('serve', '{}'))
    if args[0] == 'status':
        print(json.dumps({'BackendState': read('backend', 'Running'), 'Self': {'DNSName': 'fixture.example.ts.net.'},
                          'CertDomains': ['fixture.example.ts.net']}))
    elif args[:2] == ['serve', 'status']:
        print(json.dumps(state))
    elif args == ['debug', 'prefs']:
        print(json.dumps({'OperatorUser': read('operator')}))
    elif args[0] == 'up':
        call(name, *args)
        write('backend', 'Running')
    elif args[0] == 'set':
        call(name, *args)
        write('operator', args[1].split('=')[1])
    else:
        call(name, *args)
        port = next(arg.split('=')[1] for arg in args if arg.startswith('--https='))
        endpoint = 'fixture.example.ts.net:' + port
        tcp, web = state.setdefault('TCP', {}), state.setdefault('Web', {})
        if args[-1] == 'off':
            del tcp[port], web[endpoint]
        else:
            assert port not in tcp
            tcp[port] = {'HTTPS': True}
            web[endpoint] = {'Handlers': {'/': {'Proxy': args[-1]}}}
        write('serve', json.dumps(state))
elif name == 'curl':
    url = args[-1]
    call(name, url)
    assert args[args.index('--proto') + 1] == args[args.index('--proto-redir') + 1] == '=https'
    path = Path(args[args.index('--output') + 1])
    source = Path(read('public', str(fixture / 'missing'))) / url.rsplit('/', 1)[1]
    if source.exists():
        path.write_bytes(source.read_bytes())
    print('200' if source.exists() else '404', end='')
elif name not in ('sleep', 'pitocore'):
    raise AssertionError(name)
'''


@unittest.skipUnless(sys.platform == 'linux', 'Linux Bash installer integration')
class LinuxInstallTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='pitocore installer ')))
        self.home, self.fixtures, self.bin = (self.root / name for name in ('home', 'fixtures', 'bin'))
        for folder in (self.home, self.fixtures, self.bin):
            folder.mkdir()
        fake = self.fixtures / 'fake.py'
        fake.write_text(FAKE, encoding='utf-8')
        launcher = f'#!/bin/bash\nexec {shlex.quote(sys.executable)} {shlex.quote(str(fake))} @NAME@ "$@"\n'
        (self.fixtures / 'launcher').write_text(launcher)
        for name in ('id', 'uname', 'cat', 'tmux', 'restic', 'docker', 'apt-cache', 'apt-get', 'dnf', 'pacman',
                     'zypper', 'sudo', 'loginctl', 'systemctl', 'tailscale', 'curl', 'sleep',
                     'python3', *(f'python3.{minor}' for minor in range(11, 17))):
            path = self.bin / name
            path.write_text(launcher.replace('@NAME@', name))
            path.chmod(0o700)
        self.environment = os.environ | {
            'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin', 'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8',
            'INSTALL_FIXTURE': str(self.fixtures), 'INSTALL_PYTHON': sys.executable,
        }
        self.config = self.home / '.config/pitocore/config.toml'
        self.share = self.home / '.local/share'
        self.venv = self.share / 'pitocore-venv'
        self.unit = self.home / '.config/systemd/user/pitocore.service'
        self.data = self.share / 'pitocore'
        self.ledger = self.share / '.pitocore-linux'
        self.key = ec.generate_private_key(ec.SECP256R1())
        point = self.key.public_key().public_numbers()
        public = base64.b64encode(point.x.to_bytes(32, 'big') + point.y.to_bytes(32, 'big')).decode()
        self.script = SCRIPT.read_text(encoding='utf-8').replace(RELEASE_POINT, public)
        self.release = self.make_release('0.4.0')

    def make_release(self, version):
        folder = self.root / version
        folder.mkdir()
        wheel = folder / f'pitocore-{version}-py3-none-any.whl'
        wheel.write_bytes(b'synthetic wheel')
        manifest = json.dumps({'version': version, 'notes': '', 'files': {'core': {
            'name': wheel.name, 'size': wheel.stat().st_size,
            'sha256': hashlib.sha256(wheel.read_bytes()).hexdigest(),
        }}}).encode()
        (folder / 'release.json').write_bytes(manifest)
        values = decode_dss_signature(self.key.sign(manifest, ec.ECDSA(hashes.SHA256())))
        (folder / 'release.sig').write_bytes(b''.join(n.to_bytes(32, 'big') for n in values))
        return folder

    def run_install(self, *arguments, script=None, terminal=None, code=0):
        kwargs = {'start_new_session': True}
        if terminal is not None:
            import fcntl
            import termios

            def controlling_terminal():
                os.setsid()
                fcntl.ioctl(terminal, termios.TIOCSCTTY, 0)

            kwargs = {'preexec_fn': controlling_terminal, 'pass_fds': (terminal,)}
        result = subprocess.run(['bash', '-s', '--', *map(str, arguments)], env=self.environment,
                                input=self.script if script is None else script,
                                capture_output=True, encoding='utf-8', timeout=45, **kwargs)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def install(self, folder=None, **options):
        return self.run_install('--yes', '--no-pair', '--from', folder or self.release, **options)

    def history(self):
        path = self.fixtures / 'calls'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def setting(self):
        return tomllib.loads(self.config.read_text())

    def fake_value(self, key, value):
        (self.fixtures / key).write_text(value)

    def foreign_route(self):
        foreign = {'TCP': {'8445': {'HTTPS': True}}, 'Web': {
            f'{HOST}:8445': {'Handlers': {'/': {'Proxy': 'http://localhost:9000'}}},
        }}
        self.fake_value('serve', json.dumps(foreign))
        return foreign

    def test_dry_run_prints_package_plan_for_each_family_without_mutating_home(self):
        self.fake_value('no-python', 'yes')
        self.fake_value('tmux-version', 'tmux 3.1')
        self.fake_value('restic-version', 'restic 0.16.0')
        families = (
            ('ubuntu', '22.04', 'apt: python3.11 python3.11-venv tmux docker.io'),
            ('rhel', '9', 'dnf: python3.12 tmux restic moby-engine'),
            ('arch', '', 'pacman: python tmux restic docker'),
            ('opensuse-leap', '15.6', 'zypper: python311 python311-pip tmux docker'),
        )
        for name, version, package_line in families:
            with self.subTest(family=name):
                self.fake_value('os-release', f'ID={name}\nVERSION_ID="{version}"\nPRETTY_NAME="{name} fixture"')
                self.assertIn(package_line, self.run_install('--dry-run', '--with-docker'))
                self.assertEqual(list(self.home.iterdir()), [])
                self.assertEqual(self.history(), [])

    def test_second_run_skips_installs_and_repairs_missing_serve_entry(self):
        self.install()
        config = self.config.read_bytes()
        history = self.history()
        self.install()
        self.assertEqual(self.history(), history)
        self.fake_value('serve', '{}')
        self.install()
        self.assertEqual(self.config.read_bytes(), config)
        self.assertEqual(self.history()[len(history):], [
            ['tailscale', 'serve', '--bg', '--https=8445', f"http://127.0.0.1:{self.setting()['port']}"],
        ])

    def test_refuses_wrong_signature_and_wrong_wheel_before_install(self):
        signature = self.release / 'release.sig'
        original = signature.read_bytes()
        signature.write_bytes(bytes(64))
        self.assertIn('signature', self.install(code=1))
        signature.write_bytes(original)
        (next(self.release.glob('*.whl'))).write_bytes(b'X' * len(b'synthetic wheel'))
        self.assertIn('SHA-256', self.install(code=1))
        self.assertFalse(self.venv.exists())
        self.assertFalse(self.config.exists())
        self.assertFalse(any(call[:2] == ['pip', 'download'] for call in self.history()))

    def test_public_source_and_unpublished_release(self):
        self.assertIn('No public release', self.run_install('--yes', '--no-pair'))
        self.assertFalse(self.venv.exists())
        self.fake_value('public', str(self.release))
        self.run_install('--yes', '--no-pair')
        self.assertTrue(self.venv.is_dir())
        downloads = [call[-1] for call in self.history() if call[0] == 'curl']
        self.assertIn('https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/release.sig', downloads)
        self.assertIn('https://github.com/PitoPotato/PitoCORE-app/releases/download/v0.4.0/' +
                      'pitocore-0.4.0-py3-none-any.whl', downloads)

    def test_arm64_restic_is_pinned_and_private(self):
        self.fake_value('arch', 'aarch64')
        self.fake_value('restic-version', 'restic 0.16.0')
        self.fake_value('public', str(self.release))
        asset = self.release / 'restic_0.18.1_linux_arm64.bz2'
        payload = b'synthetic restic'
        asset.write_bytes(bz2.compress(payload))
        self.assertIn('Restic download or SHA-256 verification failed', self.install(code=1))
        arm_digest = '87f53fddde38764095e9c058a3b31834052c37e5826d2acf34e18923c006bd45'
        self.script = self.script.replace(arm_digest, hashlib.sha256(asset.read_bytes()).hexdigest())
        self.install()
        restic = self.share / 'pitocore-tools/restic'
        self.assertEqual(restic.read_bytes(), payload)
        self.assertEqual(restic.stat().st_mode & 0o777, 0o700)
        self.assertIn('PATH=%h/.local/share/pitocore-tools:', (self.unit.parent / 'pitocore.service.d/restic.conf').read_text())
        self.assertNotIn('restic', self.setting())

    def test_existing_install_adds_url_ahead_of_tables_and_retains_data(self):
        self.install(self.make_release('0.3.0'))
        self.config.write_text('port = 8811\n\n[[docker]]\nname = "old"\nhost = "unix:///old.sock"\n')
        old = self.config.read_bytes()
        self.data.mkdir()
        (self.data / 'paired').write_bytes(b'existing state')
        self.foreign_route()
        for entry in self.ledger.iterdir():
            entry.unlink()
        self.install()
        self.assertEqual(self.setting()['port'], 8811)
        self.assertEqual(self.setting()['docker'][0]['name'], 'old')
        self.assertEqual(next(self.config.parent.glob('config.toml.*.bak')).read_bytes(), old)
        self.assertEqual((self.data / 'paired').read_bytes(), b'existing state')
        self.assertEqual((self.venv / 'version').read_text(), '0.4.0')
        self.assertFalse((self.ledger / 'unit').exists())

    def test_failed_start_and_failed_hello_restore_previous_environment(self):
        self.install(self.make_release('0.3.0'))
        original = self.config.read_bytes()
        for failure in ('fail-start', 'fail-hello'):
            with self.subTest(failure=failure):
                self.fake_value(failure, '0.4.0')
                self.assertIn('previous Python environment was restored', self.install(code=1))
                (self.fixtures / failure).unlink()
                self.assertEqual((self.venv / 'version').read_text(), '0.3.0')
                self.assertEqual((self.fixtures / 'active').read_text(), '0.3.0')
                self.assertEqual(self.config.read_bytes(), original)

    def test_busy_ports_and_foreign_routes_survive_install_and_uninstall(self):
        foreign = self.foreign_route()
        with socket.socket() as busy:
            try:
                busy.bind(('127.0.0.1', 8765))
                busy.listen()
            except OSError:
                pass  # A process already holds the port.
            self.install()
        self.assertGreater(self.setting()['port'], 8765)
        self.assertTrue(self.setting()['public_url'].endswith(':8446'))
        self.data.mkdir()
        self.run_install('uninstall', '--yes')
        self.assertFalse(self.venv.exists())
        self.assertFalse(self.unit.exists())
        self.assertTrue(self.config.exists())
        self.assertTrue(self.data.exists())
        self.assertEqual(json.loads((self.fixtures / 'serve').read_text()), foreign)

    def test_uninstall_keeps_a_route_modified_by_someone_else(self):
        self.install()
        serve = json.loads((self.fixtures / 'serve').read_text())
        serve['Web'][f'{HOST}:8445']['Handlers']['/other'] = {'Proxy': 'http://localhost:9000'}
        self.fake_value('serve', json.dumps(serve))
        self.run_install('uninstall')
        self.assertEqual(json.loads((self.fixtures / 'serve').read_text()), serve)

    def test_delete_data_requires_the_word_at_a_terminal(self):
        import pty

        self.install()
        self.data.mkdir()
        self.run_install('uninstall', '--delete-data', '--yes', code=1)
        self.assertTrue(self.venv.exists())
        master, terminal = pty.openpty()
        try:
            os.write(master, b'DELETE\n')
            self.run_install('uninstall', '--delete-data', terminal=terminal)
        finally:
            os.close(master)
            os.close(terminal)
        self.assertFalse(self.config.exists())
        self.assertFalse(self.data.exists())

    def test_cut_pipe_runs_no_partial_install(self):
        incomplete = self.script.rsplit('if true;', 1)[0] + 'if true; then pitocore_install'
        self.run_install('--yes', script=incomplete, code=2)
        self.assertFalse(list(self.home.iterdir()))
        self.assertFalse(self.history())
