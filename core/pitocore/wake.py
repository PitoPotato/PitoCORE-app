"""Discover physical adapters and send rate-limited local Wake-on-LAN packets."""
import asyncio
import ipaddress
import os
import re
import socket
import struct
import sys
import time
from pathlib import Path

import psutil

from .errors import ApiError, bad
from .process import run

PRIVATE = tuple(map(ipaddress.IPv4Network, ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')))
MAC = re.compile(r'[0-9a-f]{2}([:-])(?:[0-9a-f]{2}\1){4}[0-9a-f]{2}', re.I)


def mac_bytes(value):
    if not isinstance(value, str) or not MAC.fullmatch(value):
        raise bad('Use a six-byte MAC address')
    address = bytes.fromhex(value.replace(':', '').replace('-', ''))
    if address[0] & 1 or not any(address):
        raise bad('Use a unicast MAC address')
    return address


def windows_adapters():
    import ctypes as ct
    from ctypes import wintypes as wt

    from .files import windows_function

    class Row(ct.Structure):
        _fields_ = [('luid', ct.c_uint64), ('index', wt.ULONG), ('guid', ct.c_byte * 16),
                    ('name', wt.WCHAR * 257), ('description', wt.WCHAR * 257),
                    ('length', wt.ULONG), ('mac', ct.c_ubyte * 32), ('permanent', ct.c_ubyte * 32),
                    ('mtu', wt.ULONG), ('kind', wt.ULONG), ('media', wt.ULONG * 5),
                    ('flags', ct.c_ubyte), ('status', wt.ULONG), ('other_status', wt.ULONG * 2),
                    ('network_guid', ct.c_byte * 16), ('connection', wt.ULONG), ('counters', ct.c_uint64 * 20)]

    class Table(ct.Structure):
        _fields_ = [('count', wt.ULONG), ('first', Row)]

    dll = ct.WinDLL('iphlpapi')
    get = windows_function(dll, 'GetIfTable2', wt.DWORD, ct.POINTER(ct.c_void_p))
    free = windows_function(dll, 'FreeMibTable', None, ct.c_void_p)
    pointer = ct.c_void_p()
    if get(ct.byref(pointer)):
        return []
    try:
        table = Table.from_address(pointer.value)
        rows = (Row * table.count).from_address(pointer.value + Table.first.offset)
        return [(row.name, row.index, bytes(row.mac[:6]).hex(':'), row.kind == 6, row.status == 1)
                for row in rows if row.flags & 1 and row.kind in (6, 71) and row.length == 6]
    finally:
        free(pointer)


def physical_adapters(addresses):
    if sys.platform == 'win32':
        return windows_adapters()
    if sys.platform != 'linux':
        return []
    stats = psutil.net_if_stats()
    rows = []
    for name, values in addresses.items():
        path = Path('/sys/class/net') / name
        if not (path / 'device').exists():
            continue
        try:
            # A physical WWAN or point-to-point adapter does not carry Ethernet broadcasts.
            if (path / 'type').read_text().strip() != '1':
                continue
            index = socket.if_nametoindex(name)
        except OSError:
            continue
        for address in values:
            if address.family == psutil.AF_LINK:
                wired = not ((path / 'wireless').exists() or (path / 'phy80211').exists())
                rows.append((name, index, address.address, wired, name in stats and stats[name].isup))
                break
    return rows


def inventory():
    addresses = psutil.net_if_addrs()
    rows, destinations = [], set()
    for name, index, mac, wired, up in physical_adapters(addresses):
        try:
            mac = mac_bytes(mac).hex(':')
        except ApiError:
            continue
        rows.append(dict(name=name, mac=mac, wired=wired, up=up))
        if not up:
            continue
        for value in addresses.get(name, ()):
            if value.family != socket.AF_INET or not value.netmask:
                continue
            try:
                interface = ipaddress.IPv4Interface(f'{value.address}/{value.netmask}')
            except ValueError:
                continue
            network = interface.network
            if network.prefixlen < 31 and any(network.subnet_of(private) for private in PRIVATE):
                destinations.add((index, value.address, str(network.broadcast_address)))
    return sorted(rows, key=lambda row: row['name']), sorted(destinations)


def windows_send(connection, packet, index, source, destination):
    import ctypes as ct
    from ctypes import wintypes as wt

    from .files import windows_function

    class Buffer(ct.Structure):
        _fields_ = [('length', wt.ULONG), ('data', wt.LPVOID)]

    class PacketInfo(ct.Structure):
        _fields_ = [('length', ct.c_size_t), ('level', ct.c_int), ('kind', ct.c_int),
                    ('address', ct.c_ubyte * 4), ('index', wt.ULONG)]

    class Message(ct.Structure):
        _fields_ = [('address', wt.LPVOID), ('address_length', ct.c_int), ('buffers', ct.POINTER(Buffer)),
                    ('count', wt.DWORD), ('control', Buffer), ('flags', wt.DWORD)]

    host, port = destination
    address = ct.create_string_buffer(struct.pack('=H', socket.AF_INET) + struct.pack('!H', port)
                                      + socket.inet_aton(host) + bytes(8))
    content = ct.create_string_buffer(packet)
    payload = Buffer(len(packet), ct.addressof(content))
    source_address = (ct.c_ubyte * 4).from_buffer_copy(socket.inet_aton(source))
    info = PacketInfo(ct.sizeof(PacketInfo), socket.IPPROTO_IP, 19, source_address, index)  # IP_PKTINFO
    message = Message(ct.addressof(address), 16, ct.pointer(payload), 1,
                      Buffer(ct.sizeof(info), ct.addressof(info)), 0)
    send = windows_function(ct.WinDLL('ws2_32'), 'WSASendMsg', ct.c_int, ct.c_size_t, ct.POINTER(Message),
                            wt.DWORD, ct.POINTER(wt.DWORD), wt.LPVOID, wt.LPVOID)
    sent = wt.DWORD()
    if send(connection.fileno(), ct.byref(message), 0, ct.byref(sent), None, None) or sent.value != len(packet):
        raise OSError('Winsock could not send the wake packet on the selected interface')


def send_packet(address, destinations):
    packet = b'\xff' * 6 + address * 16
    sent = 0
    attempted = set()
    for index, source, broadcast in destinations:
        key = index, broadcast
        if key in attempted:
            continue
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as connection:
                connection.settimeout(0.25)
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
                connection.bind((source, 0))
                if sys.platform == 'linux':
                    selector = struct.pack('=I4s4s', index, socket.inet_aton(source), b'\0' * 4)
                    connection.sendmsg([packet], [(socket.IPPROTO_IP, getattr(socket, 'IP_PKTINFO', 8), selector)],
                                       0, (broadcast, 9))
                elif sys.platform == 'win32':
                    windows_send(connection, packet, index, source, (broadcast, 9))
                else:
                    continue
                attempted.add(key)
                sent += 1
        except OSError:
            continue
    if not sent:
        raise ApiError(503, 'wake_unavailable', 'No eligible local IPv4 network could send a wake packet')
    return sent


class Wake:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.next_send = float('-inf')
        self.network_until = float('-inf')
        self.network = []
        self.network_lock = asyncio.Lock()

    async def adapters(self):
        async with self.network_lock:
            if self.clock() >= self.network_until:
                try:
                    self.network, _ = await asyncio.to_thread(inventory)
                except (OSError, psutil.Error):
                    self.network = []
                self.network_until = self.clock() + 60
            return self.network

    async def send(self, data):
        if set(data) != {'mac'}:
            raise bad('Supply only the target MAC address')
        mac = mac_bytes(data['mac'])
        now = self.clock()
        if now < self.next_send:
            raise ApiError(429, 'wake_rate', 'Wait ten seconds before sending another wake packet')
        self.next_send = now + 10
        _, destinations = await asyncio.to_thread(inventory)
        sent = await asyncio.to_thread(send_packet, mac, destinations)
        return {'sent': sent}


async def screen():
    for variable in ('ProgramW6432', 'ProgramFiles', 'ProgramFiles(x86)', 'LOCALAPPDATA'):
        if not (folder := os.environ.get(variable)):
            continue
        base = Path(folder)
        if variable == 'LOCALAPPDATA':
            base /= 'Programs'
        executable = base / 'RustDesk' / 'rustdesk.exe'
        if not executable.is_file():
            continue
        try:
            code, output = await run(str(executable), '--get-id', timeout=4, limit=4096)
        except ApiError:
            return {'installed': True, 'id': None}
        value = output.strip()
        return {'installed': True, 'id': value if not code and re.fullmatch(r'[A-Za-z0-9_-]{3,64}', value) else None}
    return {'installed': False, 'id': None}
