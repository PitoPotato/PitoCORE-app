"""Administrative commands for the user who owns the core service."""
import sys


def pair(config, state, permissions):
    import secrets
    import time
    from urllib.parse import urlencode

    import segno

    from .auth import PAIR_SECONDS, digest

    if not config.public_url:
        raise ValueError('Set public_url in the settings to the HTTPS origin shown by tailscale serve status')
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        raise ValueError('Pairing requires an interactive server terminal')
    secret = secrets.token_urlsafe(32)
    hashed = digest(secret)
    state.open_pairing(hashed, permissions, PAIR_SECONDS)
    query = urlencode({'url': config.public_url, 'machine_id': state.machine_id, 'secret': secret})
    link = f'pitocore://pair?{query}'
    try:
        print(f'Pairing secret (valid for five minutes): {secret}')
        print(link)
        qr = segno.make_qr(link)
        try:
            qr.terminal(out=sys.stdout, compact=True)
        except UnicodeEncodeError:
            qr.terminal(out=sys.stdout)
        print('Waiting for the device. Press Ctrl+C to cancel.', flush=True)
        while row := state.pairing(hashed):
            if row['status'] == 'claimed':
                print(f"Device: {row['name']}")
                print(f"Code: {row['code']}")
                if input('Compare the code on the device. Type yes to approve: ').strip() == 'yes':
                    device_id = state.approve_pairing(hashed)
                    print(f'Paired device {device_id}.')
                    return 0
                print('Pairing rejected.')
                return 1
            time.sleep(0.5)
        print('Pairing expired.')
        return 1
    finally:
        state.close_pairing(hashed)


def pair_app(config, state, permissions, source=None, sink=None):
    """Pairs a device for the PitoCORE app on this machine: one JSON object per line out, `yes` or `no` in.

    Only the account that owns the private data folder can run it. Nothing of it is reachable over the network.
    The pairing closes when the app closes its end.
    """
    import json
    import queue
    import secrets
    import threading
    from urllib.parse import urlencode

    import segno

    from .auth import PAIR_SECONDS, digest
    from .doctor import local_hello

    source, sink = source or sys.stdin, sink or sys.stdout

    def tell(**data):
        print(json.dumps(data), file=sink, flush=True)

    if not config.public_url:
        tell(problem='no_address')
        return 1
    if not local_hello(config):
        tell(problem='stopped')
        return 1
    answers = queue.SimpleQueue()

    def listen():
        for line in source:
            answers.put(line.strip())
        answers.put(None)

    secret = secrets.token_urlsafe(32)
    hashed = digest(secret)
    state.open_pairing(hashed, permissions, PAIR_SECONDS)
    try:
        link = 'pitocore://pair?' + urlencode({'url': config.public_url, 'machine_id': state.machine_id, 'secret': secret})
        # Listen before the link is out, so that an early answer is already here to be dropped.
        threading.Thread(target=listen, daemon=True).start()
        tell(link=link, seconds=PAIR_SECONDS, qr=[''.join('1' if dark else '0' for dark in row)
                                                  for row in segno.make_qr(link).matrix])
        claimed = False
        while row := state.pairing(hashed):
            if row['status'] == 'claimed' and not claimed:
                claimed = True
                # An answer given before the code was shown approves nothing.
                while not answers.empty():
                    if answers.get() is None:
                        return 1
                tell(name=row['name'], code=row['code'])
            try:
                answer = answers.get(timeout=0.3)
            except queue.Empty:
                continue
            if answer == 'yes' and claimed:
                state.approve_pairing(hashed)
                tell(paired=True)
                return 0
            if answer in (None, 'no'):
                return 1
        tell(problem='expired')
        return 1
    finally:
        state.close_pairing(hashed)


async def check(config, runner=None):
    import asyncio

    from .errors import ApiError
    from .process import run
    from .services import Services
    from .terminal import SCOPE

    if runner is None:
        if sys.platform == 'win32':
            import importlib
            from pathlib import Path

            from .files import WindowsFiles
            from .state import State
            from .terminal_windows import shells

            state = State(config.data_dir)
            state.close()
            print('Settings and private data: ok')
            try:
                importlib.import_module('winpty')
            except (ImportError, OSError):
                print('ConPTY: pywinpty is unavailable')
                return 1
            print('ConPTY: pywinpty is available')
            ready = Path(shells()['powershell'][0]).is_file()
            print(f"PowerShell: {'ok' if ready else 'unavailable'}")
            roots = WindowsFiles(config).places()
            if len(roots) != len(set(config.roots)):
                print('One or more file roots cannot be used safely.')
                return 1
            return int(not ready)
        runner = run
    services = Services(config, runner)
    jobs = [(f'Docker {source.name}', services._containers(source)) for source in config.docker]
    jobs.append(('systemd --user', runner('systemctl', '--user', 'list-units', '--type=service', '--no-legend',
                                         '--no-pager', '--plain')))
    jobs.append(('tmux', runner('tmux', '-V')))
    print('Settings: ok')
    if not config.docker:
        print('Docker: no sources configured')
    if config.units:
        jobs.append(('Configured user units', services._units()))
    results = await asyncio.gather(*(job for _, job in jobs), return_exceptions=True)
    failed = False
    for (name, _), result in zip(jobs, results):
        available = not isinstance(result, BaseException) and (not isinstance(result, tuple) or result[0] == 0)
        print(f"{name}: {'ok' if available else 'unavailable'}")
        failed |= not available
    try:
        scope_status, _ = await runner(*SCOPE, 'true')
    except ApiError:
        scope_status = 1
    if scope_status:
        print('Warning: tmux sessions may end when PitoCORE stops (user scopes are unavailable).')
    return int(failed)


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    import argparse
    import asyncio

    from .config import Config, PERMISSIONS
    from .errors import ApiError

    parser = argparse.ArgumentParser(prog='pitocore')
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('serve')
    commands.add_parser('devices').add_argument('--app', action='store_true', help='print JSON for the PitoCORE app')
    drives = commands.add_parser('drives', help='show or change fixed drive access on Windows')
    drives.add_argument('setting', choices=('on', 'off'), nargs='?')
    drives.add_argument('--app', action='store_true', help='print JSON for the PitoCORE app')
    commands.add_parser('check').add_argument('--update', metavar='VERSION')
    commands.add_parser('doctor').add_argument('--lang', choices=('en', 'vi'), default='en')
    pairing = commands.add_parser('pair')
    pairing.add_argument('--allow', default='')
    pairing.add_argument('--app', action='store_true', help='talk to the PitoCORE app on this machine')
    commands.add_parser('revoke').add_argument('id')
    change = commands.add_parser('allow', help='replace what a paired device may do')
    change.add_argument('id')
    change.add_argument('allow', nargs='?', default='', metavar='PERMISSIONS')
    agents = commands.add_parser('agents').add_subparsers(dest='operation', required=True)
    agents.add_parser('install')
    agents.add_parser('uninstall')
    release = commands.add_parser('release').add_subparsers(dest='operation', required=True)
    release.add_parser('add').add_argument('folder')
    release.add_parser('list')
    args = parser.parse_args(argv)
    permissions = ('view',)
    if args.command in ('pair', 'allow') and args.allow:
        allowed = set(args.allow.split(','))
        if not allowed <= set(PERMISSIONS[1:]):
            parser.error(f'permissions are a comma-separated list of {",".join(PERMISSIONS[1:])}')
        permissions += tuple(permission for permission in PERMISSIONS[1:] if permission in allowed)
    try:
        if args.command == 'doctor':
            from .doctor import doctor

            return doctor(args.lang)
        if args.command == 'drives' and sys.platform != 'win32':
            raise ValueError('The drives command requires Windows')
        config = Config.load()
        if args.command == 'check':
            if args.update is not None:
                from . import VERSION, http

                if VERSION != args.update or not http.ROUTES:
                    raise ValueError('The installed core version does not match the update')
                print('Core and settings: ok')
                return 0
            return asyncio.run(check(config))
        if args.command == 'release':
            from pathlib import Path

            from .updates import add_release, releases

            root = config.data_dir / 'releases'
            if args.operation == 'add':
                config.data_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
                print(add_release(root, Path(args.folder)))
            else:
                for _, data, _, _ in releases(root):
                    print(data['version'], ', '.join(sorted(data['files'])))
            return 0
        if args.command == 'agents':
            if sys.platform == 'win32':
                raise ValueError('Agent hooks require Linux')
            from .hook_config import configure

            return configure(config, args.operation == 'install')
        from .state import State

        state = State(config.data_dir)
        try:
            if args.command == 'serve':
                from aiohttp import web

                from .http import create_app

                web.run_app(create_app(config, state), host='127.0.0.1', port=config.port, access_log=None,
                            handle_signals=sys.platform != 'win32')
            elif args.command == 'pair':
                return (pair_app if args.app else pair)(config, state, permissions)
            elif args.command == 'devices' and args.app:
                import json

                print(json.dumps([{key: d[key] for key in ('id', 'name', 'permissions')} for d in state.devices()]))
            elif args.command == 'devices':
                for device in state.devices():
                    print(f"{device['id']}  {device['name']}  {','.join(device['permissions'])}")
            elif args.command == 'drives':
                if args.setting is not None:
                    state.set_all_drives(args.setting == 'on')
                enabled = state.all_drives()
                if args.app:
                    import json

                    from .files import WindowsFiles

                    print(json.dumps({'all': enabled, 'places': WindowsFiles(config, lambda: enabled).places()}))
                else:
                    print('All drives: ' + ('on' if enabled else 'off'))
            elif args.command in ('revoke', 'allow'):
                if not (state.allow(args.id, permissions) if args.command == 'allow' else state.revoke(args.id)):
                    print('Device not found.', file=sys.stderr)
                    return 1
                if sys.platform == 'linux':
                    from .hooks import SOCKET_NAME, request

                    request(str(config.data_dir / SOCKET_NAME), {'agent': 'access_changed'})
                print('Permissions changed.' if args.command == 'allow' else 'Device revoked.')
        finally:
            state.close()
    except (KeyboardInterrupt, EOFError):
        return 130
    except ValueError as error:
        print(f'pitocore: {error}', file=sys.stderr)
        return 1
    except (ApiError, OSError) as error:
        print(f'pitocore: {error.message if isinstance(error, ApiError) else type(error).__name__}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
