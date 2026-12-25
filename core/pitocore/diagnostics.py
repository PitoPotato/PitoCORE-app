"""A bounded log of this process only. Never capture exception arguments or tracebacks."""
import logging
import platform
import time
from collections import deque

from . import PLATFORM, VERSION
from .doctor import doctor
from .redact import redact


class Warnings(logging.Handler):
    def __init__(self):
        super().__init__(logging.WARNING)
        self.lines = deque(maxlen=200)

    def emit(self, record):
        try:
            when = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(record.created))
            self.lines.append(f'{when} {record.levelname} {record.module}:{record.lineno} '
                              + redact(record.getMessage())[:1024])
        except Exception:
            self.lines.append('Warning could not be formatted')


warnings = Warnings()
logging.getLogger('pitocore').addHandler(warnings)
started = time.monotonic()


def diagnostics():
    checks = {}
    try:
        doctor(results=checks)
    except Exception as error:
        logging.getLogger(__name__).warning('Diagnostic checks failed: %s', type(error).__name__)
        checks['Doctor'] = 'problem'
    return dict(version=VERSION, python=platform.python_version(), platform=PLATFORM,
                os=platform.system() + ' ' + platform.release(), uptime=int(time.monotonic() - started),
                doctor=checks, warnings=list(warnings.lines))
