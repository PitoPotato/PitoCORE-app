"""Remove identities and credentials from untrusted diagnostic text."""
import getpass
import re
import socket
from collections import Counter

_RULES = (
    ('secret', re.compile(r"""-----BEGIN [^-\r\n]{0,60}PRIVATE KEY-----[\s\S]*?(?:-----END [^-\r\n]{0,60}PRIVATE KEY-----|$)""", re.I)),
    ('secret', re.compile(r"""\b[a-z][\w+.-]{0,24}://[^\s/<>@]+@""", re.I)),
    ('secret', re.compile(r"""\b(?:bearer|basic)\s+[^\s,;"'<>]+""", re.I)),
    ('secret', re.compile(r"""(?:^|(?<![\w]))(?:[\w.-]{0,64}(?:password|passwd|pwd|token|secret|key|cookie|authorization|credential|signature|session|auth|pass|pin|jwt|dsn)[\w.-]{0,32})["']?\s*[:=]\s*(?:"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|[^\s,;&<>]+)""", re.I)),
    ('secret', re.compile(r"""\b(?:eyJ[\w_-]*\.[\w_-]+\.[\w_-]*|(?:sk-|gh[pousr]_|github_pat_|tskey-|xox[baprs]-|AKIA|AIza)[\w.-]{5,})""", re.I)),
    ('mail', re.compile(r"""(?<![\w.+%-])[\w.+%-]+@[\w.-]+""", re.I)),
    ('user', re.compile(r"""(?:/home/|/Users/|[a-z]:[\\/]{1,2}Users[\\/]{1,2})[^\\/\r\n"'<>]+""", re.I)),
    ('host', re.compile(r"""(?<![\w.-])[\w.-]+\.ts\.net\b""", re.I)),
    ('host', re.compile(r"""\b(?:[\da-f]{2}[:-]){5}[\da-f]{2}\b""", re.I)),
    ('host', re.compile(r"""(?<![\da-f:])(?:(?:[\da-f]{1,4}:){0,6}[\da-f]{0,4}::(?:[\da-f]{1,4}:){0,5}[\da-f]{0,4}|(?:[\da-f]{1,4}:){3,7}[\da-f]{1,4}\b)(?:%[\w.-]+)?""", re.I)),
    ('host', re.compile(r"""(?<!\d)(?:\d{1,3}\.){3}\d{1,3}(?!\d)""", re.I)),
    ('secret', re.compile(r"""[a-z0-9_+=-][a-z0-9_+/=-]{27,}""", re.I)),
)


def redact(text):
    marks, counts = {}, Counter()

    def mark(kind, value):
        key = kind, value
        if key not in marks:
            counts[kind] += 1
            marks[key] = f'<{kind}-{counts[kind]}>'
        return marks[key]

    for index, (kind, pattern) in enumerate(_RULES):
        if index == 1 and len(text) > 16384:
            text = '\n'.join(mark('secret', line) if len(line) > 16384 else line for line in text.split('\n'))
        text = pattern.sub(lambda m: mark(kind, m[0]), text)
    try:
        account = getpass.getuser()
    except (OSError, KeyError):
        account = ''
    for kind, value in (('host', socket.gethostname()), ('user', account)):
        if value:
            text = re.sub(r'(?<![\w<])' + re.escape(value) + r'(?!\w)', lambda m: mark(kind, value), text, flags=re.I)
    return text
