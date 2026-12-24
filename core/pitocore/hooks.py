"""The small subprocess used by the agents' configured command hooks."""
import json
import os
import shutil
import socket
import sys

HOOK_LIMIT = 1024 * 1024
SOCKET_NAME = 'hooks.sock'
SCRIPT = os.path.abspath(__file__)
APPROVAL_SECONDS = 120
CLAUDE_EVENTS = ('SessionStart', 'UserPromptSubmit', 'PermissionRequest', 'PreToolUse', 'Notification',
                 'Stop', 'StopFailure', 'SessionEnd', 'Interrupt', 'PostToolUse', 'PostToolUseFailure',
                 'PermissionDenied')
CODEX_EVENTS = ('SessionStart', 'UserPromptSubmit', 'PermissionRequest', 'Stop', 'Interrupt',
                'SessionEnd', 'PostToolUse')
COMMON_FIELDS = ('session_id', 'transcript_path', 'cwd', 'hook_event_name', 'tool_name', 'tool_input',
                 'notification_type', 'agent_id', 'tool_use_id', 'turn_id', 'stop_hook_active')


def request(path, data, waiting=False):
    if sys.platform != 'linux' or not hasattr(socket, 'AF_UNIX'):
        return {}
    try:
        encoded = json.dumps(data, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode()
        if len(encoded) >= HOOK_LIMIT:
            return {}
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(0.055)
            sock.connect(path)
            sock.sendall(encoded + b'\n')
            if waiting:
                sock.settimeout(APPROVAL_SECONDS + 2)
                with sock.makefile('rb') as response:
                    message = json.loads(response.readline(HOOK_LIMIT + 1))
                    if isinstance(message, dict):
                        return message
    except (OSError, ValueError, RecursionError):
        pass
    return {}


def call(path, agent, event):
    waiting = (event.get('hook_event_name') == 'PermissionRequest' or
               (agent == 'claude' and event.get('hook_event_name') == 'PreToolUse' and
                event.get('tool_name') == 'AskUserQuestion'))
    if agent == 'status':
        payload = {key: event[key] for key in ('five_hour', 'seven_day') if key in event}
    else:
        payload = {key: event[key] for key in COMMON_FIELDS if key in event}
        if payload.get('hook_event_name') not in (CLAUDE_EVENTS if agent == 'claude' else CODEX_EVENTS):
            return {}
    server = os.environ.get('TMUX', '').rsplit(',', 2)
    data = {'agent': agent, 'server': server[-2] if len(server) == 3 else '',
            'pane': os.environ.get('TMUX_PANE', ''), 'event': payload}
    return request(path, data, waiting)


def main(agent, path, passthrough=False):
    raw = sys.stdin.buffer.read(HOOK_LIMIT + 1)
    if agent == 'status':
        if len(raw) <= HOOK_LIMIT:
            try:
                data = json.loads(raw)
                limits = data.get('rate_limits') if isinstance(data, dict) else None
                call(path, agent, limits if isinstance(limits, dict) else {})
            except (ValueError, RecursionError):
                pass
        if passthrough:
            try:
                sys.stdout.buffer.write(raw)
                if len(raw) > HOOK_LIMIT:
                    shutil.copyfileobj(sys.stdin.buffer, sys.stdout.buffer)
                sys.stdout.buffer.flush()
            except BrokenPipeError:
                pass
        return 0
    if len(raw) > HOOK_LIMIT:
        return 0
    try:
        data = json.loads(raw)
        if not isinstance(data, dict):
            return 0
    except (ValueError, RecursionError):
        return 0
    result = call(path, agent, data)
    if result or agent == 'codex' and data.get('hook_event_name') == 'Stop':
        print(json.dumps(result, ensure_ascii=True, separators=(',', ':')))
    return 0


if __name__ == '__main__':
    if len(sys.argv) >= 3 and sys.argv[1] == 'launch' and os.path.isabs(sys.argv[2]):
        os.execv(sys.argv[2], sys.argv[2:])
    if len(sys.argv) in (4, 5) and sys.argv[1] == 'hook' and sys.argv[2] in ('claude', 'codex', 'status'):
        raise SystemExit(main(sys.argv[2], sys.argv[3], sys.argv[4:] == ['--passthrough']))
    raise SystemExit(2)
