"""Shared AI project folders and their optional saved names."""
import asyncio
import json
from pathlib import Path

from .codex_chat import folder, one_line
from .errors import ApiError, bad

LIMIT = 64


class Projects:
    def __init__(self, state, files, chat):
        self.state, self.files, self.chat = state, files, chat

    def stored(self, key):
        row = self.state.one('SELECT value FROM meta WHERE key=?', key)
        return json.loads(row[0]) if row else {}

    def merge(self, threads):
        result = {}

        def include(raw):
            try:
                path = folder(self.files, raw)
            except (ApiError, OSError):
                return None
            return result.setdefault(Path(path), dict(folder=path, name=None, saved=False, updated=None, branch=None))

        for thread in threads:
            row = include(thread['folder'])
            if row is not None and (row['updated'] is None or thread['updated'] > row['updated']):
                row.update(updated=thread['updated'], branch=thread['branch'])
        for path in self.stored('claude_remote'):
            include(path)
        for path, name in self.stored('ai_projects').items():
            row = include(path)
            if row is not None:
                row.update(name=name, saved=True)
        return sorted(result.values(), key=lambda row: (
            row['updated'] is None, -(row['updated'] or 0),
            row['saved'] if row['updated'] is None else False, row['folder']))

    async def listing(self):
        try:
            async with asyncio.timeout(8):
                threads = await self.chat.recent_projects()
        except (ApiError, OSError, TimeoutError):
            threads = []
        return {'projects': await asyncio.to_thread(self.merge, threads)}

    def change(self, data):
        if data.keys() - {'folder', 'name', 'saved'} or type(data.get('saved')) is not bool:
            raise bad('Choose a folder and whether to save it')
        name = data.get('name')
        if name is not None:
            one_line(name, 80)
        path = folder(self.files, data.get('folder'))
        with self.state.write():
            saved = self.stored('ai_projects')
            previous = next((key for key in saved if Path(key) == Path(path)), None)
            if data['saved']:
                if previous is None and len(saved) >= LIMIT:
                    raise ApiError(409, 'project_limit', 'Too many saved projects')
                old = saved.pop(previous, None)
                saved[path] = name if 'name' in data else old
            else:
                saved.pop(previous, None)
            self.state.db.execute("INSERT OR REPLACE INTO meta VALUES ('ai_projects',?)", (json.dumps(saved),))
