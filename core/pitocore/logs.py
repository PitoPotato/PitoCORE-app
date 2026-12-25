"""Bounded reads from Docker and the user journal. No persistent log cache."""
import asyncio
import re
import time
from collections import deque
from datetime import datetime

from .errors import ApiError, bad

ERROR = re.compile(r'\b(error|err|fatal|exception|panic|failed|critical)\b', re.I)
WARNING = re.compile(r'\b(warn|warning|deprecated)\b', re.I)
ANSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
MIB = 1024 * 1024


def options(query):
    ids = list(dict.fromkeys(key for group in query.getall('id', []) for key in group.split(',')))
    search, level = query.get('search', ''), query.get('level')
    try:
        lines = int(query.get('lines', 500))
        since = int(query.get('since', 0))
        until = int(query.get('until', int(time.time()) + 1))
    except ValueError:
        raise bad('Expected integer log limits and Unix seconds') from None
    if (not 1 <= len(ids) <= 30 or any(not key or len(key) > 512 for key in ids)
            or len(search) > 256 or level not in (None, 'error', 'warning', 'other')
            or not 1 <= lines <= 5000 or not 0 <= since < until <= 2**35):
        raise bad('Invalid log filters')
    return dict(ids=ids, since=since, until=until, lines=lines, search=search.casefold(), level=level)


async def collect(services, ids, since, until, lines, search='', level=None):
    gate = asyncio.Semaphore(4)
    limit = min(4 * MIB, 24 * MIB // len(ids))
    errors, results = {}, {}
    cut, dropped = False, 0

    async def read(key):
        nonlocal cut, dropped
        try:
            async with gate, asyncio.timeout(6):
                source, name = services._parse(key)
                if source:
                    instance = await services._instance(source, name)
                    code, raw = await services._docker(source, 'logs', '--timestamps', '--since', str(since),
                                                       '--until', str(until), '--', instance, limit=limit, tail=True)
                else:
                    code, raw = await services.run('journalctl', '--user', '--no-pager', '-o', 'short-iso-precise',
                                                   '-u', name, '--since', f'@{since}', '--until', f'@{until}',
                                                   limit=limit, tail=True)
                if code:
                    raise ApiError(502, 'logs_failed', 'Log unavailable')
                if len(raw.encode()) >= limit - 4:
                    cut = True
                rows = deque(maxlen=lines)
                for line in raw.split('\n'):
                    stamp, _, text = ANSI.sub('', line).partition(' ')
                    if not stamp or search and search not in text.casefold():
                        continue
                    try:
                        at = datetime.fromisoformat(stamp).timestamp()
                    except (ValueError, OverflowError, OSError):
                        continue
                    if not since <= at < until:
                        continue
                    severity = 'error' if ERROR.search(text) else 'warning' if WARNING.search(text) else 'other'
                    if level and severity != level:
                        continue
                    if len(rows) == lines:
                        dropped += 1
                    if len(text) > 8192:
                        cut = True
                    rows.append(dict(id=key, time=at, text=text[:8192], level=severity))
                results[key] = rows
        except (ApiError, OSError, TimeoutError) as error:
            errors[key] = error.code if isinstance(error, ApiError) else 'logs_failed'
            cut = True

    try:
        async with asyncio.timeout(18):
            await asyncio.gather(*(read(key) for key in ids))
    except TimeoutError:
        cut = True
        for key in ids:
            if key not in results:
                errors.setdefault(key, 'timeout')
    merged = sorted((r for group in results.values() for r in group), key=lambda r: r['time'])
    size, start = 0, len(merged)
    for row in reversed(merged[-lines:]):
        size += len(row['text'].encode()) + len(row['id'].encode()) + 80
        if size > 4 * MIB:
            break
        start -= 1
    dropped += start
    return dict(rows=merged[start:], errors=errors, cut=cut or dropped > 0, dropped=dropped)


async def live(ws, services, filters, authorize):
    # Disjoint, closed seconds let up to 30 sources share four readers.
    async def listen():
        async for _ in ws:
            pass

    async def send():
        now = int(time.time())
        start = min(now, filters.get('since') or now)
        while True:
            await asyncio.sleep(2)
            await authorize()
            end = int(time.time())
            if end <= start:
                continue
            page = await collect(services, **(filters | dict(since=start, until=end, lines=min(filters['lines'], 500))))
            start = end
            await authorize()
            await asyncio.wait_for(ws.send_json(page | {'until': end}), 4)

    tasks = [asyncio.create_task(f()) for f in (listen, send)]
    try:
        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
