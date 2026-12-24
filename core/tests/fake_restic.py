"""Subprocess fixture for Windows and tests that must not call restic."""
import json
import os
import sys
from pathlib import Path

state_path, code, size, *args = sys.argv[1:]
state_path = Path(state_path)
if args == ['version']:
    print('restic 0.18.1 compiled for the fixture')
    sys.exit(0)
state = json.loads(state_path.read_text()) if state_path.exists() else {}
password_file = Path(args[args.index('--password-file') + 1])
password = password_file.read_text()
state.update(password_file=str(password_file),
             secret_in_process=password in repr(sys.argv) or password in repr(dict(os.environ)))
state_path.write_text(json.dumps(state))
offset = 6 if '-o' in args else 4
command, *options = args[offset:]
if command == 'cat':
    sys.exit(0 if state.get('initialized') else 10)
if command == 'init':
    state['initialized'] = True
    state_path.write_text(json.dumps(state))
elif command == 'backup':
    if int(code):
        # Simulate a subprocess leaking its credentials in diagnostic output.
        print(password)
        sys.exit(int(code))
    state['snapshot'] = True
    state_path.write_text(json.dumps(state))
    print(json.dumps(dict(message_type='summary', total_bytes_processed=int(size), snapshot_id='e' * 8)))
elif command == 'snapshots':
    print(json.dumps([{'id': 'e' * 64, 'original': 'e' * 64, 'time': '2026-01-01T00:00:00Z',
                       'paths': ['/example']}]))
elif command == 'ls':
    print(json.dumps(dict(struct_type='node', type='file', name='example', path='/example', size=4)))
    print(json.dumps(dict(struct_type='node', type='file', name='bad', path='/../bad', size=4)))
elif command == 'stats':
    print(json.dumps(dict(total_size=int(size))))
elif command == 'restore':
    target = Path(options[options.index('--target') + 1])
    (target / 'fixture-restored').write_text('fixture', encoding='utf-8')
