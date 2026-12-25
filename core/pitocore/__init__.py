"""PitoCORE: a private API to manage this machine and work on it."""
import sys

API_VERSION = 1
VERSION = '0.7.0'
PLATFORM = 'windows' if sys.platform == 'win32' else 'linux'
FEATURES = (
    'alerts',
    'alert_context',
    'alert_settings',
    'alert_events',
    'diagnostics',
    'codex_chat',
    'claude_remote',
    'group',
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
        'apps',
        'logs',
        'docker',
        'remedies',
        'terminal_windows',
        'image_updates',
        'backups',
        'backup_store_client',
    )
