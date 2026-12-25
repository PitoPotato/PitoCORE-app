"""Cached, independent read-only usage probes."""
import asyncio
import json
import math
import os
import re
import time
from contextlib import suppress
from datetime import UTC, datetime

from .codex_rpc import executable
from .errors import ApiError
from .process import run

USAGE_TTL = 300
CLAUDE_USAGE = re.compile(
    r'(Current session|Current week \(all models\)): ([0-9]+(?:\.[0-9]+)?)% used (?:.* )?'
    r'resets ([A-Z][a-z]{2}) ([0-9]{1,2}), ([0-9]{1,2})(?::([0-9]{2}))?(am|pm) \(UTC\)')
MONTHS = {month: number for number, month in enumerate('Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(), 1)}


def rate_window(percent, reset):
    if (type(percent) not in (int, float) or not 0 <= percent <= 100 or not math.isfinite(percent)
            or type(reset) is not int or reset < 0):
        return None
    return {'used_percent': percent, 'resets_at': reset}


def claude_windows(result, now):
    year = datetime.fromtimestamp(now, UTC).year
    windows = {}
    for line in result.splitlines():
        match = CLAUDE_USAGE.fullmatch(line)
        if not match:
            continue
        label, percent, month, day, hour, minute, meridiem = match.groups()
        if month not in MONTHS or not 1 <= int(hour) <= 12:
            continue
        hour = int(hour) % 12 + (12 if meridiem == 'pm' else 0)
        resets = []
        # Four years each way also cover leap day around a skipped century leap year.
        for candidate in range(year - 4, year + 5):
            with suppress(ValueError):
                reset = datetime(candidate, MONTHS[month], int(day), hour, int(minute or 0), tzinfo=UTC)
                resets.append(int(reset.timestamp()))
        window = rate_window(float(percent), min(resets, key=lambda reset: abs(reset - now), default=None))
        if window:
            windows['five_hour' if label == 'Current session' else 'seven_day'] = window
    return windows


class Usage:
    def __init__(self, config, state, chat, clock=time.monotonic):
        self.config, self.state, self.chat, self.clock = config, state, chat, clock
        self.readings = {name: dict(windows={}, read_at=None, state='unknown') for name in ('claude', 'codex')}
        self.tasks = {}
        self.due = {}

    def read(self):
        now = self.clock()
        for name, probe in (('claude', self.read_claude_usage), ('codex', self.read_codex_usage)):
            if (name not in self.tasks or self.tasks[name].done()) and now >= self.due.get(name, now):
                self.due[name] = now + USAGE_TTL
                self.tasks[name] = asyncio.create_task(self.poll(probe))
        return dict(self.readings)

    @staticmethod
    async def poll(probe):
        with suppress(ApiError, OSError, ValueError, RecursionError, TimeoutError):
            async with asyncio.timeout(20):
                await probe()

    async def close(self):
        for task in self.tasks.values():
            task.cancel()
        await asyncio.gather(*self.tasks.values(), return_exceptions=True)

    def record(self, name, windows):
        if windows:
            self.readings[name] = dict(windows=windows, read_at=self.state.clock(), state='known')

    def status_line(self, event):
        windows = {}
        for name in ('five_hour', 'seven_day'):
            window = event.get(name)
            if isinstance(window, dict):
                parsed = rate_window(window.get('used_percentage'), window.get('resets_at'))
                if parsed:
                    windows[name] = parsed
        self.record('claude', windows)

    async def read_claude_usage(self):
        program = await asyncio.to_thread(executable, self.config, 'claude')
        if not program:
            return
        code, output = await run(program, '-p', '/usage', '--safe-mode', '--output-format', 'json',
                                 '--no-session-persistence', '--tools', '', timeout=15, cwd=self.config.data_dir,
                                 env=dict(os.environ, TZ='UTC', DISABLE_AUTOUPDATER='1'))
        if code:
            return
        reply = json.loads(output)
        if not isinstance(reply, dict) or reply.get('is_error') is not False or not isinstance(reply.get('result'), str):
            return
        now = self.state.clock()
        windows = claude_windows(reply['result'], now)
        if windows:
            self.record('claude', windows)

    async def read_codex_usage(self):
        await self.chat.ready()
        result = await self.chat.rpc.call('account/rateLimits/read', {})
        if not isinstance(result, dict):
            return
        block = result.get('rateLimits', {})
        individual = block.get('individualLimit') if isinstance(block, dict) else None
        windows = {}
        if isinstance(block, dict):
            for position in ('primary', 'secondary'):
                window = block.get(position)
                if not isinstance(window, dict):
                    continue
                minutes = window.get('windowDurationMins')
                if type(minutes) is int and minutes > 0:
                    name = {300: 'five_hour', 10080: 'seven_day'}.get(minutes, f'{minutes}_minutes')
                    used, reset = window.get('usedPercent'), window.get('resetsAt')
                    if type(used) is int and used >= 0 and (reset is None or type(reset) is int and reset >= 0):
                        windows.setdefault(name, {'used_percent': used, 'resets_at': reset})
        if isinstance(individual, dict) and individual.get('unit') in (None, 'usd'):
            remaining = individual.get('remainingPercent')
            limit = individual.get('limit')
            if type(remaining) is int and isinstance(limit, str) and limit != 'unlimited':
                monthly = rate_window(100 - remaining, individual.get('resetsAt'))
                if monthly:
                    windows['monthly'] = monthly
        self.record('codex', windows)
