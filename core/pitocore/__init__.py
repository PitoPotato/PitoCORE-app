"""PitoCORE: a private API to manage this machine and work on it."""
import sys

API_VERSION = 1
VERSION = '0.4.3'
PLATFORM = 'windows' if sys.platform == 'win32' else 'linux'
FEATURES = (
    'alerts',
    'alert_settings',
    'jobs',
    'updates',
    'wake',
)
if sys.platform == 'win32':
    FEATURES += (
        'remote_screen',
    )
if sys.platform == 'linux':
    FEATURES += (
        'agents',
        'docker',
        'terminal_windows',
        'image_updates',
        'backups',
        'backup_store_client',
    )
