"""Synthetic stdio peer. No network, real CLI, settings or credentials."""
import json
import sys
from pathlib import Path


def emit(**data):
    print(json.dumps(data), flush=True)


root = sys.argv[1]
turn = dict(id='turn', items=[], status='inProgress', startedAt=1000)
thread = dict(id='one', cwd=root, updatedAt=995, gitInfo={'branch': 'fixture'})
archived = False
params = dict(threadId='one', turnId='turn', itemId='item')
responses = {}
turn_count = 0
for line in sys.stdin:
    packet = json.loads(line)
    assert 'jsonrpc' not in packet
    method = packet.get('method')
    p = packet.get('params', {})
    if not method:
        responses[packet['id']] = packet.get('result', 'error')
        continue
    if method == 'initialized':
        continue
    result = {}
    if method == 'initialize':
        assert p['clientInfo']['name'] == 'pitocore' and 'experimentalApi' not in str(p)
        result = dict(userAgent='pitocore/0.180.0-alpha.5')
    if method == 'account/read':
        result = {'account': {'type': 'chatgpt'}}
    if method == 'account/rateLimits/read':
        result = {'rateLimits': {'primary': {'usedPercent': 12, 'resetsAt': 2000, 'windowDurationMins': 300}}}
    if method == 'model/list':
        result = {'data': [{'id': 'small', 'isDefault': True}]}
    if method == 'thread/list':
        result = dict(data=[thread, dict(thread, id='outside', cwd=str(Path(root).parent))]
                      if p.get('archived', False) == archived else [], nextCursor='next')
    if method == 'thread/read':
        key = p['threadId']
        result = dict(thread=dict(thread, id=key, cwd=root if key == 'one' else str(Path(root).parent)))
    if method == 'thread/turns/list':
        result = dict(data=[dict(turn, id=turn['id'] if turn_count else 'foreign', status='completed')])
    if method == 'thread/name/set':
        thread['name'] = p['name']
    if method in ('thread/archive', 'thread/unarchive'):
        archived = method == 'thread/archive'
    if method in ('thread/start', 'thread/resume', 'turn/start'):
        if p.get('model') == 'reject-fixture':
            emit(id=packet['id'], error={'code': -32602, 'message': 'Mode rejected by fixture'})
            continue
        if method != 'turn/start':
            result = dict(thread=thread, model=p.get('model') or 'small',
                          reasoningEffort=(p.get('config') or {}).get('model_reasoning_effort'))
        else:
            turn_count += 1
            turn = dict(turn, id='turn' if turn_count == 1 else f'turn-{turn_count}')
            params['turnId'] = turn['id']
            result = dict(turn=turn)
    if method == 'turn/steer':
        assert p['expectedTurnId'] == turn['id']
        if p['input'][0]['text'] == 'exit':
            sys.exit()
        result = dict(turnId=turn['id'])
    if method == 'probe':
        result = responses
    emit(id=packet['id'], result=result)
    if method == 'turn/start':
        emit(method='turn/started', params=dict(threadId='one', turn=turn))
        emit(method='unknown', params=params)
        print('x' * (8 * 1024 * 1024 + 500), flush=True)
        emit(method='future/request', id='unknown', params=params)
        for delta in 'abc':
            emit(method='item/agentMessage/delta', params=dict(params, delta=delta))
        emit(method='item/commandExecution/requestApproval', id='cmd', params=dict(params, command='example'))
    if method == 'turn/interrupt':
        emit(method='turn/completed', params=dict(threadId='one', turn=dict(turn, status='interrupted', durationMs=12345)))
