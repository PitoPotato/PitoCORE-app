"""PitoCORE: a private API to manage this machine and work on it."""
import sys

API_VERSION = 1
VERSION = '1.1.0'
PLATFORM = 'windows' if sys.platform == 'win32' else 'linux'
FEATURES = (
    'ai_usage',
    'alerts',
    'alert_context',
    'alert_settings',
    'alert_events',
    'battery',
    'diagnostics',
    'codex_access',
    'codex_chat',
    'claude_remote',
    'group',
    'jobs',
    'projects',
    'updates',
    'wake',
)
if sys.platform == 'win32':
    FEATURES += (
        'app_update',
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
