"""Stable, bounded chat items and one-shot Codex decisions."""
import json
import secrets
from io import StringIO

from .errors import ApiError, bad

TEXT = 32768
KINDS = {'userMessage': 'user', 'agentMessage': 'assistant', 'reasoning': 'reasoning',
         'commandExecution': 'command', 'fileChange': 'files', 'plan': 'plan', 'webSearch': 'search',
         'mcpToolCall': 'tool', 'dynamicToolCall': 'tool', 'collabAgentToolCall': 'tool'}
DELTAS = {'item/agentMessage/delta': 'assistant', 'item/plan/delta': 'plan',
          'item/reasoning/summaryTextDelta': 'reasoning', 'item/commandExecution/outputDelta': 'command'}
REQUESTS = {'item/commandExecution/requestApproval': 'command', 'item/fileChange/requestApproval': 'files',
            'item/permissions/requestApproval': 'permissions', 'item/tool/requestUserInput': 'question'}


def cap(row, value, limit=TEXT, tail=False):
    text = value if isinstance(value, str) else ''
    if len(text) > limit:
        row['cut'] = True
        return text[-limit:] if tail else text[:limit]
    return text


def nonnegative(value):
    return value if type(value) is int and 0 <= value <= 2**63 - 1 else None


def timing(raw, started=None):
    start = nonnegative(raw.get('startedAt'))
    if start is not None:
        started = start
    duration = nonnegative(raw.get('durationMs'))
    end = nonnegative(raw.get('completedAt'))
    if duration is not None:
        return started, duration / 1000
    return started, end - started if end is not None and started is not None and end >= started else None


def line_counts(kind, diff):
    if not isinstance(diff, str):
        return 0, 0
    # Codex supplies the file contents for additions and deletions and a unified diff for edits.
    if kind in ('add', 'delete'):
        lines = diff.count('\n') + int(bool(diff) and not diff.endswith('\n'))
        return (lines, 0) if kind == 'add' else (0, lines)
    added = removed = 0
    hunk = False
    for line in StringIO(diff):
        if line.startswith('@@ '):
            hunk = True
        elif line.startswith('diff --git '):
            hunk = False
        elif hunk or not line.startswith(('+++ ', '--- ')):
            added += line.startswith('+')
            removed += line.startswith('-')
    return added, removed


def item(raw):
    kind = KINDS.get(raw.get('type'), 'other')
    row = dict(id=raw.get('id'), kind=kind, cut=False)
    if kind == 'command':
        duration = nonnegative(raw.get('durationMs'))
        row.update(command=cap(row, raw.get('command')), output=cap(row, raw.get('aggregatedOutput'), tail=True),
                   exit=raw.get('exitCode'), status=raw.get('status'),
                   seconds=duration / 1000 if duration is not None else None)
    elif kind == 'files':
        changes = raw.get('changes') or []
        row.update(status=raw.get('status'), changes=[])
        left = TEXT
        for change in changes[:64]:
            action = change.get('kind') or {}
            change_kind = action.get('type') if isinstance(action, dict) else action
            added, removed = line_counts(change_kind, change.get('diff'))
            path = cap(row, change.get('path'), 4096)
            diff = cap(row, change.get('diff'), left)
            left -= len(diff)
            row['changes'].append(dict(path=path, kind=change_kind, added=added, removed=removed,
                                       diff=diff, move=cap(row, action.get('move_path') or action.get('movePath'), 4096)
                                       if isinstance(action, dict) else ''))
        row['cut'] |= len(changes) > 64
    else:
        value = raw.get('text')
        if kind == 'assistant':
            row['final'] = raw.get('phase') != 'commentary'
        elif kind == 'reasoning':
            value = '\n'.join(raw.get('summary') or [])
        elif kind == 'user':
            value = '\n'.join(c.get('text') or c.get('path') or '' for c in raw.get('content') or [])
        elif kind == 'search':
            value = raw.get('query')
        elif kind == 'tool':
            value = raw.get('tool')
            row['status'] = raw.get('status')
        elif kind == 'other':
            value = raw.get('type')
        row['text'] = cap(row, value)
    return row


def problem(raw):
    error = raw.get('error')
    message = error.get('message') if isinstance(error, dict) else None
    return message[:500] if isinstance(message, str) and message else None


def turn(raw):
    items = raw.get('items') or []
    rows = []
    size = 0
    for entry in reversed(items[-256:]):
        row = item(entry)
        size += len(json.dumps(row))
        if size > 512 * 1024:
            break
        rows.append(row)
    started, seconds = timing(raw)
    return dict(id=raw.get('id'), status=raw.get('status'), items=rows[::-1], cut=len(rows) < len(items),
                error=problem(raw), started=started, seconds=seconds)


def request(kind, params, current):
    details = {k: params[k] for k in ('command', 'cwd', 'reason', 'grantRoot', 'networkApprovalContext',
                                       'permissions', 'questions', 'environmentId') if params.get(k) is not None}
    complete = True
    if kind == 'files':
        changes = (current or {}).get('changes')
        complete = bool(changes and not current['cut'] and all(c['path'] and c['diff'] for c in changes))
        details['changes'] = changes
    elif kind == 'command':
        # Another kind, such as input for a running program, may hold more than the command shown here.
        complete = bool(details.get('command')) and params.get('kind', 'command') == 'command'
    elif kind == 'permissions':
        complete = isinstance(details.get('permissions'), dict) and bool(details['permissions'])
    else:
        questions = details.get('questions') or []
        complete = bool(questions and all(q.get('id') and q.get('question') for q in questions)
                        and len({q['id'] for q in questions}) == len(questions))
    encoded = json.dumps(details, ensure_ascii=False, indent=2)
    complete &= len(encoded) <= TEXT and not params.get('truncated')
    choices = params.get('availableDecisions')
    return dict(id=secrets.token_hex(12), kind=kind, detail=encoded[:TEXT],
                complete=complete and (choices is None or 'accept' in choices),
                session=kind in ('command', 'files') and (choices is None or 'acceptForSession' in choices),
                questions=details.get('questions') if complete and kind == 'question' else None)


def decision(row, choice, answers):
    if choice not in ('allow', 'allow_session', 'deny'):
        raise bad('Choose a decision')
    allow = choice != 'deny'
    if allow and not row['complete']:
        raise ApiError(409, 'truncated', 'This request cannot be approved in the app')
    if choice == 'allow_session' and not row['session']:
        raise bad('Session approval is unavailable for this request')
    if answers is not None and not (allow and row['kind'] == 'question'):
        raise bad('Unexpected answers')
    if row['kind'] == 'permissions':
        return dict(permissions=json.loads(row['detail'])['permissions'] if allow else {}, scope='turn')
    if row['kind'] == 'question':
        if not allow:
            return {'answers': {}}
        if not isinstance(answers, dict) or set(answers) != {q['id'] for q in row['questions']}:
            raise bad('Answer every question')
        if any(not isinstance(a, str) or not a.strip() for a in answers.values()):
            raise bad('Each answer must have text')
        return {'answers': {key: {'answers': [value]} for key, value in answers.items()}}
    return {'decision': {'allow': 'accept', 'allow_session': 'acceptForSession', 'deny': 'decline'}[choice]}
