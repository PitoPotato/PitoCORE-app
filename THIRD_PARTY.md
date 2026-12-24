# Software and fonts by others

PitoCORE's own license does not change the license of any of these. None of them is under the GPL, LGPL or AGPL.

## Inside the app

The app shows the full license texts under Cài đặt, Về app.

| Part | License |
|---|---|
| Flutter engine and framework, `sky_engine` (Skia, ICU, FreeType and others, listed in the app) | BSD-3-Clause and others listed there |
| `async`, `characters`, `clock`, `collection`, `convert`, `crypto`, `intl`, `meta`, `path`, `typed_data`, `vector_math` | BSD-3-Clause, `clock` Apache-2.0 |
| `material_ui`, `cupertino_ui` | BSD-3-Clause |
| `material_color_utilities`, `quiver` | Apache-2.0 |
| `equatable`, `xterm_plus`, `zmodem` | MIT |
| Be Vietnam Pro, JetBrains Mono, Noto Sans Symbols 2 | SIL Open Font License 1.1 |
| Microsoft Visual C++ runtime (Windows app) | Microsoft redistributable terms |

## Installed with the core, from PyPI

| Package | License |
|---|---|
| `aiohttp` | Apache-2.0 and MIT |
| `aiosignal`, `frozenlist`, `multidict`, `propcache`, `yarl` | Apache-2.0 |
| `cryptography` | Apache-2.0 or BSD-3-Clause |
| `aiohappyeyeballs`, `typing_extensions` | PSF-2.0 |
| `idna`, `psutil`, `pycparser`, `segno` | BSD-3-Clause |
| `attrs`, `pywinpty` (Windows only) | MIT |
| `cffi` | MIT-0 |

## Programs the installers fetch from their makers

They run as separate programs and are not part of PitoCORE's files: Python (PSF-2.0), tmux (ISC), restic (BSD-2-Clause),
Tailscale (BSD-3-Clause; its Windows interface has its own terms), and Docker only when you ask for it (Apache-2.0).

## Used to build

NSIS (zlib/libpng) makes the Windows installer. A small part of it is inside `PitoCORE-Setup.exe`.
