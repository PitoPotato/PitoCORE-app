"""Periodic host snapshots shared by all clients."""
import asyncio
import logging
import platform
import sqlite3
import sys
import time

import psutil

from .files import disk_work

PROCESS_LIMIT = 12


def windows_process_snapshot(buffer_size):
    import ctypes as ct
    from ctypes import wintypes as wt

    from .files import NT, UnicodeString, status_to_error, windows_function

    class ProcessInfo(ct.Structure):
        _fields_ = [
            ('next', wt.ULONG), ('threads', wt.ULONG), ('private_working_set', ct.c_int64),
            ('hard_faults', wt.ULONG), ('high_watermark', wt.ULONG), ('cycle_time', ct.c_uint64),
            ('created', ct.c_int64), ('user', ct.c_int64), ('kernel', ct.c_int64),
            ('image', UnicodeString), ('priority', wt.LONG), ('pid', ct.c_void_p),
            ('parent', ct.c_void_p), ('handles', wt.ULONG), ('session', wt.ULONG),
            ('key', ct.c_size_t), ('peak_virtual', ct.c_size_t), ('virtual', ct.c_size_t),
            ('faults', wt.ULONG), ('peak_working_set', ct.c_size_t), ('working_set', ct.c_size_t),
        ]

    query = windows_function(NT, 'NtQuerySystemInformation', wt.LONG, wt.ULONG, wt.LPVOID, wt.ULONG,
                             ct.POINTER(wt.ULONG))
    while buffer_size <= 64 * 1024 * 1024:
        data = ct.create_string_buffer(buffer_size)
        length = wt.ULONG()
        status = query(5, data, buffer_size, ct.byref(length))  # SystemProcessInformation
        if status == -1073741820:  # STATUS_INFO_LENGTH_MISMATCH
            buffer_size = max(buffer_size * 2, length.value + 65536)
            continue
        if status < 0:
            raise ct.WinError(status_to_error(status))
        break
    else:
        raise OSError('Windows process snapshot exceeds the buffer limit')

    start = ct.addressof(data)
    offset, size = 0, ct.sizeof(ProcessInfo)
    rows = []
    while offset + size <= length.value <= buffer_size:
        row = ProcessInfo.from_buffer(data, offset)
        # Read the counted UNICODE_STRING, which need not be NUL-terminated.
        image = ct.c_void_p.from_buffer(data, offset + ProcessInfo.image.offset + UnicodeString.text.offset).value
        if row.image.length:
            if not image or row.image.length % 2 or not start <= image <= start + length.value - row.image.length:
                break
            name = ct.wstring_at(image, row.image.length // 2)
        else:
            name = 'System Idle Process' if row.pid is None else 'System'
        rows.append(((row.pid or 0, row.created), name, row.working_set, (row.user + row.kernel) / 10_000_000))
        if not row.next:
            return rows, buffer_size
        if row.next < size:
            break
        offset += row.next
    raise OSError('Invalid Windows process snapshot')


def linux_processes():
    for process in psutil.process_iter():
        try:
            with process.oneshot():
                key = (process.pid, process.create_time())
                name = process.name()
                memory = process.memory_info().rss
                cpu = process.cpu_times()
        except psutil.Error:
            continue
        yield key, name, memory, cpu.user + cpu.system


def windows_partitions():
    import ctypes as ct
    from ctypes import wintypes as wt

    from .files import KERNEL, drive_type, windows_function

    drives = windows_function(KERNEL, 'GetLogicalDrives', wt.DWORD)()
    volume_info = windows_function(KERNEL, 'GetVolumeInformationW', wt.BOOL, wt.LPCWSTR, wt.LPWSTR, wt.DWORD,
                                   wt.LPVOID, wt.LPVOID, wt.LPVOID, wt.LPWSTR, wt.DWORD)
    for index in range(26):
        if drives & (1 << index):
            drive = f'{chr(65 + index)}:\\'
            if drive_type(drive) != 3:
                continue
            filesystem = ct.create_unicode_buffer(64)
            if volume_info(drive, None, 0, None, None, None, filesystem, len(filesystem)):
                yield drive[:2], drive, filesystem.value


def windows_name():
    import winreg

    build = sys.getwindowsversion().build
    name = 'Windows 11' if build >= 22000 else 'Windows 10'
    try:
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r'SOFTWARE\Microsoft\Windows NT\CurrentVersion') as info:
            version, _ = winreg.QueryValueEx(info, 'DisplayVersion')
            if isinstance(version, str) and version:
                return f'{name} {version}'
    except OSError:
        pass
    return f'{name} (build {build})'


class Metrics:
    def __init__(self, seconds, clock=time.monotonic, wall=time.time):
        self.seconds, self.clock, self.wall = seconds, clock, wall
        self.history_log = None
        self.on_sample = None
        self.current = None
        self.previous_cpu = None
        self.previous_processes = {}
        self.previous_at = None
        self.processes = {'cpu': [], 'ram': []}
        self.process_count = 0
        self.os = windows_name() if sys.platform == 'win32' else None
        self.process_buffer = 4 * 1024 * 1024

    def measure(self):
        cpu_times = psutil.cpu_times()
        idle = cpu_times.idle + getattr(cpu_times, 'iowait', 0)
        total = sum(cpu_times) - getattr(cpu_times, 'guest', 0) - getattr(cpu_times, 'guest_nice', 0)
        last_idle, last_total = self.previous_cpu or (idle, total)
        elapsed_cpu = total - last_total
        cpu_percent = None
        if elapsed_cpu > 0:
            busy = 100 * (1 - (idle - last_idle) / elapsed_cpu)
            cpu_percent = round(min(100, max(0, busy)), 1)
        self.previous_cpu = idle, total
        total_ram = psutil.virtual_memory()
        disks, seen = [], set()
        partitions = windows_partitions() if sys.platform == 'win32' else (
            (part.device, part.mountpoint, part.fstype) for part in psutil.disk_partitions())
        for device, mount, filesystem in partitions:
            if device in seen or device.startswith(('/dev/loop', '/dev/ram')):
                continue
            try:
                usage = psutil.disk_usage(mount)
            except OSError:
                continue
            seen.add(device)
            disks.append({'device': device, 'mount': mount, 'filesystem': filesystem,
                          'total': usage.total, 'used': usage.used, 'percent': usage.percent})
        readings = getattr(psutil, 'sensors_temperatures', dict)()
        temperature = [{'sensor': sensor, 'label': reading.label, 'celsius': reading.current}
                       for sensor, group in readings.items() for reading in group]
        if sys.platform == 'win32':
            temperature = None
        battery = getattr(psutil, 'sensors_battery', lambda: None)()
        now, timestamp = self.clock(), self.wall()
        current = {
            'ts': timestamp, 'name': platform.node(), 'os': self.os or platform.platform(),
            'uptime_seconds': max(0, int(timestamp - psutil.boot_time())),
            'cpu': cpu_percent, 'on_mains': battery.power_plugged if battery else None,
            'ram': {'total': total_ram.total, 'used': total_ram.used, 'percent': total_ram.percent},
            'disks': disks, 'temperature': temperature,
            'battery': {'percent': battery.percent, 'charging': battery.power_plugged,
                        'seconds_left': battery.secsleft if battery.secsleft >= 0 else None} if battery else None,
        }
        ram_total = total_ram.total
        elapsed = now - self.previous_at if self.previous_at is not None else 0
        processes, ticks = [], {}
        if sys.platform == 'win32':
            snapshot, self.process_buffer = windows_process_snapshot(self.process_buffer)
        else:
            snapshot = linux_processes()
        for key, name, memory, cpu in snapshot:
            ticks[key] = cpu
            before = self.previous_processes.get(key, ticks[key])
            percent = max(0, (ticks[key] - before) * 100 / elapsed) if elapsed > 0 else 0
            processes.append({'pid': key[0], 'name': name, 'cpu': round(percent, 1), 'ram': memory,
                              'ram_percent': round(memory * 100 / ram_total, 1) if ram_total else 0})
        self.previous_at, self.previous_processes = now, ticks
        return now, current, processes

    def record(self, now, current, processes):
        self.current = current
        self.process_count = len(processes)
        self.processes = {key: sorted(processes, key=lambda p: p[key], reverse=True)[:PROCESS_LIMIT]
                          for key in ('cpu', 'ram')}

    async def collect(self):
        self.record(*await asyncio.to_thread(self.measure))
        if self.history_log is not None:
            try:
                await disk_work(self.history_log.add, self.current)
            except sqlite3.Error as error:
                logging.getLogger(__name__).warning('Host history write failed: %s', type(error).__name__)
        if self.on_sample is not None:
            await self.on_sample(self.current)

    async def run(self):
        while True:
            await asyncio.sleep(self.seconds)
            try:
                await self.collect()
            except (OSError, psutil.Error) as error:
                logging.getLogger(__name__).warning('Host sample failed: %s', type(error).__name__)
