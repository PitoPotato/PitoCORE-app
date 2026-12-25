"""Reviewed Compose projects. Only named scalar values are filled in."""
import http.client
import json
import os
import re
import secrets
import shutil
import socket
import string
import time
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from .docker import COMPOSE, fields, validation
from .errors import ApiError, bad, missing
from .files import child, directory, private

CATALOG = {p.stem: json.loads(p.read_text(encoding='utf8'))
           for p in sorted(Path(__file__).with_name('catalog').glob('*.json'))}
LABEL = 'dev.pito.app'
SPACE = 1024 ** 3


def timezone():
    try:
        zone = os.readlink('/etc/localtime').partition('zoneinfo/')[2]
        ZoneInfo(zone)
        return zone
    except (OSError, ValueError, ZoneInfoNotFoundError):
        return 'UTC'


async def catalog(compose, sources):
    if not compose.docker.files.roots:
        raise private()
    installed = {key: [] for key in CATALOG}
    found, errors = await compose.docker.services.source_results(
        [(s.name, compose.docker.inventory(s)) for s in sources])
    for source, inventory in found.items():
        for name, members in compose.projects(inventory).items():
            for _, _, labels in members:
                key = labels.get(LABEL)
                if key in installed:
                    installed[key].append(dict(source=source, name=name, folder=labels.get(COMPOSE + 'project.working_dir'),
                                               port=labels.get(LABEL + '.port')))
                    break
    rows = [dict(id=key, name=a['name'], description=a['description'], fields=a['fields'],
                 memory_mb=a['memory'], disk_mb=1024, host_network=a['host'], privileged=a['privileged'],
                 website=a.get('website', a['source']), port=a['port'], installed=installed[key])
            for key, a in CATALOG.items()]
    return dict(apps=rows if sources else [], errors=errors, timezone=timezone(),
                folder=str(compose.docker.files.roots[0]))


def install(compose, key, data, device):
    if key not in CATALOG:
        raise missing('Unknown app')
    app = CATALOG[key]
    fields(data, 'source ' + ' '.join(app['fields']))
    source = compose.docker.source(validation(data.get('source'), re.compile(r'[\w.-]+'), 'source'), write=True)
    name = validation(data.get('name'), re.compile(r'[a-z0-9][a-z0-9_-]{0,62}'), 'project name')
    zone = validation(data.get('timezone', 'UTC'), re.compile(r'[A-Za-z0-9_+/-]{1,80}'), 'time zone')
    try:
        if zone != 'UTC':
            ZoneInfo(zone)
    except (ZoneInfoNotFoundError, ValueError):
        raise bad('Unknown time zone') from None
    port = data.get('port', app['port'])
    if type(port) is not int or not 1 <= port <= 65535 or type(data.get('network', False)) is not bool:
        raise bad('Invalid port or network choice')
    folder = Path(validation(data.get('folder'), re.compile(r'[^$,\x00-\x1f]+'), 'data folder'))
    if ':' in str(folder)[len(folder.drive):]:
        raise bad('Invalid data folder')
    if not folder.is_absolute() or '..' in folder.parts or not folder.name:
        raise bad('Choose an absolute data folder')

    def prepare():
        return write(compose.docker, app, data, folder, zone, port)

    return compose.create(source, {'name': name}, device, prepare=prepare, ready=lambda: answers(port))


def answers(port, seconds=120):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        link = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
        try:
            link.request('GET', '/')
            link.getresponse()
            return True
        except (OSError, http.client.HTTPException):
            time.sleep(1)
        finally:
            link.close()
    return False


def available(port):
    try:
        with socket.socket() as sock:
            sock.bind(('', port))
    except OSError:
        raise ApiError(409, 'port_busy', 'The web port is unavailable') from None


def write(docker, app, data, folder, zone, port):
    available(port)
    parent = docker.files.resolve(str(folder.parent))
    if parent != folder.parent or folder.is_symlink():
        raise bad('Choose a data folder without links')
    docker.files._inside(folder)
    if folder.exists():
        docker.bind_source(str(folder))
        if any(folder.iterdir()):
            raise bad('The data folder must be empty')
    if shutil.disk_usage(folder if folder.exists() else parent).free < SPACE:
        raise ApiError(409, 'disk_full', 'At least 1 GiB of free space is required')
    services = json.loads(json.dumps(app['services']))
    web = next(iter(services.values()))
    web['labels'] = {LABEL: app['id'], LABEL + '.port': str(port)}
    if not app['host']:
        address = '' if data.get('network') else '127.0.0.1:'
        web['ports'][0] = web['ports'][0].replace('@binding', address + str(port))
    if 'PUID' in web['environment'] and os.name == 'posix':
        web['environment'] |= {'PUID': str(os.getuid()), 'PGID': str(os.getgid())}
    if 'media' in app['fields']:
        media = docker.bind_source(data.get('media'))
        if not re.fullmatch(r'[^:$,\x00-\x1f]+', media[len(Path(media).drive):]) or folder.is_relative_to(media):
            raise bad('Choose a separate media folder without mount syntax')
        web['volumes'] = [v.replace('@media', media) for v in web['volumes']]
    env = dict(app['env'], TZ=zone)
    for key in app['secrets']:
        env[key] = ''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(48))
    # JSON is a YAML subset. Values never become YAML or Compose expressions.
    files = {'.env': ''.join(f'{k}={v}\n' for k, v in env.items()),
             'compose.yaml': json.dumps({'services': services}, indent=2) + '\n'}
    if os.name != 'posix':
        folder.mkdir(exist_ok=True)
    with directory(folder, create_from=len(folder.parts) - 1) as fd:
        docker.bind_source(str(folder))
        if os.listdir(fd if fd is not None else folder):
            raise bad('The data folder must be empty')
        for name, text in files.items():
            out = os.open(child(folder, fd, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=fd)
            with os.fdopen(out, 'w', encoding='utf8') as stream:
                stream.write(text)
    return folder / 'compose.yaml'
