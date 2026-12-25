import asyncio
import io
import json
import os
import re
import sys
import tempfile
import time
import unittest
from contextlib import asynccontextmanager, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from pitocore.__main__ import main
from pitocore.config import Config
from pitocore.errors import ApiError
from pitocore.files import WindowsFiles
from pitocore.state import State


@asynccontextmanager
async def audit(*args):
    yield


class ScrollbackTests(unittest.TestCase):
    def test_limits_and_utf8_boundary(self):
        from pitocore.terminal_windows import MAX_BYTES, Scrollback

        buffer = Scrollback()
        buffer.append(b'line\n' * 5000 + b'end')
        self.assertEqual(buffer.data.count(b'\n'), 4999)
        self.assertTrue(buffer.data.endswith(b'end'))
        buffer.append('ệ'.encode() * MAX_BYTES)
        self.assertLessEqual(len(buffer.data), MAX_BYTES)
        self.assertGreater(buffer.start, 0)
        self.assertEqual(buffer.data.decode().strip('ệ'), '')


@unittest.skipUnless(sys.platform == 'win32', 'Uses Windows NTFS and ConPTY')
class WindowsTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        from pitocore.files import extended

        temporary = self.enterContext(tempfile.TemporaryDirectory(dir=extended(Path.cwd())))
        self.temp = Path(temporary[4:])
        self.root = self.temp / 'root'
        self.root.mkdir()
        self.files = WindowsFiles(Config(self.temp / 'private', roots=(self.root,)))

    def drive_fixture(self):
        drive = self.temp / 'extra drive'
        drive.mkdir()
        self.drives = [drive]
        self.enumerate = self.enterContext(patch('pitocore.files.fixed_drives', side_effect=lambda: tuple(self.drives)))
        self.config = Config(drive / 'Private Core Data', roots=(self.root,))
        self.state = State(self.config.data_dir)
        self.addCleanup(self.state.close)
        self.files = WindowsFiles(self.config, self.state.all_drives)
        return drive

    async def test_only_fixed_drive_letters_are_selected(self):
        from pitocore.files import fixed_drives

        types = {'B:\\': 2, 'C:\\': 3, 'D:\\': 4, 'E:\\': 5, 'F:\\': 6, 'G:\\': 1, 'H:\\': 3}
        with (patch('pitocore.files.logical_drives', return_value=0b11111110),
              patch('pitocore.files.drive_type', side_effect=types.__getitem__)):
            self.assertEqual(fixed_drives(), (Path('C:/'), Path('H:/')))

    async def test_cli_updates_running_roots_and_keeps_settings(self):
        drive = self.drive_fixture()
        settings = self.temp / 'config.toml'
        original = (f'data_dir = "{self.config.data_dir.as_posix()}"\n'
                    f'roots = ["{self.root.as_posix()}"]\n')
        settings.write_text(original, encoding='utf-8')
        self.enterContext(patch.dict(os.environ, {'PITOCORE_CONFIG': str(settings)}))

        def command(*args):
            with redirect_stdout(io.StringIO()) as output:
                self.assertEqual(main(['drives', *args]), 0)
            return output.getvalue().strip()

        self.assertEqual(command(), 'All drives: off')
        self.assertEqual(json.loads(command('--app')), {'all': False, 'places': [str(self.root)]})
        self.enumerate.assert_not_called()
        path = drive / 'fixture.txt'
        path.write_text('outside the configured root', encoding='utf-8')
        with self.assertRaises(ApiError) as error:
            self.files.text(str(path))
        self.assertEqual(error.exception.code, 'outside')
        self.assertEqual(command('on'), 'All drives: on')
        self.drives[:0] = [self.root, self.root]
        self.assertEqual(json.loads(command('--app')), {'all': True, 'places': [str(self.root), str(drive)]})
        self.assertEqual(self.files.text(str(path))['text'], path.read_text())
        self.drives.remove(drive)
        self.assertEqual(self.files.places(), [str(self.root)])
        with self.assertRaises(ApiError):
            self.files.text(str(path))
        self.drives.append(drive)
        self.assertEqual(self.files.resolve(str(path)), path)
        with self.files.staging(str(drive), 'new.txt', False) as staged:
            staged[-1].write(b'fixture')
            self.assertEqual(command('off'), 'All drives: off')
            with self.assertRaises(ApiError) as error:
                self.files.finish_upload(staged, 'new.txt')
            self.assertEqual(error.exception.code, 'outside')
        with self.assertRaises(ApiError):
            self.files.text(str(path))
        self.assertFalse((drive / 'new.txt').exists())
        self.assertEqual(settings.read_text(encoding='utf-8'), original)
        configured = WindowsFiles(Config(self.config.data_dir, roots=(drive,)), self.state.all_drives)
        self.assertEqual(configured.places(), [str(drive)])
        self.assertEqual(configured.resolve(str(path)), path)

    async def test_protected_paths_and_sensitive_names_under_a_drive(self):
        import _winapi
        import ctypes as ct
        from ctypes import wintypes as wt

        from pitocore.files import KERNEL, windows_function

        drive = self.drive_fixture()
        self.state.set_all_drives(True)
        profile = drive / 'Users' / 'Another user'
        profile.mkdir(parents=True)
        (profile / '.ENV').write_text('fake')
        with self.assertRaises(ApiError) as protected:
            self.files.text(str(profile / '.ENV'))
        self.assertEqual(protected.exception.code, 'sensitive')
        self.assertEqual(self.files.text(str(profile / '.ENV'), True)['text'], 'fake')

        settings = drive / 'Roaming' / 'PitoCORE' / 'core'
        settings.mkdir(parents=True)
        (settings / 'config.toml').write_text('port = 8765')
        alternate = drive / 'Alternate settings'
        alternate.mkdir()
        (alternate / 'config.toml').write_text('port = 8765')
        settings_alias = drive / 'settings-alias'
        _winapi.CreateJunction(str(alternate), str(settings_alias))
        local = drive / 'Local'
        setup = local / 'PitoCORE' / 'windows-setup'
        setup.mkdir(parents=True)
        (setup / 'setup.json').write_text('{}')
        override = settings_alias / 'config.toml'
        self.enterContext(patch.dict(os.environ, {'APPDATA': str(drive / 'Roaming'), 'LOCALAPPDATA': str(local),
                                                 'PITOCORE_CONFIG': str(override)}))
        self.files = WindowsFiles(self.config, self.state.all_drives)
        recycle = drive / '$Recycle.Bin'
        recycle.mkdir()
        staging = drive / '.PITOCORE-fixture.PART'
        staging.touch()
        protected_paths = [self.config.data_dir / 'pitocore.db', settings / 'config.toml',
                           alternate / 'config.toml', override, setup / 'setup.json', recycle, staging]
        for path in protected_paths:
            for spelling in (str(path), str(path).swapcase(), path.as_posix(), '\\\\?\\' + str(path)):
                with self.subTest(path=path.name), self.assertRaises(ApiError):
                    self.files.resolve(spelling, reveal=True)
        get_short = windows_function(KERNEL, 'GetShortPathNameW', wt.DWORD, wt.LPCWSTR, wt.LPWSTR, wt.DWORD)
        buffer = ct.create_unicode_buffer(32768)
        for path in protected_paths:
            length = get_short(str(path), buffer, len(buffer))
            if 0 < length < len(buffer):
                with self.assertRaises(ApiError):
                    self.files.resolve(buffer.value, reveal=True)
        listed = {entry['name'] for entry in self.files.list(str(drive), reveal=True)['entries']}
        self.assertTrue({self.config.data_dir.name, recycle.name, staging.name}.isdisjoint(listed))
        self.assertEqual(self.files.list(str(settings.parent))['entries'], [])

    async def test_drive_and_configured_roots_cannot_be_moved_or_deleted(self):
        drive = self.drive_fixture()
        self.state.set_all_drives(True)
        for root in (self.root, drive):
            with self.assertRaises(ApiError) as error:
                self.files.move(str(root), str(self.temp), 'renamed')
            self.assertEqual(error.exception.code, 'denied')
            with self.assertRaises(ApiError) as error:
                self.files.trash(str(root))
            self.assertEqual(error.exception.code, 'unsupported')
            self.assertTrue(root.is_dir())

    async def test_denied_child_does_not_break_listing_or_search_limits(self):
        from pitocore.files import windows_open

        drive = self.drive_fixture()
        self.state.set_all_drives(True)
        denied_child = drive / 'Unavailable'
        denied_child.mkdir()
        for name in ('sample-a.txt', 'sample-b.txt'):
            (drive / name).touch()

        def checked(path, *args, **kwargs):
            if path == denied_child:
                raise PermissionError('fixture')
            return windows_open(path, *args, **kwargs)

        with patch('pitocore.files.windows_open', side_effect=checked):
            with self.assertRaises(ApiError) as error:
                self.files.list(str(denied_child))
            self.assertEqual(error.exception.code, 'denied')
            self.assertEqual(len(self.files.list(str(drive))['entries']), 3)
            with patch('pitocore.files.LIST_LIMIT', 2):
                listing = self.files.list(str(drive))
                self.assertTrue(listing['more'])
                self.assertEqual(len(listing['entries']), 2)
            search = self.files.search(str(drive), 'sample', limit=1)
            self.assertEqual(len(search['entries']), 1)
            self.assertTrue(search['more'])
            self.assertEqual(self.files.search(str(drive), 'sample', seconds=-1), {'entries': [], 'more': True})

    async def test_files_list_search_save_move_and_upload(self):
        file = self.root / 'Tiếng Việt.txt'
        file.write_bytes(b'old\r\n')
        preview = self.files.text(str(file))
        self.assertEqual(self.files.save(str(file), preview['version'], 'new')['text'], 'new\r\n')
        with self.assertRaises(ApiError) as stale:
            self.files.save(str(file), preview['version'], 'lost')
        self.assertEqual(stale.exception.code, 'version_changed')
        folder = Path(self.files.mkdir(str(self.root), 'Folder')['path'])
        moved = self.files.move(str(file), str(folder), 'new.txt')
        self.assertEqual(moved['path'], str(folder / 'new.txt'))

        async def data():
            yield b'example'

        upload = await self.files.upload(str(folder), 'new.txt', data())
        self.assertEqual(upload['name'], 'new (2).txt')
        with self.files.download(upload['path'], False) as (_, stream, _):
            self.assertEqual(stream.read(), b'example')
        self.assertEqual(len(self.files.search(str(self.root), 'new')['entries']), 2)
        self.assertEqual(self.files.list(str(folder))['parent'], str(self.root))

    async def test_reparse_short_names_special_names_and_private_paths(self):
        import _winapi

        outside = self.temp / 'outside'
        outside.mkdir()
        (outside / 'outside.txt').write_text('fixture')
        junction = self.root / 'junction'
        _winapi.CreateJunction(str(outside), str(junction))
        self.assertEqual(self.files.search(str(self.root), 'outside')['entries'], [])
        with self.assertRaises(ApiError):
            self.files.text(str(junction / 'outside.txt'))
        artifact = self.root / 'plain.txt'
        artifact.write_text('fixture')
        self.assertEqual(self.files.text(str(artifact).lower())['text'], 'fixture')
        for path in (r'C:plain.txt', r'\\?\C:\plain.txt', r'\\.\C:\plain.txt', r'\\host\share\plain.txt',
                     str(artifact) + ':stream', str(artifact) + ' ', str(artifact) + '.', str(self.root / 'NUL.txt')):
            with self.subTest(path=path), self.assertRaises(ApiError):
                self.files.text(path)
        profile = self.root / 'User Data'
        profile.mkdir()
        secret = profile / 'sample.txt'
        secret.write_text('fixture')
        with self.assertRaises(ApiError) as error:
            self.files.text(str(secret))
        self.assertEqual(error.exception.code, 'sensitive')
        self.assertEqual(self.files.text(str(secret), True)['text'], 'fixture')
        alias = self.root / 'alias.txt'
        os.link(secret, alias)
        with self.assertRaises(ApiError):
            self.files.text(str(alias))
        with self.assertRaises(ApiError) as error:
            self.files.trash(str(artifact))
        self.assertEqual(error.exception.code, 'unsupported')
        self.assertTrue(artifact.exists())

    async def test_long_readonly_and_locked_files(self):
        import ctypes as ct
        from ctypes import wintypes as wt

        from pitocore.files import KERNEL, close_handle, extended, windows_function

        long = self.root
        for index in range(6):
            long = Path(self.files.mkdir(str(long), f'{index}-' + 'long-directory-' * 4)['path'])
        file = long / 'fixture.txt'
        with open(extended(file), 'wb') as handle:
            handle.write(b'locked fixture')
        self.assertGreater(len(str(file)), 260)
        original = self.files.text(str(file))
        os.chmod(extended(file), 0o444)
        try:
            with self.assertRaises(ApiError):
                self.files.save(str(file), original['version'], 'should not replace')
        finally:
            os.chmod(extended(file), 0o666)
        get_short_name = windows_function(KERNEL, 'GetShortPathNameW', wt.DWORD, wt.LPCWSTR, wt.LPWSTR, wt.DWORD)
        alias_path = self.root / 'Long fixture name.txt'
        alias_path.touch()
        buffer = ct.create_unicode_buffer(32768)
        written = get_short_name(str(alias_path), buffer, len(buffer))
        if 0 < written < len(buffer) and Path(buffer.value) != alias_path:
            with self.assertRaises(ApiError):
                self.files.text(buffer.value)
        locked = self.root / 'locked.txt'
        locked.write_bytes(b'temp')
        create = windows_function(KERNEL, 'CreateFileW', wt.HANDLE, wt.LPCWSTR, wt.DWORD, wt.DWORD,
                                  wt.LPVOID, wt.DWORD, wt.DWORD, wt.HANDLE)
        lock = create(str(locked), 0x80000000, 0, None, 3, 0, None)
        self.assertNotEqual(lock, wt.HANDLE(-1).value)
        try:
            with self.assertRaises(ApiError):
                self.files.text(str(locked))
        finally:
            close_handle(lock)

    async def test_metrics_sample_reports_host_cost(self):
        import psutil

        from pitocore.metrics import Metrics

        metrics = Metrics(30)
        durations, cpu = [], []
        for _ in range(5):
            start, started_cpu = time.perf_counter(), time.process_time()
            now, row, processes = metrics.measure()
            durations.append((time.perf_counter() - start) * 1000)
            cpu.append((time.process_time() - started_cpu) * 1000)
            metrics.record(now, row, processes)
        print(f'Windows metrics: {len(psutil.pids())} PIDs, {len(processes)} sampled; '
              f'wall ms {sorted(round(n, 1) for n in durations)}; CPU ms {sorted(round(n, 1) for n in cpu)}')
        self.assertLess(sorted(durations)[2], 250, 'Median Windows metrics sample must stay below 250 ms')
        self.assertTrue(row['os'].startswith('Windows '))
        self.assertIsNone(row['temperature'])
        self.assertGreater(len(processes), 0)

    async def test_two_conpty_sessions_reconnect_resize_and_end(self):
        import psutil

        from pitocore.terminal_windows import TerminalWindows

        terminal = TerminalWindows(self.files)
        self.addAsyncCleanup(terminal.close)
        first = await terminal.create('first', str(self.root), 'powershell')
        second = await terminal.create('second', str(self.root), 'cmd')
        self.assertEqual(len(await terminal.sessions()), 2)
        session = first['id']

        async def collect(client, *expected):
            output = bytearray()
            async with asyncio.timeout(12):
                while not all(marker in output for marker in expected):
                    output.extend(await client.read())
            return bytes(output)

        async with terminal.client(session, 112, 32) as client:
            await client.write(
                '[Console]::WriteLine("PITO-" + [string]([char]7879)); '
                '[Console]::WriteLine("SIZE-" + $Host.UI.RawUI.WindowSize.Width)\r'.encode()
            )
            await collect(client, 'PITO-ệ'.encode(), b'SIZE-112')
            await client.write('[Console]::WriteLine("Tiếng " + "Việt")\r'.encode())
            await collect(client, 'Tiếng Việt'.encode())
        async with terminal.client(session, 88, 24) as client:
            await collect(client, 'Tiếng Việt'.encode())
            await client.write(
                b"$child = Start-Process -PassThru -NoNewWindow powershell.exe "
                b"-ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 60'; "
                b'[Console]::WriteLine("PITO-" + "PID=" + $child.Id)\r'
            )
            async with asyncio.timeout(12):
                output = bytearray()
                while not (match := re.search(rb'PITO-PID=(\d+)', output)):
                    output.extend(await client.read())
            descendant = psutil.Process(int(match[1]))
        async with terminal.client(second['id'], 80, 24) as client:
            await client.write((f'"{sys.executable}" -c "print(chr(7879) + chr(116))"\r').encode())
            await collect(client, 'ệt'.encode())
        await terminal.end(session, 'first', audit)
        await asyncio.to_thread(descendant.wait, 5)
        self.assertEqual([row['id'] for row in await terminal.sessions()], [second['id']])
