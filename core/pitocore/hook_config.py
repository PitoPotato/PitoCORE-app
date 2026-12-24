"""Install and remove just the user's PitoCORE hook definitions."""
import json
import os
import shlex
import stat
import sys
import tempfile

from .hooks import CLAUDE_EVENTS, CODEX_EVENTS, SCRIPT, SOCKET_NAME


def command(config, agent, passthrough=False):
    argv = [sys.executable, '-I', SCRIPT, 'hook', agent, str(config.data_dir / SOCKET_NAME)]
    if passthrough:
        argv.append('--passthrough')
    return shlex.join(argv)


def definitions(config, agent):
    for event in CLAUDE_EVENTS if agent == 'claude' else CODEX_EVENTS:
        hook = {'type': 'command', 'command': command(config, agent)}
        group = {'hooks': [hook]}
        if event in ('PermissionRequest', 'PreToolUse'):
            hook['timeout'] = 125
        else:
            hook['timeout'] = 1
        if event == 'PreToolUse':
            group['matcher'] = 'AskUserQuestion'
        yield event, group


def read(path):
    try:
        if not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError(f'{path.name} must be a regular file')
        raw = path.read_bytes()
    except FileNotFoundError:
        return None, {}
    try:
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError
    except (ValueError, RecursionError):
        raise ValueError(f'{path.name} must contain a valid JSON object') from None
    return raw, data


def plan(config, path, agent, install):
    raw, data = read(path)
    existing = data.get('hooks', {})
    if not isinstance(existing, dict):
        raise ValueError(f'The hooks field in {path.name} must be an object')
    changes = {}
    for event, group in definitions(config, agent):
        groups = existing.get(event, [])
        if not isinstance(groups, list):
            raise ValueError(f'The {event} hooks in {path.name} must be a list')
        owned = group['hooks'][0]
        updated = []
        removed = []
        for item in groups:
            handlers = item.get('hooks') if isinstance(item, dict) else None
            if not install and isinstance(handlers, list) and item.get('matcher') == group.get('matcher'):
                keep = [handler for handler in handlers if handler != owned]
                if keep != handlers:
                    removed.extend(handler for handler in handlers if handler == owned)
                    if keep:
                        updated.append(dict(item, hooks=keep))
                    continue
            updated.append(item)
        if install:
            if not any(isinstance(item, dict) and isinstance(item.get('hooks'), list)
                       and owned in item['hooks'] and item.get('matcher') == group.get('matcher') for item in updated):
                updated.append(group)
                changes[event] = {'add': group}
        if removed:
            changes.setdefault(event, {})['remove'] = removed
        if updated != groups:
            if updated:
                existing[event] = updated
            else:
                del existing[event]
    if existing:
        data['hooks'] = existing
    elif changes:
        data.pop('hooks', None)

    if agent == 'claude':
        status = data.get('statusLine')
        own = command(config, 'status')
        wrapper = command(config, 'status', passthrough=True) + ' | (\n'
        suffix = '\n)'
        if status is None:
            if install and 'statusLine' not in data:
                data['statusLine'] = {'type': 'command', 'command': own}
                changes['statusLine'] = {'add': data['statusLine']}
        elif isinstance(status, dict) and status.get('type') == 'command' and isinstance(status.get('command'), str):
            previous = status['command']
            if install and not (previous == own or previous.startswith(wrapper) and previous.endswith(suffix)):
                status['command'] = wrapper + previous + suffix
                changes['statusLine'] = {'command': wrapper + '<existing command>' + suffix}
            elif not install and previous == own:
                del data['statusLine']
                changes['statusLine'] = {'remove': previous}
            elif not install and previous.startswith(wrapper) and previous.endswith(suffix):
                status['command'] = previous[len(wrapper):-len(suffix)]
                changes['statusLine'] = {'unwrap': wrapper + '<existing command>' + suffix}
        elif install:
            raise ValueError('Claude statusLine must be a command before it can be wrapped')
    return raw, data, changes


def write_file(path, data):
    fd, temp = tempfile.mkstemp(prefix='.' + path.name + '-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(data)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def configure(config, install, home=None, ask=None):
    from pathlib import Path

    home = Path.home() if home is None else home
    paths = [(home / '.claude/settings.json', 'claude'), (home / '.codex/hooks.json', 'codex')]
    if any(path.is_symlink() for path, _ in paths):
        raise ValueError('Hook settings must be regular files')
    planned = [(path, *plan(config, path, agent, install)) for path, agent in paths]
    planned = [entry for entry in planned if entry[-1]]
    if not planned:
        print('Hook settings already match the requested state.')
        return 0
    for path, _, _, changes in planned:
        print(path)
        print(json.dumps(changes, indent=2))
    if (ask or input)('Type yes to write these settings changes: ').strip() != 'yes':
        return 1
    for path, raw, _, _ in planned:
        current, _ = read(path)
        if current != raw:
            raise ValueError(f'{path.name} changed during review')
    for path, raw, data, _ in planned:
        path.parent.mkdir(parents=True, exist_ok=True)
        if raw is not None:
            fd, backup = tempfile.mkstemp(prefix=path.name + '.pitocore-', suffix='.bak', dir=path.parent)
            with os.fdopen(fd, 'wb') as handle:
                handle.write(raw)
            print(f'Backup saved as {backup}')
        write_file(path, (json.dumps(data, ensure_ascii=True, indent=2) + '\n').encode())
    if install:
        print('Open /hooks in Codex and review and trust the new hook definitions there.')
    return 0
