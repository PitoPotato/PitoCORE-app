import asyncio
import hashlib
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from pitocore.config import Config
from pitocore.files import TEXT_LIMIT, Files
from pitocore.state import State
from test_core_auth import CoreTest


class FileTests(CoreTest):
    def settings(self):
        return Config(self.root / 'private', roots=(self.root,), max_upload_mb=1)

    def app_options(self):
        self.enterContext(patch.dict(os.environ, {'XDG_DATA_HOME': str(self.root / 'xdg')}))
        return {}

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.device = await self.register()
        self.headers = await self.sign_in(self.device)
        await self.unlock(self.device, self.headers)
        self.docs = self.root / 'docs'
        self.docs.mkdir()

    async def file_request(self, route, name=None, expected=200, **params):
        return await self.request('GET', '/files/' + route, expected, headers=self.headers,
                                  params={'path': str(self.docs / name if name else self.docs), **params})

    async def test_paths_reveal_and_audit(self):
        (self.docs / '.env').write_text('synthetic', encoding='utf-8')
        (self.docs / 'notes.txt').write_text('Ghi chú', encoding='utf-8')
        await self.file_request('text', '../docs/notes.txt', 400)
        await self.file_request('list', '../private', 400)
        await self.request('GET', '/files/list', 403, headers=self.headers, params={'path': str(self.config.data_dir)})
        (self.docs / 'signing.DPAPI').write_text('synthetic', encoding='utf-8')
        await self.file_request('text', 'signing.DPAPI', 403)
        (self.docs / 'signing.DPAPI').unlink()
        await self.file_request('text', '.env', 403)
        self.assertEqual((await self.file_request('text', '.env', reveal='true'))['text'], 'synthetic')
        entries = (await self.file_request('list'))['entries']
        self.assertEqual([entry['name'] for entry in entries], ['.env', 'notes.txt'])
        self.assertEqual((entries[0]['kind'], entries[0]['sensitive'], entries[0]['blocked']),
                         ('file', True, 'sensitive'))
        self.assertIsNone(entries[1]['blocked'])
        entries = (await self.file_request('search', q='env'))['entries']
        self.assertEqual(entries, [])
        audit = await self.request('GET', '/audit', headers=self.headers)
        self.assertEqual(audit['entries'][0]['action'], 'files.reveal')
        self.assertNotIn('synthetic', str(audit))

    async def test_download_ranges_and_attachment(self):
        file = self.docs / 'sample.txt'
        file.write_bytes(b'0123456789')
        for span, expected, data in ((None, 200, b'0123456789'), ('bytes=2-4', 206, b'234'),
                                     ('bytes=-3', 206, b'789'), ('bytes=5-', 206, b'56789'),
                                     ('bytes=10-', 416, None), ('bytes=0-2,4-5', 416, None),
                                     ('bytes=-0', 416, None)):
            headers = dict(self.headers, Range=span) if span else self.headers
            response = await self.client.get('/api/v1/files/content', params={'path': str(file)}, headers=headers)
            self.assertEqual(response.status, expected, span)
            if data is not None:
                self.assertEqual(await response.read(), data)
                self.assertTrue(response.headers['Content-Disposition'].startswith('attachment'))
                self.assertEqual(response.headers['X-Content-Type-Options'], 'nosniff')
            else:
                self.assertEqual(response.headers['Content-Range'], 'bytes */10')
                self.assertEqual((await response.json())['error']['code'], 'bad_range')

    async def upload(self, name, data, expected=201):
        return await self.request('PUT', '/files/content', expected, headers=self.headers,
                                  params={'path': str(self.docs), 'name': name}, data=data)

    async def save(self, path, version, text, expected=200, **fields):
        return await self.request('PUT', '/files/text', expected, headers=self.headers,
                                  json={'path': str(path), 'version': version, 'text': text, **fields})

    async def test_two_editors_share_a_version_but_only_one_can_save(self):
        file = self.docs / 'edit.txt'
        file.write_bytes(b'first\r\nsecond')
        version = (await self.file_request('text', file.name))['version']
        self.assertEqual(version, hashlib.sha256(file.read_bytes()).hexdigest())
        other = await self.sign_in(self.device)
        await self.unlock(self.device, other)
        replies = await asyncio.gather(*(
            self.client.put('/api/v1/files/text', headers=headers,
                            json={'path': str(file), 'version': version, 'text': f'{word}\nsecond\n'})
            for headers, word in ((self.headers, 'one'), (other, 'two'))
        ))
        decoded = [await response.json() for response in replies]
        self.assertEqual(sorted(response.status for response in replies), [200, 409])
        winner = next(index for index, response in enumerate(replies) if response.status == 200)
        self.assertEqual(file.read_bytes(), (b'one' if winner == 0 else b'two') + b'\r\nsecond')
        self.assertEqual(decoded[winner]['version'], hashlib.sha256(file.read_bytes()).hexdigest())
        self.assertEqual(decoded[1 - winner]['error']['code'], 'version_changed')
        file.unlink()
        await self.save(file, decoded[winner]['version'], 'deleted', 409)
        self.assertFalse(file.exists())

    async def test_cut_text_cannot_be_saved_and_full_size_text_can(self):
        file = self.docs / 'limit.txt'
        old = b'a' * TEXT_LIMIT + b'b'
        file.write_bytes(old)
        cut = await self.file_request('text', file.name)
        self.assertTrue(cut['cut'])
        self.assertIsNone(cut['version'])
        await self.save(file, hashlib.sha256(old).hexdigest(), 'overwrite', 409)
        self.assertEqual(file.read_bytes(), old)
        file.write_bytes(old[:-1])
        full = await self.file_request('text', file.name)
        result = await self.request('PUT', '/files/text', headers=dict(self.headers, **{'Content-Type': 'text/plain'}),
                                    params={'path': str(file), 'version': full['version']}, data=b'b' * TEXT_LIMIT)
        self.assertFalse(result['cut'])
        self.assertEqual(file.read_bytes(), b'b' * TEXT_LIMIT)

    async def test_process_exit_before_replace_leaves_original_bytes(self):
        file = self.docs / 'edit.txt'
        file.write_bytes(b'original')
        version = (await self.file_request('text', file.name))['version']
        script = """
from pathlib import Path
import os, sys
from pitocore.config import Config
from pitocore.files import Files

def exit_before_replace(temp, name, *, src_dir_fd, dst_dir_fd):
    fd = os.open(temp, os.O_RDONLY | getattr(os, 'O_BINARY', 0), dir_fd=src_dir_fd)
    assert os.read(fd, 100) == b'replacement'
    os.close(fd)
    os._exit(23)

path = Path(sys.argv[1])
os.replace = exit_before_replace
Files(Config(path.parent / 'private', roots=(path.parent,))).save(str(path), sys.argv[2], 'replacement')
"""
        proc = await asyncio.to_thread(subprocess.run, [sys.executable, '-c', script, str(file), version],
                                       capture_output=True, timeout=5)
        self.assertEqual(proc.returncode, 23, proc.stderr.decode(errors='replace'))
        self.assertEqual(file.read_bytes(), b'original')
        self.assertEqual([item['name'] for item in (await self.file_request('list'))['entries']
                          if not item['blocked']], [file.name])
        self.assertEqual(len(list(self.docs.glob('.pitocore-*.part'))), 1)

    async def test_rename_move_and_save_reveal_with_no_clobber_and_audit(self):
        source, destination = self.docs / '.env', self.docs / 'destination'
        source.write_bytes(b'mixed\r\nlines\n')
        destination.mkdir()
        existing = destination / 'taken'
        existing.mkdir()

        async def move(expected, **fields):
            return await self.request('PATCH', '/files/item', expected, headers=self.headers,
                                      json={'path': str(source), **fields})

        version = (await self.file_request('text', source.name, reveal='true'))['version']
        await self.save(source, version, 'no', 403)
        await self.save(source, version, 'new\nlines', reveal=True)
        self.assertEqual(source.read_bytes(), b'new\r\nlines\n')
        await move(403, name='renamed')
        await move(409, name='taken', folder=str(destination), reveal=True)
        self.assertTrue(existing.is_dir())
        await move(200, name='renamed', reveal=True)
        source = self.docs / 'renamed'
        await move(403, folder=str(destination), name='.env')
        await move(200, folder=str(destination))
        self.assertFalse(source.exists())
        self.assertEqual((destination / source.name).read_bytes(), b'new\r\nlines\n')
        source = self.root
        await move(403, name='root-renamed')
        audit = (await self.request('GET', '/audit', headers=self.headers))['entries']
        self.assertIn(('files.move', 'exists'), [(row['action'], row['result']) for row in audit])
        self.assertIn(('files.save', 'ok'), [(row['action'], row['result']) for row in audit])
        self.assertNotIn('new\r\nlines', str(audit))

    @unittest.skipUnless(sys.platform == 'linux', 'Linux directory descriptors, symlinks and Unix mode bits')
    async def test_edit_link_keeps_mode_and_changes_refuse_swapped_parent(self):
        target = self.docs / 'target.txt'
        link = self.docs / 'link.txt'
        target.write_bytes(b'original')
        target.chmod(0o754)
        link.symlink_to(target)
        version = (await self.file_request('text', link.name))['version']
        edited = await self.save(link, version, 'update')
        self.assertEqual(target.read_bytes(), b'update')
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o754)
        self.assertTrue(link.is_symlink())
        with tempfile.TemporaryDirectory() as outside:
            unsafe = Path(outside) / target.name
            unsafe.write_bytes(b'untouched')
            original = Files.resolve

            def resolve(files, raw, reveal=False):
                path = original(files, raw, reveal)
                if path == target:
                    self.docs.rename(self.root / 'original-docs')
                    self.docs.symlink_to(outside, target_is_directory=True)
                return path

            for change in ('save', 'move', 'trash'):
                with self.subTest(change=change), patch.object(Files, 'resolve', resolve):
                    if change == 'save':
                        await self.save(link, edited['version'], 'blocked', 403)
                    elif change == 'move':
                        await self.request('PATCH', '/files/item', 403, headers=self.headers,
                                           json={'path': str(target), 'name': 'blocked.txt'})
                    else:
                        await self.request('DELETE', '/files/item', 403, headers=self.headers,
                                           params={'path': str(target)})
                self.docs.unlink()
                (self.root / 'original-docs').rename(self.docs)
                self.assertEqual(unsafe.read_bytes(), b'untouched')
                self.assertEqual(target.read_bytes(), b'update')
                self.assertFalse((Path(outside) / 'blocked.txt').exists())

    @unittest.skipUnless(sys.platform == 'linux', 'Unix write permissions and descriptor-relative trash')
    async def test_read_only_folder_preserves_file_after_failed_changes(self):
        if os.geteuid() == 0:
            self.skipTest('Root bypasses the folder write permission bits')
        file = self.docs / 'readonly.txt'
        file.write_bytes(b'original')
        version = (await self.file_request('text', file.name))['version']
        self.docs.chmod(0o555)
        self.addCleanup(self.docs.chmod, 0o755)
        with patch.dict(os.environ, {'XDG_DATA_HOME': str(self.root / 'xdg')}):
            await self.save(file, version, 'blocked', 403)
            await self.request('PATCH', '/files/item', 403, headers=self.headers,
                               json={'path': str(file), 'name': 'cannot-move'})
            await self.request('DELETE', '/files/item', 403, headers=self.headers, params={'path': str(file)})
        self.assertEqual(file.read_bytes(), b'original')
        self.assertEqual(list(self.docs.iterdir()), [file])

    @unittest.skipUnless(sys.platform == 'linux', 'Linux renameat2 and freedesktop home trash')
    async def test_home_trash_collision_reveal_and_private_directories(self):
        file = self.docs / '.env'
        file.write_bytes(b'delete me')
        xdg = self.root / 'xdg'
        home = xdg / 'Trash'
        with patch.dict(os.environ, {'XDG_DATA_HOME': str(xdg)}):
            await self.request('DELETE', '/files/item', 403, headers=self.headers, params={'path': str(file)})
            await self.request('DELETE', '/files/item', 403, headers=self.headers, params={'path': str(self.root)})
            (home / 'files').mkdir(parents=True, mode=0o700)
            home.chmod(0o755)
            params = {'path': str(file), 'reveal': 'true'}
            await self.request('DELETE', '/files/item', 403, headers=self.headers, params=params)
            home.chmod(0o700)
            existing = home / 'files' / file.name
            existing.write_bytes(b'older file')
            await self.request('DELETE', '/files/item', 204, headers=self.headers, params=params)
            file.write_bytes(b'next file')
            await self.request('DELETE', '/files/item', 204, headers=self.headers, params=params)
        self.assertFalse(file.exists())
        self.assertEqual(existing.read_bytes(), b'older file')
        records = list((home / 'info').glob('*.trashinfo'))
        self.assertEqual(len(records), 2)
        self.assertEqual({(home / 'files' / record.stem).read_bytes() for record in records},
                         {b'delete me', b'next file'})
        await self.request('GET', '/files/text', 403, headers=self.headers,
                           params={'path': str(home / 'files' / records[0].stem), 'reveal': 'true'})
        from urllib.parse import unquote
        for record in records:
            header, path, date = record.read_text('ascii').splitlines()
            self.assertEqual((header, unquote(path)), ('[Trash Info]', f'Path={file}'))
            self.assertRegex(date, r'^DeletionDate=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d$')

    @unittest.skipUnless(sys.platform == 'linux', 'Linux mount IDs and a separate writable /dev/shm')
    async def test_foreign_trash_uses_private_trash_and_mount_relative_original(self):
        from pitocore.trash import directory, mount_id, mount_root

        shared = Path('/dev/shm')
        if not shared.is_dir() or shared.stat().st_dev == self.root.stat().st_dev:
            self.skipTest('A distinct writable /dev/shm filesystem is required')
        with tempfile.TemporaryDirectory(dir=shared) as temp:
            top = Path(temp)
            file = top / 'space #.txt'
            file.write_bytes(b'foreign')
            xdg = self.root / 'xdg'
            with directory(top) as fd:
                self.assertEqual(mount_root(mount_id(fd)), shared)
            ops = Files(Config(self.config.data_dir, roots=(top,)))
            # Use a fixture directory on the actual second disk for its mount root.
            foreign = top / f'.Trash-{os.getuid()}'
            outside = top / 'outside'
            outside.mkdir()
            foreign.symlink_to(outside, target_is_directory=True)
            with patch.dict(os.environ, {'XDG_DATA_HOME': str(xdg)}), patch('pitocore.trash.mount_root', return_value=top):
                from pitocore.errors import ApiError
                with self.assertRaises(ApiError):
                    ops.trash(str(file))
                self.assertEqual(file.read_bytes(), b'foreign')
                self.assertEqual(list(outside.iterdir()), [])
                foreign.unlink()
                ops.trash(str(file))
            self.assertFalse((xdg / 'Trash').exists())
            self.assertFalse(file.exists())
            self.assertEqual(stat.S_IMODE(foreign.stat().st_mode), 0o700)
            self.assertEqual((foreign / 'files' / file.name).read_bytes(), b'foreign')
            record = (foreign / 'info' / (file.name + '.trashinfo')).read_text('ascii')
            self.assertIn('\nPath=space%20%23.txt\n', record)

    async def test_upload_taken_name_size_and_folder(self):
        (self.docs / 'notes.txt').write_bytes(b'original')
        entry = await self.upload('notes.txt', b'new')
        self.assertEqual(entry['name'], 'notes (2).txt')
        self.assertEqual((self.docs / 'notes.txt').read_bytes(), b'original')
        self.assertEqual((self.docs / entry['name']).read_bytes(), b'new')

        async def chunks():
            for _ in range(5):
                yield b'_' * (256 * 1024)

        await self.upload('large.txt', chunks(), 413)
        self.assertEqual(sorted(p.name for p in self.docs.iterdir()), ['notes (2).txt', 'notes.txt'])
        await self.request('POST', '/files/folder', 201, headers=self.headers,
                           json={'path': str(self.docs), 'name': 'new folder'})
        self.assertTrue((self.docs / 'new folder').is_dir())

    async def test_dropped_upload_cleans_staging(self):
        url = self.client.make_url('/api/v1/files/content').with_query(path=str(self.docs), name='dropped.txt')
        _, writer = await asyncio.open_connection(url.host, url.port)

        async def wait_until(predicate):
            async with asyncio.timeout(4):
                while not predicate():
                    await asyncio.sleep(0.01)

        try:
            writer.write((f"PUT {url.raw_path_qs} HTTP/1.1\r\nHost: loopback\r\n"
                          f"Authorization: {self.headers['Authorization']}\r\n"
                          "Content-Length: 4000\r\n\r\n").encode() + b'a' * 2000)
            await writer.drain()
            await wait_until(lambda: any(self.docs.glob('.pitocore-*.part')))
        finally:
            writer.close()
            await writer.wait_closed()
        await wait_until(lambda: not list(self.docs.iterdir()))

    async def test_revoked_upload_cannot_publish(self):
        started, release = asyncio.Event(), asyncio.Event()

        async def chunks():
            yield b'a' * 65536
            started.set()
            await release.wait()
            yield b'second chunk'

        upload = asyncio.create_task(self.upload('revoked.txt', chunks(), 401))
        try:
            await asyncio.wait_for(started.wait(), 3)
            async with asyncio.timeout(3):
                while not list(self.docs.glob('.pitocore-*.part')):
                    await asyncio.sleep(0.01)
            self.assertTrue(self.state.revoke(self.device))
        finally:
            release.set()
            await upload
        self.assertEqual(list(self.docs.iterdir()), [])

    @unittest.skipUnless(sys.platform == 'linux', 'The Windows file API blocks hard links')
    async def test_hard_links_can_be_listed_searched_and_opened(self):
        original = self.docs / 'notes.txt'
        original.write_text('shared content', encoding='utf-8')
        os.link(original, self.docs / 'notes-copy.txt')
        entries = (await self.file_request('list'))['entries']
        self.assertEqual({entry['name'] for entry in entries}, {'notes.txt', 'notes-copy.txt'})
        self.assertTrue(all(entry['kind'] == 'file' and not entry['link'] and entry['blocked'] is None
                            for entry in entries))
        self.assertEqual((await self.file_request('text', 'notes-copy.txt'))['text'], 'shared content')
        found = (await self.file_request('search', q='notes'))['entries']
        self.assertEqual({entry['name'] for entry in found}, {'notes.txt', 'notes-copy.txt'})

    @unittest.skipUnless(sys.platform == 'linux', 'Checks the Linux directory resolver')
    async def test_listing_5000_files_only_resolves_the_directory(self):
        def populate():
            for index in range(5000):
                (self.docs / f'file-{index:04}.txt').touch()

        await asyncio.to_thread(populate)
        original = Path.resolve
        resolved = []

        def track(path, *args, **kwargs):
            resolved.append(path)
            return original(path, *args, **kwargs)

        with patch.object(Path, 'resolve', track):
            result = await self.file_request('list')
        self.assertEqual(len(result['entries']), 5000)
        self.assertFalse(result['more'])
        self.assertTrue(resolved)
        self.assertTrue(all(path == self.docs for path in resolved), 'Listing resolved individual regular files')

    @unittest.skipUnless(sys.platform == 'linux', 'Linux umask and SQLite companion file permissions')
    async def test_storage_is_private_and_uploads_use_the_normal_umask(self):
        umask = os.umask(0o027)
        try:
            data = self.root / 'mode-test'
            state = State(data)
            try:
                for name in ('pitocore.db', 'pitocore.db-wal', 'pitocore.db-shm'):
                    self.assertEqual(stat.S_IMODE((data / name).stat().st_mode), 0o600, name)
            finally:
                state.close()
            await self.upload('mode.txt', b'data')
            self.assertEqual(stat.S_IMODE((self.docs / 'mode.txt').stat().st_mode), 0o640)
            await self.request('POST', '/files/folder', 201, headers=self.headers,
                               json={'path': str(self.docs), 'name': 'mode-folder'})
            self.assertEqual(stat.S_IMODE((self.docs / 'mode-folder').stat().st_mode), 0o750)
        finally:
            os.umask(umask)
    @unittest.skipUnless(sys.platform == 'linux', 'Linux symlinks, FIFOs and private-directory checks')
    async def test_links_outside_sensitive_private_broken_and_pipes(self):
        with tempfile.TemporaryDirectory() as outside:
            target = Path(outside) / 'outside.txt'
            target.write_bytes(b'outside')
            (self.docs / 'outside.txt').symlink_to(target)
            (self.docs / '.env').write_bytes(b'private')
            (self.docs / 'env-alias').symlink_to('.env')
            (self.docs / 'private').symlink_to(self.config.data_dir)
            (self.docs / 'broken').symlink_to('absent')
            os.mkfifo(self.docs / 'fifo')
            await self.file_request('text', 'outside.txt', 403)
            await self.file_request('text', 'env-alias', 403)
            await self.file_request('text', 'env-alias', reveal='true')
            await self.file_request('list', 'private', 403, reveal='true')
            await self.file_request('text', 'broken', 404)
            await asyncio.wait_for(self.file_request('text', 'fifo', 403), 2)
            self.assertEqual((await self.file_request('search', q='alias'))['entries'], [])
            found = {entry['name']: entry for entry in (await self.file_request('list'))['entries']}
            self.assertEqual({name: entry['blocked'] for name, entry in found.items()},
                             {'.env': 'sensitive', 'broken': 'not_found', 'env-alias': 'sensitive',
                              'fifo': 'denied', 'outside.txt': 'outside', 'private': 'outside'})
            self.assertEqual((found['env-alias']['kind'], found['env-alias']['link'],
                              found['env-alias']['sensitive']), ('file', True, True))
            self.assertEqual(found['fifo']['kind'], 'other')
            self.assertIsNone(found['outside.txt']['size'])
            self.assertIsNone(found['outside.txt']['type'])
            revealed = {entry['name']: entry for entry in (await self.file_request('list', reveal='true'))['entries']}
            self.assertIsNone(revealed['.env']['blocked'])
            self.assertIsNone(revealed['env-alias']['blocked'])
            self.assertEqual(revealed['outside.txt']['blocked'], 'outside')

    @unittest.skipUnless(sys.platform == 'linux', 'Linux descriptor-relative symlink race protection')
    async def test_replaced_file_and_parent_are_refused(self):
        original = Files.resolve
        target = self.docs / 'victim.txt'
        with tempfile.TemporaryDirectory() as outside:
            outside_file = Path(outside) / 'victim.txt'
            outside_file.write_bytes(b'outside')
            for replace_parent in (False, True):
                target.write_bytes(b'inside')

                def resolve(files, raw, reveal=False):
                    resolved = original(files, raw, reveal)
                    if replace_parent:
                        self.docs.rename(self.root / 'moved')
                        self.docs.symlink_to(outside, target_is_directory=True)
                    else:
                        target.unlink()
                        target.symlink_to(outside_file)
                    return resolved

                with patch.object(Files, 'resolve', resolve):
                    await self.file_request('text', target.name, 403)
                if not replace_parent:
                    target.unlink()
