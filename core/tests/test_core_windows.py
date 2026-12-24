import asyncio
import os
import re
import sys
import tempfile
import time
import unittest
from contextlib import asynccontextmanager
from pathlib import Path

from pitocore.config import Config
from pitocore.errors import ApiError
from pitocore.files import WindowsFiles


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
