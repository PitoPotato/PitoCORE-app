"""Read the machine's mains supply and internal batteries."""
import ctypes as ct
import sys
from functools import cache
from pathlib import Path

import psutil

SYSFS = Path('/sys/class/power_supply')
STATES = {'charging': 'charging', 'discharging': 'discharging', 'full': 'full', 'not charging': 'idle'}
ON_MAINS = {'charging': True, 'full': True, 'discharging': False}
FIELDS = ('watts', 'seconds_left', 'seconds_to_full', 'volts', 'celsius',
          'energy_wh', 'full_wh', 'design_wh', 'health', 'cycles', 'technology')
ABSENT = object()


def _text(path, key, missing=None):
    try:
        return (path / key).read_text('utf-8').strip() or None
    except FileNotFoundError:
        return missing
    except (OSError, UnicodeError):
        return None


def _number(path, key, missing=None):
    value = _text(path, key, missing)
    if value is None or value is missing:
        return value
    digits = value[1:] if value.startswith(('-', '+')) else value
    return int(value) if len(value) <= 20 and digits.isascii() and digits.isdecimal() else None


def _percent(value):
    return value if type(value) in (int, float) and 0 <= value <= 100 else None


def _sum(values):
    return None if None in values else sum(values)


def _same(values):
    return values[0] if values and all(v == values[0] for v in values) else None


def _battery(percent, state='unknown', **values):
    return dict.fromkeys(FIELDS) | {'percent': percent, 'state': state} | values


def _energy(path, voltage, suffix):
    energy = _number(path, 'energy_' + suffix)
    if energy is not None and energy >= 0:
        return energy / 1_000_000
    charge = _number(path, 'charge_' + suffix)
    return charge * voltage / 1_000_000_000_000 if charge is not None and charge >= 0 and voltage else None


def _nonnegative(value):
    return value if value is not None and value >= 0 else None


def _linux_pack(path, state):
    volts = _number(path, 'voltage_now')
    volts = volts if volts is not None and volts > 0 else None
    nominal = _number(path, 'voltage_min_design', ABSENT)
    nominal = volts if nominal is ABSENT else nominal
    nominal = nominal if nominal is not None and nominal > 0 else None
    rate = _number(path, 'power_now')
    if rate is None:
        current = _number(path, 'current_now')
        watts = abs(current * volts) / 1_000_000_000_000 if current is not None and volts else None
    else:
        watts = abs(rate) / 1_000_000
    temp = _number(path, 'temp')
    cycles = _number(path, 'cycle_count')
    return dict(watts=None if watts == 0 and state not in ('full', 'idle') else watts,
                volts=volts / 1_000_000 if volts else None, celsius=temp / 10 if temp is not None else None,
                energy_wh=_energy(path, nominal, 'now'), full_wh=_energy(path, nominal, 'full'),
                design_wh=_energy(path, nominal, 'full_design'), cycles=cycles if cycles and cycles > 0 else None,
                technology=_text(path, 'technology'))


def _seconds(energy, watts):
    return round(energy * 3600 / watts) if energy is not None and watts else None


def linux_power(root=SYSFS, *, quick=False):
    try:
        supplies = list(root.iterdir())
    except OSError:
        return None, None
    adapters, packs = [], []
    for path in supplies:
        kind = _text(path, 'type')
        if kind == 'Mains' or kind and kind.startswith('USB'):
            online = _number(path, 'online', ABSENT)
            if online is not ABSENT:
                adapters.append(_nonnegative(online))
        elif kind == 'Battery' and _text(path, 'scope') != 'Device' and _number(path, 'present') != 0:
            packs.append(path)

    mains = (True if any(n is not None and n > 0 for n in adapters) else
             False if adapters and all(n == 0 for n in adapters) else None)
    if not packs:
        return mains, None
    states = [STATES.get((_text(path, 'status') or '').lower(), 'unknown')
              for path in packs] if not quick or not adapters else []
    if not adapters:
        mains = _same([ON_MAINS.get(state) for state in states])
    total = _sum([_percent(_number(path, 'capacity')) for path in packs])
    percent = round(total / len(packs), 3) if total is not None else None
    if quick:
        return mains, {'percent': percent}

    values = [_linux_pack(path, state) for path, state in zip(packs, states)]
    active = {state for state in states if state not in ('full', 'idle')}
    state = _same(states) or ('idle' if not active else next(iter(active)) if len(active) == 1 else 'unknown')
    battery = _battery(percent, state)
    for field in ('watts', 'energy_wh', 'full_wh', 'design_wh'):
        battery[field] = _sum([row[field] for row in values])
    if battery['watts'] == 0 and state not in ('full', 'idle'):
        battery['watts'] = None
    for field in ('volts', 'celsius', 'cycles', 'technology'):
        battery[field] = _same([row[field] for row in values])
    if battery['full_wh'] is not None and battery['design_wh']:
        battery['health'] = round(100 * battery['full_wh'] / battery['design_wh'], 1)
    energy, full, watts = (battery[key] for key in ('energy_wh', 'full_wh', 'watts'))
    if state == 'discharging':
        reported = _nonnegative(_number(packs[0], 'time_to_empty_now')) if len(packs) == 1 else None
        battery['seconds_left'] = reported if reported is not None else _seconds(energy, watts)
    if state == 'charging':
        reported = _nonnegative(_number(packs[0], 'time_to_full_now')) if len(packs) == 1 else None
        left = full - energy if full is not None and energy is not None and full >= energy else None
        battery['seconds_to_full'] = reported if reported is not None else _seconds(left, watts)
    return mains, battery


class WindowsBatteryState(ct.Structure):
    _fields_ = [('ac_online', ct.c_ubyte), ('present', ct.c_ubyte),
                ('charging', ct.c_ubyte), ('discharging', ct.c_ubyte),
                ('reserved', ct.c_ubyte * 4), ('max_capacity', ct.c_uint32),
                ('remaining', ct.c_uint32), ('rate', ct.c_int32), ('estimated', ct.c_uint32),
                ('alert1', ct.c_uint32), ('alert2', ct.c_uint32)]


def decode_windows(data, percent, *, quick=False):
    if not data.present:
        return True if data.ac_online else None, None
    mains, percent = bool(data.ac_online), _percent(percent)
    if quick:
        return mains, {'percent': percent}
    state = ('unknown' if data.charging and data.discharging else 'charging' if data.charging else
             'discharging' if data.discharging else 'full' if mains and percent == 100 else
             'idle' if mains else 'unknown')
    watts = (abs(data.rate) / 1000 if data.rate != -0x80000000
             and (data.rate or state in ('full', 'idle')) else None)
    energy = data.remaining / 1000 if data.remaining != 0xffffffff else None
    design = data.max_capacity / 1000 if 0 < data.max_capacity < 0xffffffff else None
    seconds = None
    if state == 'discharging':
        seconds = data.estimated if data.estimated != 0xffffffff else _seconds(energy, watts)
    return mains, _battery(percent, state, watts=watts, energy_wh=energy, design_wh=design, seconds_left=seconds)


@cache
def _windows_query():
    query = ct.WinDLL('powrprof.dll', winmode=0x0800).CallNtPowerInformation  # System32
    query.argtypes = (ct.c_int, ct.c_void_p, ct.c_uint32, ct.c_void_p, ct.c_uint32)
    query.restype = ct.c_int32
    return query


def read_power(*, quick=False):
    if sys.platform == 'linux':
        return linux_power(quick=quick)
    if sys.platform != 'win32':
        return None, None
    try:
        data = WindowsBatteryState()
        if _windows_query()(5, None, 0, ct.byref(data), ct.sizeof(data)):
            return None, None
    except (AttributeError, OSError):
        return None, None
    try:
        reading = psutil.sensors_battery() if data.present else None
    except (OSError, psutil.Error):
        reading = None
    return decode_windows(data, reading.percent if reading else None, quick=quick)
