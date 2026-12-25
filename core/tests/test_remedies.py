import asyncio
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest import IsolatedAsyncioTestCase, skipUnless
from unittest.mock import AsyncMock, Mock, patch

from pitocore.alerts import Alerts
from pitocore.config import Config, DockerSource
from pitocore.docker import Docker
from pitocore.errors import ApiError
from pitocore.events import Events
from pitocore.files import Files
from pitocore.remedies import DEFAULT, Remedies, volume
from pitocore.services import Services
from pitocore.state import State
from pitocore.watch import DEFAULTS, Watch

ID = 'docker:local:web'
INSTANCE = 'a' * 64


class RemediesTest(IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.now = 4000000
        clock = lambda: self.now
        self.state = State(self.root, clock)
        self.addCleanup(self.state.close)
        self.events = Events(None)
        self.alerts = Alerts(self.state, self.events, clock)
        self.source = DockerSource('local', 'unix:///fixture', True)
        config = Config(self.root, docker=(self.source,))
        self.files = Files(config)
        self.runner = AsyncMock(return_value=(0, ''))
        self.services = Services(config, self.runner)
        self.docker = Docker(self.services, self.files, self.events, self.state)
        self.watch = Watch(self.state, self.alerts, self.docker, clock)
        self.fix = self.watch.remedies = Remedies(self.watch, self.files, None)
        self.row = dict(id=ID, instance=INSTANCE, name='web', source='local', can_control=True, protected=False)
        self.item = dict(State=dict(Status='exited', ExitCode=1, StartedAt='1970-02-15T00:00:00Z',
                                   FinishedAt='1970-02-16T07:06:40Z'),
                         HostConfig=dict(RestartPolicy=dict(Name='no')))
        self.inventory = [(self.row, self.item)]
        self.docker.inventory = AsyncMock(return_value=self.inventory)
        self.services._instance = AsyncMock(return_value=INSTANCE)

    async def enable(self, **more):
        await self.fix.configure(dict(id=ID, enabled=True, **more))

    async def drain(self):
        await asyncio.gather(*list(self.docker.jobs.tasks.values()))

    async def check(self, **changes):
        await self.watch.containers('local', self.inventory, DEFAULTS | changes)
        await self.drain()

    async def test_watch_default_ignore_ambiguous_policy_job_intentional(self):
        await self.check()
        self.now += 31
        await self.check()
        self.assertFalse(self.fix.data['disk']['enabled'])
        await self.enable()
        await self.check(ignore=[ID])
        self.event('stop')
        self.event('die')
        for code in [0, 1, 137, 143]:
            self.item['State']['ExitCode'] = code
            await self.check(required=[ID])
            self.now += 40
            await self.check(required=[ID])
        self.item['State'].update(ExitCode=137)
        self.item['HostConfig']['RestartPolicy']['Name'] = 'always'
        await self.check(required=[ID])
        self.item['HostConfig']['RestartPolicy']['Name'] = 'no'
        self.docker.jobs.claim('local', ('project', 'app'), 'other')
        await self.check(required=[ID])
        self.docker.jobs.targets.clear()
        await self.watch.stopped('local', [INSTANCE])
        await self.check(required=[ID])
        self.runner.assert_not_called()

    async def test_rights_confirm_and_replacement(self):
        self.services.sources['local'] = DockerSource('local', '', False)
        with self.assertRaises(ApiError) as caught:
            await self.enable()
        self.assertEqual(caught.exception.code, 'read_only')
        self.services.sources['local'] = self.source
        self.services.config = Config(self.root, protected={ID})
        with self.assertRaises(ApiError) as caught:
            await self.enable(confirm='other')
        self.assertEqual(caught.exception.code, 'confirm_name')
        await self.enable(confirm='web')
        self.item['State'].update(Status='running', Health={'Status': 'unhealthy'})
        self.services._instance.return_value = 'b' * 64
        await self.check()
        self.runner.assert_not_called()

    async def test_attempts_persist_give_up_and_recover(self):
        await self.enable()
        self.event('die')
        self.runner.return_value = 1, ''
        await self.check()
        self.now += 31
        start = self.now
        for offset, count in [(0, 1), (119, 1), (120, 2), (599, 2), (600, 3), (4800, 3)]:
            self.now = start + offset
            self.fix = self.watch.remedies = Remedies(self.watch, self.files, None)
            await self.check()
            self.assertEqual(self.runner.call_count, count)
        self.assertEqual(self.runner.call_args.args[-3:], ('start', '--', INSTANCE))
        self.assertEqual([r['kind'] for r in await self.alerts.active()].count('remedy_failed'), 1)
        self.item['State']['Status'] = 'running'
        await self.check()
        self.now += 60
        await self.check()
        self.assertFalse(await self.alerts.active())
        self.assertEqual(self.state.audits(1)[0]['device'], 'remedy')

    async def first_minute_exit(self, manual):
        await self.enable()
        self.fix.rules[ID]['times'] = [self.now - 601, self.now - 481]
        self.item['State'].update(Status='running', Health={'Status': 'unhealthy'})
        await self.check()
        self.item['State']['Health']['Status'] = 'healthy'
        await self.check()
        self.now += 30
        if manual:
            self.event('kill', 'TERM')
        self.event('die')
        self.item['State']['Status'] = 'exited'
        await self.check()
        self.assertEqual(self.runner.call_count, 1)
        events = [r for r in await self.alerts.recent(10) if r['kind'] == 'remedy_container']
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]['data']['attempt'], 3)
        self.assertEqual(any(r['kind'] == 'remedy_failed' for r in await self.alerts.active()), not manual)
        return events[0]['data']['result'], events[0]['level']

    async def test_manual_stop_during_verification(self):
        self.assertEqual(await self.first_minute_exit(True), ('manual', 'info'))

    async def test_crash_during_verification(self):
        self.assertEqual(await self.first_minute_exit(False), ('failed', 'warning'))

    async def test_success_and_legacy_message(self):
        await self.enable()
        self.item['HostConfig']['RestartPolicy']['Name'] = 'unless-stopped'
        self.item['RestartCount'] = 4
        self.item['State'].update(Status='running', Health={'Status': 'unhealthy'})
        await self.check()
        self.assertEqual(self.runner.call_args.args[-3:], ('restart', '--', INSTANCE))
        self.item['State']['Health']['Status'] = 'healthy'
        await self.check()
        self.now += 59
        await self.check()
        self.assertNotIn('last', self.fix.rules[ID])
        self.now += 1
        await self.check()
        result = (await self.alerts.recent(1))[0]
        self.assertEqual(result['data']['result'], 'running')
        self.assertEqual(result['message'], 'web: automatic fix running')
        self.assertEqual(result['since'], result['ended'])

    def event(self, action, sig=''):
        self.ns = getattr(self, 'ns', self.now * 10**9) + 1
        self.services.container_event('local', f'{action}|{INSTANCE}|{self.ns}|{sig}')

    async def test_signals_and_exit_codes(self):
        await self.enable()
        for code in (0, 1, 137, 143):
            self.item['State']['ExitCode'] = code
            for kind, sig in [('stop', ''), ('kill', '15'), ('kill', 'KILL'), ('kill', 'INT'),
                              ('kill', '3'), ('kill', 'SIGUSR2')]:
                self.item['Config'] = {'StopSignal': 'SIGUSR2'}
                self.event('start')
                self.event(kind, sig)
                self.event('die')
                await self.check()
                self.now += 31
                await self.check()
        self.runner.assert_not_called()
        self.event('start')
        self.event('kill', 'HUP')
        self.event('kill', '10')
        self.event('die')
        await self.check()
        self.assertEqual(self.runner.call_args.args[-3:], ('start', '--', INSTANCE))

    async def test_listener_records_stop_until_next_start_across_core_restart(self):
        connected = asyncio.Event()
        changed = Mock()

        async def stream(*args, **kwargs):
            self.assertIn('event=kill', args)
            self.assertIn('{{.Actor.ID}}', args[-1])
            for n, (kind, sig) in enumerate([('kill', 'TERM'), ('die', '')]):
                kwargs['on_line'](f'{kind}|{INSTANCE}|{4000000000000000 + n}|{sig}')
            connected.set()
            await asyncio.Future()
        self.runner.side_effect = stream
        listener = asyncio.create_task(self.services.watch_docker(self.source, changed))
        try:
            await asyncio.wait_for(connected.wait(), 2)
            evidence = Remedies(self.watch, self.files, None).evidence
            self.assertEqual(await evidence.check(self.row, self.item), 'manual')
            self.services.container_event('local', f'start|{INSTANCE}|4000000000000002|')
            self.assertEqual(evidence.get('local', INSTANCE), {})
        finally:
            listener.cancel()
            await asyncio.gather(listener, return_exceptions=True)

    async def test_replay_unknown_manual_and_crash(self):
        await self.enable()
        await self.check()
        self.now += 31
        self.docker.read = AsyncMock(side_effect=OSError())
        with self.assertLogs('pitocore.remedy_events'):
            await self.check()
        self.assertEqual(self.fix.rules[ID]['last']['result'], 'unknown')
        self.assertIn('--until', self.docker.read.call_args.args)
        self.assertIn('--since', self.docker.read.call_args.args)
        die = f'die|{INSTANCE}|4000000000000001|'
        self.docker.read = AsyncMock(return_value=f'kill|{INSTANCE}|4000000000000000|15\n' + die)
        await self.check()
        self.runner.assert_not_called()
        self.fix.evidence.put('local', INSTANCE, {})
        self.docker.read.return_value = die
        await self.check()
        self.assertEqual(self.runner.call_args.args[-3:], ('start', '--', INSTANCE))

    async def test_own_restart_can_retry(self):
        await self.enable()
        self.item['State'].update(Status='running', Health={'Status': 'unhealthy'})

        async def fail(*args, **kwargs):
            if args[-3] == 'start':
                return 1, ''
            self.event('kill', '15')
            self.event('die')
            self.event('stop')
            self.item['State']['Status'] = 'exited'
            return 1, ''
        self.runner.side_effect = fail
        await self.check()
        await self.check()
        self.now += 120
        await self.check()
        self.now += 480
        await self.check()
        self.assertEqual(self.runner.call_count, 3)

    async def test_three_brief_recoveries_raise_failure(self):
        await self.enable()
        self.item['State']['Status'] = 'running'
        for at in (0, 120, 600):
            self.now = 4000000 + at
            self.item['State']['Health'] = {'Status': 'unhealthy'}
            await self.check()
            self.item['State']['Health'] = {'Status': 'healthy'}
            await self.check()
            self.now += 60
            await self.check()
        self.item['State']['Health'] = {'Status': 'unhealthy'}
        await self.check()
        self.assertIn('remedy_failed', [r['kind'] for r in await self.alerts.active()])
        self.assertEqual(self.runner.call_count, 3)

    async def test_watch_survives_both_exceptions(self):
        self.fix.observe = self.fix.sample = AsyncMock(side_effect=ValueError('private fixture'))
        with self.assertLogs('pitocore.watch') as lines:
            await self.check()
            await self.watch.sample(dict(cpu=0, ram={'percent': 0}, disks=[dict(mount='/', percent=98)], temperature=[]))
        self.assertEqual(len(lines.output), 2)
        self.assertNotIn('private fixture', str(lines.output))
        self.assertIn('disk', [r['kind'] for r in await self.alerts.active()])

    async def test_disk_limits_order_and_cooldown(self):
        for value in (True, 49, 100):
            with self.assertRaises(ApiError):
                await self.fix.configure({'disk': DEFAULT | dict(limit=value)})
        rule = DEFAULT | dict(enabled=True, build_cache=True, dangling_images=True, trash=True)
        await self.fix.configure({'disk': rule})
        self.fix.location = AsyncMock(return_value=3)
        self.fix.trash.scan = Mock()
        self.enterContext(patch('pitocore.remedies.volume', return_value=3))
        readings = [90, 80, 90, 81, 81, 76]
        self.enterContext(patch('pitocore.remedies.psutil.disk_usage',
                                side_effect=[SimpleNamespace(percent=n, free=100-n) for n in readings]))

        async def sample(percent):
            await self.fix.sample({'disks': [dict(mount='/fixture', percent=percent)]})
            await self.drain()

        for n in (86, 85, 90):
            await sample(n)
        self.runner.assert_not_called()
        await sample(90)
        self.assertEqual(self.runner.call_count, 1)
        self.now += 21599
        await sample(90)
        self.assertEqual(self.runner.call_count, 1)
        self.now += 1
        await sample(90)
        commands = [call.args[3:] for call in self.runner.call_args_list]
        self.assertEqual(commands, [(tool, 'prune', '--force', '--filter', 'until=168h')
                                    for tool in ('builder', 'builder', 'image')])
        for args in commands:
            self.assertFalse({'volume', 'volumes', '--all', '-a'} & set(args))
        self.fix.trash.scan.assert_called_once_with(3, True)
        self.assertEqual(self.fix.data['result']['freed'], 14)

    @skipUnless(sys.platform == 'linux', 'Linux descriptor-relative desktop trash')
    async def test_shared_trash_receipt_age_disk_and_replacement(self):
        from pitocore.trash import discard
        from pitocore.files import directory
        self.state.run('CREATE TABLE backup_repositories (kind TEXT, location TEXT)')
        home = self.root / 'Trash'
        with directory(self.root) as fd:
            for name in ('own', 'foreign', 'changed'):
                path = self.root / name
                path.write_text('test')
                original = path.stat()
                discard(path, fd, name, home, None if name == 'foreign' else
                        lambda *args: self.fix.trash.record(original, *args))
        folder = home / 'files'
        (folder / 'changed').write_text('replaced')
        mount = volume(self.root)
        closed = self.root / 'closed'
        closed.mkdir(mode=0)
        self.assertEqual(volume(closed), mount)
        self.assertEqual(self.fix.trash.scan(mount, True)['count'], 0)
        self.now += 31 * 86400
        self.assertEqual(self.fix.trash.scan(mount + 1, True)['count'], 0)
        self.assertEqual(self.fix.trash.scan()['count'], 1)
        self.assertTrue((folder / 'own').exists())
        self.assertEqual(self.fix.trash.scan(mount, True)['count'], 1)
        self.assertEqual(sorted(p.name for p in folder.iterdir()), ['changed', 'foreign'])
