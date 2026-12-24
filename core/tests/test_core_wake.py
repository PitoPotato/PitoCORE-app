import socket
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from pitocore import wake
from pitocore.errors import ApiError


class WakeTests(unittest.IsolatedAsyncioTestCase):
    async def test_inventory_is_shared_until_it_expires(self):
        import asyncio

        now = [1]
        service = wake.Wake(clock=lambda: now[0])
        rows = [{'name': 'fixture'}]
        with patch.object(wake, 'inventory', return_value=(rows, [])) as scan:
            self.assertEqual(await asyncio.gather(*(service.adapters() for _ in range(8))), [rows] * 8)
            now[0] = 60
            self.assertEqual(await service.adapters(), rows)
            scan.assert_called_once()
            now[0] = 61
            self.assertEqual(await service.adapters(), rows)
            self.assertEqual(scan.call_count, 2)

    async def test_packets_only_use_up_physical_private_networks(self):
        def ip(address, mask='255.255.255.0'):
            return SimpleNamespace(family=socket.AF_INET, address=address, netmask=mask)

        addresses = {
            'physical': [ip('10.23.1.10'), ip('10.23.1.20'), ip('100.64.1.1'), ip('169.254.1.2')],
            'tailscale': [ip('10.23.2.1')],
            'docker': [ip('10.23.3.1')],
            'disconnected': [ip('10.23.4.1')],
        }
        rows = [('physical', 9, '02:00:00:00:00:01', True, True),
                ('disconnected', 8, '02:00:00:00:00:02', True, False)]
        with (patch.object(wake.psutil, 'net_if_addrs', return_value=addresses),
              patch.object(wake, 'physical_adapters', return_value=rows),
              patch.object(wake.socket, 'socket') as constructor,
              patch.object(wake.sys, 'platform', 'linux')):
            connection = constructor.return_value.__enter__.return_value
            inventory, destinations = wake.inventory()
            self.assertEqual([row['up'] for row in inventory], [False, True])
            self.assertEqual(wake.send_packet(b'\x02\x00\x00\x00\x00\x03', destinations), 1)
            connection.bind.assert_called_once_with(('10.23.1.10', 0))
            payload, _, _, address = connection.sendmsg.call_args.args
            self.assertEqual(address, ('10.23.1.255', 9))
            self.assertEqual(payload, [b'\xff' * 6 + b'\x02\x00\x00\x00\x00\x03' * 16])

    async def test_bad_input_and_global_rate_limit(self):
        now = [100]
        service = wake.Wake(clock=lambda: now[0])
        with (patch.object(wake, 'inventory', return_value=([], [])),
              patch.object(wake, 'send_packet', return_value=1) as send):
            for data in ({'mac': 'ff:ff:ff:ff:ff:ff'}, {'mac': '00:00:00:00:00:00'},
                         {'mac': '02:00:00:00:00:01', 'address': 'example.invalid'}):
                with self.assertRaises(ApiError) as error:
                    await service.send(data)
                self.assertEqual(error.exception.status, 400)
            self.assertEqual(await service.send({'mac': '02-00-00-00-00-01'}), {'sent': 1})
            with self.assertRaises(ApiError) as error:
                await service.send({'mac': '02-00-00-00-00-02'})
            self.assertEqual(error.exception.status, 429)
            now[0] += 10
            self.assertEqual(await service.send({'mac': '02-00-00-00-00-02'}), {'sent': 1})
            self.assertEqual(send.call_count, 2)
