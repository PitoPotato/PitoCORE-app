"""Shows or changes the public repository, which the apps, the core, the installers and the guides all name.

python tools/repository.py                                  prints it, and fails if some file names another one
python tools/repository.py https://github.com/OWNER/NAME    writes the new address everywhere
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# The one that counts. Everything else follows it.
current = re.search(r"UPDATE_SOURCE = '(.+)/releases'", (ROOT / 'core/pitocore/config.py').read_text('utf-8'))[1]
owner = current.rsplit('/', 1)[0]
files = [ROOT / name for name in subprocess.run(['git', 'ls-files', '-z'], cwd=ROOT, capture_output=True, check=True,
                                                text=True, encoding='utf-8').stdout.split('\0') if name]
new = sys.argv[1].rstrip('/') if len(sys.argv) > 1 else None
if new and not re.fullmatch(r'https://github\.com/[\w.-]+/[\w.-]+', new):
    raise SystemExit('Give the address as https://github.com/OWNER/NAME')
wrong = []
for path in files:
    try:
        text = path.read_bytes().decode('utf-8')
    except (UnicodeDecodeError, FileNotFoundError):
        continue
    if new and current in text:
        path.write_bytes(text.replace(current, new).encode('utf-8'))
    wrong += [f'{path.relative_to(ROOT)}: {found}' for found in re.findall(re.escape(owner) + r'/[\w.-]+', text)
              if found.rstrip('.') != current]
print(new or current)
if wrong and not new:
    raise SystemExit('\n'.join(wrong))
