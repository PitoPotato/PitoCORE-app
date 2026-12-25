"""Evidence of Docker stops for automatic fixes only."""
import json
import logging
import signal

from .docker import timestamp
from .services import CONTAINER_ID, EVENT_FORMAT

LOG = logging.getLogger(__name__)


def number(value):
    name = str(value).upper().removeprefix('SIG')
    if name.isdecimal():
        return int(name)
    return {'HUP': 1, 'INT': 2, 'QUIT': 3, 'KILL': 9, 'USR1': 10, 'TERM': 15}.get(
        name, getattr(signal, 'SIG' + name, name))


class Evidence:
    def __init__(self, state, docker):
        self.state, self.docker = state, docker
        self.own = set()
        state.run('''CREATE TABLE IF NOT EXISTS remedy_events
                     (source TEXT, instance TEXT, record TEXT, PRIMARY KEY(source,instance))''')
        docker.services.container_event = self.receive

    def get(self, source, instance):
        row = self.state.one('SELECT record FROM remedy_events WHERE source=? AND instance=?', source, instance)
        return json.loads(row[0]) if row else {}

    def put(self, source, instance, data):
        if data:
            self.state.run('INSERT OR REPLACE INTO remedy_events VALUES (?,?,?)', source, instance, json.dumps(data))
        else:
            self.state.run('DELETE FROM remedy_events WHERE source=? AND instance=?', source, instance)

    def receive(self, source, line):
        try:
            action, instance, ns, sig = line.split('|')
            if not CONTAINER_ID.fullmatch(instance) or not ns.isdecimal():
                return
            row = self.get(source, instance)
            if int(ns) <= row.get('ns', 0):
                return
            if action in ('destroy', 'start'):
                row = {}
            else:
                row['ns'] = int(ns)
                if action == 'die':
                    row['die'] = int(ns) // 1000000000
                elif (source, instance) not in self.own:
                    if action == 'stop':
                        row['stop'] = True
                    if action == 'kill':
                        row['signals'] = list(set(row.get('signals', [])) | {number(sig)})
            self.put(source, instance, row)
        except Exception as error:
            LOG.warning('Remedy event failed: %s', type(error).__name__)

    def running(self, container, item):
        source, instance = container['source'], container['instance']
        started = timestamp(item['State'].get('StartedAt'))
        row = self.get(source, instance)
        if row and started and started > row['ns'] // 1000000000:
            self.put(source, instance, {})
        if source in self.docker.services.streaming:
            self.put(source, 'seen:' + instance, {'since': int(self.state.clock())})

    @staticmethod
    def verdict(row, item):
        own = number((item.get('Config') or {}).get('StopSignal', 'TERM'))
        if row.get('stop') or any(s in (2, 3, 9, 15, own) for s in row.get('signals', [])):
            return 'manual'
        finished = timestamp(item['State'].get('FinishedAt'))
        if 'die' in row and finished is not None and finished <= row['die'] <= finished + 60:
            return 'crash'
        return 'unknown'

    async def check(self, container, item):
        source, instance = container['source'], container['instance']
        current = self.get(source, instance)
        verdict = self.verdict(current, item)
        if verdict != 'unknown':
            return verdict
        finished = timestamp(item['State'].get('FinishedAt'))
        if finished is None:
            return 'unknown'
        # The live stream may have missed the entire run. Replay only this
        # instance, from the last observed event or the beginning of the run.
        seen = self.get(source, 'seen:' + instance).get('since', 0)
        since = seen if 0 < seen < finished else timestamp(item['State'].get('StartedAt')) or 0
        try:
            history = await self.docker.read(self.docker.source(source), 'events', '--since', str(since),
                                             '--until', str(int(self.state.clock())), '--filter', 'type=container',
                                             '--filter', 'container=' + instance, '--format', EVENT_FORMAT, timeout=5)
            lines = history.splitlines()
            if len(lines) >= 256:
                return 'unknown'
            for line in lines:
                event, identity, ns, sig = line.split('|')
                if identity != instance or not ns.isdecimal():
                    return 'unknown'
                if event in ('start', 'stop', 'kill', 'die'):
                    self.receive(source, line)
            return self.verdict(self.get(source, instance), item)
        except Exception as error:
            LOG.warning('Docker event history unavailable: %s', type(error).__name__)
            return 'unknown'
