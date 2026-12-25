import asyncio
import unittest
from unittest.mock import AsyncMock, Mock, patch

from multidict import MultiDict

from pitocore import logs
from pitocore.errors import ApiError


class Logs(unittest.IsolatedAsyncioTestCase):
    async def test_live_sends_the_exclusive_cursor_even_for_empty_pages(self):
        sent = asyncio.Event()
        page = {}

        class Socket:
            async def __aiter__(self):
                await sent.wait()
                return
                yield

            async def send_json(self, data):
                page.update(data)
                sent.set()

        with patch.object(logs, 'collect', AsyncMock(return_value={'rows': []})) as collect, \
                patch.object(logs, 'time', Mock(time=Mock(side_effect=[10, 12]))):
            await asyncio.wait_for(logs.live(Socket(), Mock(), {'lines': 500, 'since': 7}, AsyncMock()), 4)
            self.assertEqual((collect.await_args.kwargs['since'], collect.await_args.kwargs['until']), (7, 12))
        self.assertEqual(page, {'rows': [], 'until': 12})

    async def test_filters_before_limit_and_errors(self):
        services = Mock()
        services._parse.side_effect = [('local', 'one'), (None, 'unit'), ApiError(404, 'missing', 'missing')]
        services._instance = AsyncMock(return_value='instance')
        services._docker = AsyncMock(return_value=(0, '2026-01-01T00:00:01Z ERROR Test\n' +
                                                   '2026-01-01T00:00:02Z Test ok\n' * 200))
        services.run = AsyncMock(return_value=(0, '2026-01-01T00:00:00.500000+0000 host test warning'))
        query = MultiDict([('id', 'a,b'), ('id', 'c'), ('lines', '2'), ('search', 'tESt')])
        page = await logs.collect(services, **(logs.options(query) | {'until': 2000000000, 'level': 'error'}))
        self.assertEqual(page['errors'], {'c': 'missing'})
        self.assertEqual([r['text'] for r in page['rows']], ['ERROR Test'])
        self.assertNotIn('--tail', services._docker.call_args.args)
        services._parse.side_effect = [('local', 'one'), (None, 'unit')]
        page = await logs.collect(services, ['a', 'b'], 0, 2000000000, 201)
        self.assertEqual(page['dropped'], 1)
        self.assertTrue(page['cut'])
        self.assertEqual(page['rows'][0]['id'], 'a')
        for field, value in [('id', ','.join(map(str, range(31)))), ('lines', '5001'), ('level', 'debug')]:
            with self.assertRaises(ApiError):
                logs.options(MultiDict({'id': 'a', field: value}))

    async def test_four_readers_and_cancel_on_disconnect(self):
        active = maximum = 0
        services = Mock()
        services._parse.return_value = (None, 'unit')
        async def run(*args, **kw):
            nonlocal active, maximum
            active += 1
            maximum = max(active, maximum)
            try:
                await asyncio.sleep(.01)
                return 0, '2026-01-01T00:00:00Z warning'
            finally:
                active -= 1
        services.run = run
        page = await logs.collect(services, list('abcdef'), 0, 2000000000, 20)
        self.assertEqual(maximum, 4)
        self.assertEqual(page['rows'][0]['level'], 'warning')
        entered = asyncio.Event()

        class Socket:
            async def __aiter__(self):
                await entered.wait()
                return
                yield

        async def block(*args, **kwargs):
            self.assertEqual((kwargs['since'], kwargs['until'], kwargs['lines']), (7, 12, 500))
            entered.set()
            await asyncio.sleep(20)

        with patch.object(logs, 'collect', block), patch.object(logs, 'time', Mock(time=Mock(side_effect=[10, 12]))):
            await asyncio.wait_for(logs.live(Socket(), services, {'lines': 5000, 'since': 7}, AsyncMock()), 4)
