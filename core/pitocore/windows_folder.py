"""Keeps the core's folders on Windows for their owner alone. Setup runs this before any package is installed."""
from contextlib import contextmanager, suppress


@contextmanager
def windows_private_folder(folder, names=()):
    import ctypes as ct
    from ctypes import wintypes as wt

    from .errors import ApiError
    from .files import (KERNEL, WIN_LIST_DIRECTORY, WIN_READ_CONTROL, WIN_WRITE_DAC,
                        close_handle, windows_directory, windows_entries, windows_function, windows_open)

    dll = ct.WinDLL('advapi32', use_last_error=True)

    def fn(name, result, *args):
        return windows_function(dll, name, result, *args)

    current = windows_function(KERNEL, 'GetCurrentProcess', wt.HANDLE)
    free = windows_function(KERNEL, 'LocalFree', wt.HLOCAL, wt.HLOCAL)
    ptr = ct.POINTER(ct.c_void_p)
    error = 'Could not protect the Windows core folder and its files'
    rights = WIN_READ_CONTROL | WIN_WRITE_DAC

    def sid_text(sid):
        value = wt.LPWSTR()
        convert = fn('ConvertSidToStringSidW', wt.BOOL, ct.c_void_p, ct.POINTER(wt.LPWSTR))
        if not convert(sid, ct.byref(value)):
            raise ValueError(error)
        try:
            return value.value
        finally:
            free(ct.cast(value, ct.c_void_p))

    def current_user():
        token = wt.HANDLE()
        open_token = fn('OpenProcessToken', wt.BOOL, wt.HANDLE, wt.DWORD, ct.POINTER(wt.HANDLE))
        token_info = fn('GetTokenInformation', wt.BOOL, wt.HANDLE, wt.DWORD, wt.LPVOID, wt.DWORD,
                        ct.POINTER(wt.DWORD))
        if not open_token(current(), 8, ct.byref(token)):
            raise ValueError(error)
        try:
            size = wt.DWORD()
            token_info(token, 1, None, 0, ct.byref(size))
            data = ct.create_string_buffer(size.value)
            if not token_info(token, 1, data, len(data), ct.byref(size)):
                raise ValueError(error)
            return sid_text(ct.c_void_p.from_buffer(data).value)
        finally:
            close_handle(token)

    user = current_user()
    make_sd = fn('ConvertStringSecurityDescriptorToSecurityDescriptorW', wt.BOOL, wt.LPCWSTR, wt.DWORD, ptr,
                 wt.LPVOID)
    get_dacl = fn('GetSecurityDescriptorDacl', wt.BOOL, wt.LPVOID, ct.POINTER(wt.BOOL), ptr, ct.POINTER(wt.BOOL))
    get_info = fn('GetSecurityInfo', wt.DWORD, wt.HANDLE, wt.DWORD, wt.DWORD, ptr, ptr, ptr, ptr, ptr)
    get_control = fn('GetSecurityDescriptorControl', wt.BOOL, wt.LPVOID, ct.POINTER(wt.WORD), ct.POINTER(wt.DWORD))
    set_info = fn('SetSecurityInfo', wt.DWORD, wt.HANDLE, wt.DWORD, wt.DWORD, wt.LPVOID, wt.LPVOID, wt.LPVOID, wt.LPVOID)

    @contextmanager
    def descriptor(inherit):
        text = f'O:{user}D:P' + ''.join(f'(A;{inherit};FA;;;{sid})' for sid in (user, 'SY', 'BA'))
        sd, acl = ct.c_void_p(), ct.c_void_p()
        if not make_sd(text, 1, ct.byref(sd), None):
            raise ValueError(error)
        try:
            present, defaulted = wt.BOOL(), wt.BOOL()
            if not get_dacl(sd, ct.byref(present), ct.byref(acl), ct.byref(defaulted)) or not present or not acl:
                raise ValueError(error)
            yield sd, acl
        finally:
            free(sd)

    get_ace = fn('GetAce', wt.BOOL, wt.LPVOID, wt.DWORD, ptr)

    def entries(pointer):
        count = ct.c_ushort.from_address(pointer.value + 4).value
        rows = []
        for index in range(count):
            ace = ct.c_void_p()
            if not get_ace(pointer, index, ct.byref(ace)):
                raise ValueError(error)
            data = bytearray(ct.string_at(ace, ct.c_ushort.from_address(ace.value + 2).value))
            data[1] &= ~0x10  # INHERITED_ACE does not change the rights.
            rows.append(bytes(data))
        return sorted(rows)

    def protected(handle, expected, allow_inherited=False):
        owner, acl, sd = ct.c_void_p(), ct.c_void_p(), ct.c_void_p()
        try:
            if get_info(handle, 1, 5, ct.byref(owner), None, ct.byref(acl), None, ct.byref(sd)):
                raise ValueError(error)
            if not owner or sid_text(owner) != user:
                raise ValueError('The Windows core folder and its files must belong to the signed-in user')
            flags, revision = wt.WORD(), wt.DWORD()
            if not get_control(sd, ct.byref(flags), ct.byref(revision)):
                raise ValueError(error)
            return bool(acl and (allow_inherited or flags.value & 0x1000) and entries(acl) == entries(expected))
        finally:
            if sd:
                free(sd)

    def protect(handle, acl):
        if set_info(handle, 1, 0x80000004, None, None, acl, None):
            raise ValueError(error)

    if not folder.name:
        raise ValueError('Use a dedicated Windows core folder')
    try:
        with descriptor('OICI') as (sd, directory_acl), descriptor('') as (_, file_acl):
            with windows_directory(folder, rights | WIN_LIST_DIRECTORY, create=True, security=sd) as (path, handle):
                repair_folder = not protected(handle, directory_acl)
                if repair_folder and any(name.lower() not in names for name, _, _ in windows_entries(handle)):
                    raise ValueError('Use a dedicated Windows core folder with only PitoCORE files')
                for name in names:
                    with suppress(FileNotFoundError):
                        child, _ = windows_open(path / name, rights, share=7, folder=False, parent=handle)
                        try:
                            if not protected(child, file_acl, allow_inherited=True):
                                protect(child, file_acl)
                        finally:
                            close_handle(child)
                if repair_folder:
                    protect(handle, directory_acl)
                yield path
    except (OSError, ApiError) as error:
        raise ValueError('The Windows data folder or database cannot be opened safely') from error
