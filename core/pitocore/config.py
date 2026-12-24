"""Settings from a TOML file. Everything that changes the machine is off until it is listed."""
import os
import re
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import urlsplit

PERMISSIONS = ('view', 'control', 'files', 'terminal', 'agents', 'ports')
AGENTS = ('claude', 'codex')
NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.@-]{0,200}')
SELF = 'pitocore.service'
WINDOWS = sys.platform == 'win32'
UPDATE_SOURCE = 'https://github.com/PitoPotato/PitoCORE-app/releases'


def windows_app_data(variable):
    value = Path(os.environ.get(variable, ''))
    if not value.is_absolute():
        raise ValueError(f'{variable} must name an absolute directory')
    return value / 'PitoCORE' / 'core'


def config_path():
    default = os.environ.get('PITOCORE_CONFIG')
    if not default and WINDOWS:
        return windows_app_data('APPDATA') / 'config.toml'
    return Path(default) if default else Path.home() / '.config/pitocore/config.toml'


def update_url(value, *, loopback=False, redirect=False):
    try:
        if any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value) or '\\' in value:
            raise ValueError
        url = urlsplit(value)
        local = loopback and url.scheme == 'http' and url.hostname in ('127.0.0.1', '::1', 'localhost')
        if (url.scheme != 'https' and not local or not url.hostname or url.port == 0 or '@' in url.netloc
                or '#' in value or not redirect and '?' in value):
            raise ValueError
    except ValueError:
        raise ValueError('update_source must be an HTTPS URL without user info, query or fragment') from None
    return value


def setting(raw, key, default):
    value = raw.get(key, default)
    if type(value) is not type(default):
        raise ValueError(f'{key} must be a {type(default).__name__}')
    return value


def strings(raw, key, default):
    values = setting(raw, key, default)
    if any(not isinstance(value, str) or not value or '\0' in value for value in values):
        raise ValueError(f'{key} must contain nonempty strings')
    return values


@dataclass(frozen=True)
class DockerSource:
    name: str
    host: str
    manage: bool = False


@dataclass(frozen=True)
class Config:
    data_dir: Path
    port: int = 8765
    public_url: str = ''
    tailscale_user: str = ''
    sample_seconds: int = 30
    docker: tuple = ()
    units: tuple = ()
    control: frozenset = frozenset()
    protected: frozenset = frozenset()
    roots: tuple = field(default_factory=lambda: (Path.home().resolve(),))
    max_upload_mb: int = 2048
    history_days: int = 365
    claude: Path = field(default_factory=lambda: Path.home() / '.local/bin/claude')
    codex: Path = field(default_factory=lambda: Path.home() / '.local/bin/codex')
    backup_folders: tuple = ()
    backup_store: Path | None = None
    backup_store_min_free_gb: int = 20
    update_source: str = UPDATE_SOURCE

    @classmethod
    def load(cls, path=None):
        path = Path(path) if path else config_path()
        raw = tomllib.loads(path.read_text('utf-8')) if path.exists() else {}
        return cls.parse(raw)

    @classmethod
    def parse(cls, raw):
        known = {'data_dir', 'port', 'public_url', 'tailscale_user', 'sample_seconds', 'docker', 'units',
                 'control', 'protected', 'roots', 'max_upload_mb', 'history_days', 'backup_folders',
                 'backup_store', 'backup_store_min_free_gb', 'update_source', *AGENTS}
        if unknown := set(raw) - known:
            raise ValueError(f'Unknown settings: {", ".join(sorted(unknown))}')
        port = setting(raw, 'port', 8765)
        if not 1024 <= port <= 65535:
            raise ValueError('port must be a number from 1024 to 65535')
        docker = []
        for source in setting(raw, 'docker', []):
            if not isinstance(source, dict) or set(source) - {'name', 'host', 'manage'}:
                raise ValueError('Each docker source accepts name, host and manage')
            name, host = setting(source, 'name', ''), os.path.expandvars(setting(source, 'host', ''))
            if not NAME.fullmatch(name) or name == 'systemd' or any(d.name == name for d in docker):
                raise ValueError('Each docker source needs a distinct name other than systemd')
            if not host.startswith('unix:///') or '$' in host or '\0' in host:
                raise ValueError('Each docker host must name a local Unix socket')
            docker.append(DockerSource(name, host, setting(source, 'manage', False)))
        units = strings(raw, 'units', [])
        if any(not NAME.fullmatch(unit) or not unit.endswith('.service') for unit in units):
            raise ValueError('units must contain systemd service names')
        sample_seconds = setting(raw, 'sample_seconds', 30)
        max_upload_mb = setting(raw, 'max_upload_mb', 2048)
        history_days = setting(raw, 'history_days', 365)
        if not 1 <= history_days <= 3650:
            raise ValueError('history_days must be between 1 and 3650')
        if sample_seconds < 5 or max_upload_mb < 1:
            raise ValueError('sample_seconds must be at least 5 and max_upload_mb at least 1')
        roots = tuple(Path(r).expanduser() for r in strings(raw, 'roots', ['~']))
        if not WINDOWS:
            roots = tuple(root.resolve() for root in roots)
        backup_folders = tuple(Path(r).expanduser() for r in strings(raw, 'backup_folders', []))
        if any(not path.is_absolute() or '..' in path.parts for path in backup_folders):
            raise ValueError('backup_folders must contain absolute paths')
        store = setting(raw, 'backup_store', '')
        backup_store = Path(store) if store else None
        if backup_store is not None and (not backup_store.is_absolute() or '..' in backup_store.parts or '\0' in store):
            raise ValueError('backup_store must be an absolute folder')
        backup_store_min_free_gb = setting(raw, 'backup_store_min_free_gb', 20)
        if backup_store_min_free_gb < 0:
            raise ValueError('backup_store_min_free_gb must be nonnegative')
        data_dir = setting(raw, 'data_dir', str(windows_app_data('LOCALAPPDATA')) if WINDOWS
                           else '~/.local/share/pitocore')
        if not data_dir or '\0' in data_dir:
            raise ValueError('data_dir must name a folder')
        data_path = Path(data_dir).expanduser()
        if WINDOWS and (not data_path.is_absolute() or '..' in data_path.parts):
            raise ValueError('data_dir must name an absolute local directory')
        public_url = setting(raw, 'public_url', '').rstrip('/')
        if public_url:
            url = urlsplit(public_url)
            if (url.scheme != 'https' or not url.hostname or url.username is not None or url.path
                    or url.query or url.fragment or any(c.isspace() for c in public_url)):
                raise ValueError('public_url must be an HTTPS origin')
            try:
                if url.port == 0:
                    raise ValueError
            except ValueError:
                raise ValueError('public_url must have a valid HTTPS port') from None
        programs = {}
        source = setting(raw, 'update_source', UPDATE_SOURCE)
        for agent in AGENTS:
            value = setting(raw, agent, str(Path.home() / '.local/bin' / agent))
            path = Path(value).expanduser()
            if not path.is_absolute() or '\0' in value:
                raise ValueError(f'{agent} must be an absolute executable path')
            programs[agent] = path
        return cls(
            data_dir=data_path if WINDOWS else data_path.resolve(),
            port=port, public_url=public_url,
            tailscale_user=setting(raw, 'tailscale_user', '').strip().lower(),
            sample_seconds=sample_seconds, docker=tuple(docker),
            units=tuple(units), control=frozenset(strings(raw, 'control', [])),
            protected=frozenset(strings(raw, 'protected', [])), roots=roots,
            max_upload_mb=max_upload_mb, history_days=history_days,
            backup_folders=backup_folders, backup_store=backup_store,
            backup_store_min_free_gb=backup_store_min_free_gb,
            update_source=update_url(source).rstrip('/') if source else '', **programs)
