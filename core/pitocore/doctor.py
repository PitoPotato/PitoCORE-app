"""Read-only checks for the account that runs Core."""
import http.client
import json
import os
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
from contextlib import closing
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

from . import API_VERSION
from .config import SELF, UPDATE_SOURCE as SOURCE, Config, windows_app_data

INSTALL = f'curl -fsSL {SOURCE}/latest/download/install.sh | bash'


def command(*args):
    try:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, timeout=5)
        if result.returncode == 0:
            return result.stdout.decode('utf-8', errors='replace').strip()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None


def tailscale_json(*args):
    try:
        value = json.loads(command('tailscale', *args) or '')
        return value if isinstance(value, dict) else {}
    except (ValueError, RecursionError):
        return {}


class HTTPSRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urlsplit(newurl)
        if parsed.scheme != 'https' or parsed.username is not None:
            raise OSError('Unsafe update redirect')
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class NoRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def source_status(source):
    try:
        request = Request(source.rstrip('/') + '/latest/download/release.json', headers={'User-Agent': 'PitoCORE'})
        with build_opener(ProxyHandler({}), HTTPSRedirects()).open(request, timeout=5):
            return 'ok'
    except HTTPError as error:
        with error:
            return 'ok' if error.code == 404 else 'problem'
    except (OSError, ValueError, http.client.HTTPException):
        return 'problem'


def local_hello(config):
    try:
        opener = build_opener(ProxyHandler({}), NoRedirects())
        with opener.open(f'http://127.0.0.1:{config.port}/api/v1/hello', timeout=3) as reply:
            body = json.loads(reply.read(4096))
            return isinstance(body, dict) and body.get('api') == API_VERSION and bool(body.get('machine_id'))
    except HTTPError as error:
        try:
            with error:
                return (bool(config.tailscale_user) and error.code == 403
                        and json.loads(error.read(4096))['error']['code'] == 'identity_required')
        except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException):
            return False
    except (OSError, ValueError, http.client.HTTPException):
        return False


def certificate(origin):
    endpoint = urlsplit(origin)
    try:
        with closing(http.client.HTTPSConnection(endpoint.hostname, endpoint.port, timeout=5)) as connection:
            connection.connect()
        return True
    except (OSError, http.client.HTTPException):
        return False


def serve_matches(origin, port, serve):
    endpoint = urlsplit(origin)
    number = endpoint.port or 443
    try:
        tcp = serve['TCP'][str(number)]
        proxy = serve['Web'][f'{endpoint.hostname}:{number}']['Handlers']['/']['Proxy']
        return tcp.get('HTTPS') is True and proxy in (f'http://127.0.0.1:{port}', f'http://localhost:{port}')
    except (KeyError, TypeError, AttributeError):
        return False


def paired(data):
    path = data / 'pitocore.db'
    if path.is_symlink() or not path.is_file():
        return 'warning'
    try:
        # Immutable mode prevents SQLite from creating sidecars or taking read locks.
        with closing(sqlite3.connect(path.absolute().as_uri() + '?mode=ro&immutable=1', uri=True)) as db:
            return 'ok' if db.execute('SELECT EXISTS (SELECT 1 FROM devices)').fetchone()[0] else 'warning'
    except (OSError, sqlite3.Error):
        return 'warning'


def private_data(data):
    checks = [(data, 0o700, stat.S_ISDIR)]
    checks.extend((data / (name + suffix), 0o600, stat.S_ISREG)
                  for name in ('pitocore.db', 'history.db') for suffix in ('', '-wal', '-shm', '-journal'))
    for path, mode, kind in checks:
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        except OSError:
            return False
        if not kind(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != mode:
            return False
    return True


def disk_status(data):
    try:
        existing = next(path for path in (data, *data.parents) if path.exists())
        free = shutil.disk_usage(existing).free
        return 'ok' if free >= 1024**3 else 'warning'
    except (OSError, StopIteration):
        return 'warning'


def version_ok(args, pattern, minimum):
    match = re.fullmatch(pattern, command(*args) or '')
    return bool(match and tuple(int(part or 0) for part in match.groups()) >= minimum)


def doctor(lang='en', *, results=None):
    linux = sys.platform == 'linux'
    vi = lang == 'vi'
    failed = False

    def report(en, vietnamese, status, fix=''):
        nonlocal failed
        failed |= status == 'problem'
        if results is not None:
            results[en] = status
            return
        display = {'ok': 'đạt', 'warning': 'cảnh báo', 'problem': 'có lỗi'}[status] if vi else status
        print(f'{vietnamese if vi else en}: {display}')
        if status == 'problem' or status == 'warning' and fix:
            print(f'  {fix}')

    def check(en, vietnamese, ok, fix):
        report(en, vietnamese, 'ok' if ok else 'problem', fix)

    check('Python', 'Python', sys.version_info >= (3, 11), INSTALL if linux else 'winget install Python.Python.3.12')
    if linux:
        editor = '${EDITOR:-nano} "${PITOCORE_CONFIG:-$HOME/.config/pitocore/config.toml}"'
        restart = f'systemctl --user restart {SELF}'
    else:
        editor = 'notepad.exe "$(if ($env:PITOCORE_CONFIG) {$env:PITOCORE_CONFIG} else {"$env:APPDATA/PitoCORE/core/config.toml"})"'
        restart = 'Get-ScheduledTask -TaskName "PitoCORE*" | Start-ScheduledTask'
    config = None
    path = None
    try:
        default = Path.home() / '.config/pitocore/config.toml' if linux else windows_app_data('APPDATA') / 'config.toml'
        path = Path(os.environ.get('PITOCORE_CONFIG', default))
        if path.is_file():
            config = Config.load(path)
    except (OSError, ValueError, RuntimeError):
        pass
    check('Settings', 'Cấu hình', config is not None, INSTALL if linux and path and not path.is_file() else editor)
    if config and linux:
        # Resolve the configured directory locally without including its name in the report.
        fix = ('~/.local/share/pitocore-venv/bin/python -c \'from pitocore.config import Config; '
               'Config.load().data_dir.chmod(0o700)\' && ' + restart)
        check('Private data modes', 'Quyền thư mục dữ liệu', private_data(config.data_dir), fix)
    if linux:
        for action, en, vn, fix in [
            ('is-active', 'User service active', 'Dịch vụ người dùng đang chạy', restart),
            ('is-enabled', 'User service enabled', 'Tự khởi động dịch vụ', f'systemctl --user enable {SELF}'),
        ]:
            check(en, vn, command('systemctl', '--user', action, '--quiet', SELF) is not None, fix)
        check('Lingering', 'Chạy khi đăng xuất',
              command('loginctl', 'show-user', str(os.getuid()), '-p', 'Linger', '--value') == 'yes',
              'sudo loginctl enable-linger "$(id -un)"')
    if config:
        check('Core answers on loopback', 'Core phản hồi qua loopback', local_hello(config), restart)
    tailnet = tailscale_json('status', '--json')
    tailscale_fix = 'sudo tailscale up' if linux else 'tailscale up'
    if not shutil.which('tailscale'):
        tailscale_fix = INSTALL if linux else 'winget install Tailscale.Tailscale'
    check('Tailscale signed in', 'Đăng nhập Tailscale', tailnet.get('BackendState') == 'Running', tailscale_fix)
    if config and config.public_url:
        serve = tailscale_json('serve', 'status', '--json')
        check('Tailscale Serve matches settings', 'Tailscale Serve khớp cấu hình',
              serve_matches(config.public_url, config.port, serve),
              INSTALL if linux else 'tailscale serve status')
        check('HTTPS certificate', 'Chứng chỉ HTTPS', certificate(config.public_url),
              ('Mở https://login.tailscale.com/admin/dns → HTTPS Certificates → Enable HTTPS'
               if vi else 'Open https://login.tailscale.com/admin/dns → HTTPS Certificates → Enable HTTPS'))
    elif config:
        report('Tailscale Serve', 'Tailscale Serve', 'warning', INSTALL if linux else editor)
        report('HTTPS certificate', 'Chứng chỉ HTTPS', 'warning')
    if linux:
        check('tmux 3.2+', 'tmux 3.2+', version_ok(('tmux', '-V'), r'tmux (\d+)\.(\d+)[a-z]?', (3, 2)), INSTALL)
        private = Path.home() / '.local/share/pitocore-tools/restic'
        dropin = Path.home() / '.config/systemd/user/pitocore.service.d/restic.conf'
        restic = str(private) if dropin.is_file() and private.is_file() else 'restic'
        check('Restic 0.17+', 'Restic 0.17+', version_ok((restic, 'version'),
              r'restic (\d+)\.(\d+)\.(\d+)(?:\s.*)?', (0, 17, 0)), INSTALL)
        if config:
            available = all(command('docker', '--host', source.host, 'version', '--format', '{{.Server.Version}}')
                            for source in config.docker)
            check('Docker sources', 'Nguồn Docker', available, editor + ' && ' + restart)
    report('Free disk', 'Dung lượng trống', disk_status(config.data_dir if config else Path.home()),
           'df -h' if linux else 'Get-PSDrive -PSProvider FileSystem')
    if linux:
        synced = command('timedatectl', 'show', '-p', 'NTPSynchronized', '--value')
        report('Clock synchronization', 'Đồng bộ đồng hồ',
               {'yes': 'ok', 'no': 'problem'}.get(synced, 'warning'), 'sudo timedatectl set-ntp true')
    else:
        report('Clock synchronization', 'Đồng bộ đồng hồ',
               'ok' if command('w32tm', '/query', '/status') else 'warning', 'w32tm /resync')
    if config:
        report('Paired devices', 'Thiết bị đã ghép đôi', paired(config.data_dir), 'pitocore pair')
        source = config.update_source
        report('Update source reachable', 'Kết nối nguồn cập nhật',
               source_status(source) if source else 'ok', editor)
    return int(failed)
