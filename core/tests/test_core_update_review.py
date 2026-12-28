import asyncio
import json
import sys
import tempfile
from contextlib import nullcontext
from pathlib import Path
from unittest import IsolatedAsyncioTestCase, TestCase, skipUnless
from unittest.mock import AsyncMock, MagicMock, patch

import test_core_watch
from pitocore import updater
from pitocore.config import Config
from pitocore.errors import ApiError
from pitocore.http import CORE
from pitocore.updates import QUEUE_GRACE, RECOVERY_SECONDS, RELEASE_SCAN_SECONDS, Updates, add_release, releases
from pitocore.watch import DEFAULTS
from test_core_auth import CoreTest
from test_core_updates import release


class UpdateJobTests(CoreTest):
    async def test_running_job_returns_conflict_and_update_blocks_new_jobs(self):
        core = self.client.server.app[CORE]
        core.updates.windows = False
        release(self.root / 'inbox')
        add_release(core.updates.root, self.root / 'inbox')
        device = await self.register(('view', 'control', 'terminal'))
        headers = await self.sign_in(device)
        await self.unlock(device, headers)
        wait = asyncio.Event()

        async def work(_):
            await wait.wait()
            return 0, ''

        job = core.jobs.submit(None, 'backup', 'fixture', None, work, key=('backup',))
        task = core.jobs.tasks[job['id']]
        with patch.object(core.updates, 'problem', AsyncMock(return_value=None)), \
                patch.object(core.updates, '_launch', AsyncMock()) as launch:
            result = await self.request('POST', '/updates/core', 409, headers=headers, json={'version': '9.0.0'})
            self.assertEqual(result['error']['code'], 'jobs_running')
            launch.assert_not_called()
            wait.set()
            await task
            await self.request('POST', '/updates/core', 202, headers=headers, json={'version': '9.0.0'})
            with self.assertRaisesRegex(ApiError, 'Wait for the core update'):
                core.jobs.submit(None, 'backup', 'fixture', None, work, key=('backup',))

    @skipUnless(sys.platform in ('linux', 'win32'), 'Uses file locks shared by core and updater')
    def test_worker_rejects_running_job_before_touching_venv(self):
        folder = self.config.data_dir / 'updates'
        folder.mkdir()
        updater.write(folder / 'job.json', {'wheel': 'fixture.whl'})
        updater.record(folder, 'updating', 'queued')
        with updater.job_gate(folder, exclusive=False), patch.object(updater, 'apply') as apply:
            updater.main(folder, 'apply')
        apply.assert_not_called()
        self.assertEqual(updater.status(folder)['error'], updater.JOBS_RUNNING)

        updater.record(folder, 'updating', 'queued')

        def at_restart(*_):
            with self.assertRaises(BlockingIOError), updater.job_gate(folder, exclusive=False):
                self.fail('A job acquired the gate during an update')

        with patch.object(updater, 'apply', side_effect=at_restart) as apply:
            updater.main(folder, 'apply')
        apply.assert_called_once()


class UpdateMaintenanceTests(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.enterContext(patch('pitocore.app_update.WindowsDesktop.registry', return_value=None))
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.now = 1000
        self.runner = AsyncMock(return_value=(0, 'LoadState=not-found\nActiveState=inactive\n'))
        self.updates = Updates(Config(self.root), AsyncMock(), MagicMock(), runner=self.runner,
                               clock=lambda: self.now, wall=lambda: self.now)
        self.updates.windows = False
        self.folder = self.updates.folder
        self.folder.mkdir()

    async def test_recovery_at_poll_post_and_interval_and_queued_grace(self):
        self.updates.jobs.tasks = {}
        for trigger in ('get', 'post', 'periodic'):
            with self.subTest(trigger=trigger), patch.object(self.updates, '_platform_problem', return_value=None), \
                    patch.object(self.updates, 'problem', AsyncMock(return_value=None)), \
                    patch.object(self.updates, '_launch', AsyncMock()) as launch:
                self.now += RECOVERY_SECONDS
                updater.write(self.folder / 'status.json', {'state': 'updating', 'step': 'queued', 'queued': self.now})
                await self.updates.get()
                launch.assert_not_called()
                self.now += max(QUEUE_GRACE, RECOVERY_SECONDS)
                if trigger == 'get':
                    await self.updates.get()
                elif trigger == 'post':
                    with self.assertRaisesRegex(ApiError, 'already running'):
                        await self.updates.start('9.0.0', 'fixture')
                else:
                    await self.updates.recover_periodic()
                launch.assert_awaited_once_with('recover')

    async def test_recovery_preserves_live_unit_and_cleans_resolved_workspace(self):
        self.updates.jobs.tasks = {}
        scratch = self.root / '.pitocore-update-fixture'
        scratch.mkdir()
        wheel = self.folder / 'fixture.whl'
        wheel.touch()
        updater.write(self.folder / 'job.json', {'wheel': wheel.name})
        updater.record(self.folder, 'updating', 'install', scratch=str(scratch))
        self.runner.return_value = (0, 'LoadState=loaded\nActiveState=deactivating\n')
        with patch.object(self.updates, '_platform_problem', return_value=None), \
                patch.object(self.updates, '_launch', AsyncMock()) as launch:
            await self.updates.recover()
            launch.assert_not_called()
            self.runner.return_value = (1, '')  # An unavailable manager is not proof of a dead unit.
            await self.updates.recover()
            launch.assert_not_called()
            self.runner.return_value = (0, 'LoadState=not-found\nActiveState=inactive\n')
            await self.updates.recover()
            launch.assert_awaited_once_with('recover')
            updater.record(self.folder, 'rolled_back', 'finished', scratch=str(scratch))
            await self.updates.recover()
        self.assertFalse(scratch.exists())
        self.assertFalse(wheel.exists())
        self.assertIsNone(updater.status(self.folder)['scratch'])

    async def test_updates_get_scans_when_the_release_directory_changes(self):
        with patch('pitocore.updates.releases', wraps=releases) as scan:
            await self.updates.scan()
            self.now += RELEASE_SCAN_SECONDS - 1
            await self.updates.scan()
            self.assertEqual(scan.call_count, 1)
            self.now += 1
            await self.updates.scan()
            self.assertEqual(scan.call_count, 2)
            await self.updates.get()
            self.assertEqual(scan.call_count, 2)
            release(self.root / 'inbox')
            add_release(self.updates.root, self.root / 'inbox')
            before_get = scan.call_count  # Publishing scans once for retention.
            self.assertEqual((await self.updates.get())['core']['available'], '9.0.0')
            await self.updates.scan()
            self.assertEqual(scan.call_count, before_get + 1)

    async def test_windows_problem_requires_matching_setup_and_live_task(self):
        self.updates.windows = True
        with patch.object(self.updates, '_platform_problem', return_value=None), \
                patch.object(self.updates, '_windows_install') as setup, \
                patch.object(updater, 'windows_task') as task:
            setup.side_effect = FileNotFoundError
            self.assertEqual((await self.updates.get())['core']['problem'], 'windows_setup_required')
            setup.side_effect = ValueError
            self.assertEqual(await self.updates.problem(), 'windows_setup_mismatch')
            task.assert_not_called()
            setup.side_effect = None
            task.return_value = ''
            self.assertEqual(await self.updates.problem(), 'windows_task_required')
            task.side_effect = ValueError
            self.assertEqual(await self.updates.problem(), 'windows_setup_mismatch')
            task.side_effect = None
            task.return_value = 'fixture-task-instance'
            self.assertIsNone(await self.updates.problem())


class RestartTimingTests(TestCase):
    def test_start_window_begins_after_old_pid_exits(self):
        elapsed = 0

        def sleep(seconds):
            nonlocal elapsed
            elapsed += seconds

        def process():
            if elapsed < 75:
                return (123, 'old')
            return (0, None) if elapsed < 115 else (456, 'new')

        response = MagicMock()
        response.read.return_value = json.dumps({'api': 1, 'machine_id': 'fixture'}).encode()
        opener = MagicMock()
        opener.open.return_value = nullcontext(response)
        job = {'config': '/nonexistent-fixture/config.toml', 'port': 8765, 'machine': 'fixture'}
        with patch.object(updater, 'process', process), patch.object(updater, 'build_opener', return_value=opener):
            updater.health(job, 123, clock=lambda: elapsed, sleep=sleep)
        self.assertEqual(elapsed, 125)
        opener.open.assert_called_once()

    def test_waiting_for_the_old_pid_has_a_limit(self):
        elapsed = 0

        def sleep(seconds):
            nonlocal elapsed
            elapsed += seconds

        with patch.object(updater, 'process', return_value=(123, 'old')):
            with self.assertRaisesRegex(ValueError, 'previous core process did not stop'):
                updater.health({}, 123, clock=lambda: elapsed, sleep=sleep)
        self.assertEqual(elapsed, updater.STOP_WINDOW)


class WatchReviewTests(IsolatedAsyncioTestCase):
    asyncSetUp = test_core_watch.WatchTests.asyncSetUp
    kinds = test_core_watch.WatchTests.kinds

    async def test_null_temperature_does_not_block_other_alerts(self):
        sample = {'temperature': None, 'cpu': 99, 'ram': {'percent': 99},
                  'disks': [{'mount': '/fixture', 'percent': 99}]}
        await self.watch.sample(sample)
        self.now += DEFAULTS['minutes'] * 60
        await self.watch.sample(sample)
        self.assertEqual(await self.kinds(), {'cpu', 'ram', 'disk'})

    async def test_job_can_leave_a_container_intentionally_stopped(self):
        instance = 'a' * 64
        row = {'id': 'docker:fixture:db', 'instance': instance}
        item = {'State': {'Status': 'exited', 'StartedAt': '2026-01-01', 'ExitCode': 137}}
        async with self.watch.intentional_stop('fixture', [instance]):
            await self.watch.containers('fixture', [(row, item)], DEFAULTS)
            self.now += 120
            await self.watch.containers('fixture', [(row, item)], DEFAULTS)
            self.assertEqual(await self.kinds(), set())
        await self.watch.containers('fixture', [(row, item)], DEFAULTS)
        self.now += 120
        await self.watch.containers('fixture', [(row, item)], DEFAULTS)
        self.assertEqual(await self.kinds(), set())
        await self.watch.containers('fixture', [(row, {'State': {'Status': 'running'}})], DEFAULTS)
        await self.watch.containers('fixture', [(row, item)], DEFAULTS)
        self.now += 31
        await self.watch.containers('fixture', [(row, item)], DEFAULTS)
        self.assertEqual(await self.kinds(), {'container_stopped'})
