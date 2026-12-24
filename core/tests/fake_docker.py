"""Subprocess fixture for Docker CLI argument, error and environment handling."""
import sys
from pathlib import Path


def main():
    host, url, action, *args = sys.argv[1:]
    assert host == '--host' and url.startswith('unix://')
    if action == 'start':
        assert args in (['--', '6' * 64], ['--', '7' * 64])
        if args[1] == '7' * 64:
            sys.stdout.buffer.write(b'Port is already allocated\r\nDetails: synthetic env contents\rNext line\x07\n')
            return 1
        return 0
    assert action == 'create'
    assert args[-3:] == ['--', 'busybox', 'true']
    assert '127.0.0.1:8080:80/tcp' in args
    assert '8081:81/udp' in args
    assert 'synthetic env contents' not in ' '.join(args)
    env_file = Path(args[args.index('--env-file') + 1])
    assert env_file.read_text('utf-8') == 'FIXTURE_VALUE=synthetic env contents\n'
    if sys.platform == 'linux':
        assert env_file.stat().st_mode & 0o777 == 0o600
    name = args[args.index('--name') + 1]
    if name == 'conflict':
        print('Name already in use by container ' + '1' * 64 + ': synthetic env contents')
        return 1
    cid = '7' * 64 if name == 'fail' else '6' * 64
    Path(args[args.index('--cidfile') + 1]).write_text(cid, 'utf-8')
    print(cid)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
