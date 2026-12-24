import base64
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from pitocore.state import State
from pitocore.windows_folder import windows_private_folder


@unittest.skipUnless(sys.platform == 'win32', 'Exercises Windows filesystem ACLs')
class WindowsStateTests(unittest.TestCase):
    def setUp(self):
        self.parent = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.powershell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'

    def acl(self, commands):
        encoded = base64.b64encode(("$ErrorActionPreference = 'Stop'; " + commands).encode('utf-16-le'))
        result = subprocess.run(
            [str(self.powershell), '-NoProfile', '-NonInteractive', '-EncodedCommand', encoded.decode('ascii')],
            env={**os.environ, 'PITO_ACL_FIXTURE': str(self.parent)}, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors='replace').replace(str(self.parent), '<temp>'))

    def test_new_and_existing_folders_drop_extra_inherited_access(self):
        icacls = self.powershell.parents[2] / 'icacls.exe'
        result = subprocess.run([str(icacls), str(self.parent), '/grant', '*S-1-1-0:(OI)(CI)(RX)'],
                                capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, 'Could not set the fixture ACL')
        existing = self.parent / 'existing'
        existing.mkdir()
        with sqlite3.connect(existing / 'pitocore.db') as db:
            db.execute('CREATE TABLE fixture(value TEXT)')
            db.execute("INSERT INTO fixture VALUES ('kept')")
        db.close()
        settings = self.parent / 'settings'
        settings.mkdir()
        (settings / 'config.toml').write_text('port = 8765', encoding='utf-8')
        self.acl(r"""
            $acl = Get-Acl -LiteralPath (Join-Path $env:PITO_ACL_FIXTURE 'existing\pitocore.db')
            if (-not ($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) |
                Where-Object { $_.IdentityReference.Value -eq 'S-1-1-0' -and $_.IsInherited })) {
                throw 'Fixture did not inherit the extra grant'
            }
        """)
        new = State(self.parent / 'new')
        self.addCleanup(new.close)
        repaired = State(existing)
        self.addCleanup(repaired.close)
        self.assertEqual(repaired.one('SELECT value FROM fixture')[0], 'kept')
        with windows_private_folder(settings, ('config.toml',)) as path:
            self.assertEqual((path / 'config.toml').read_text(), 'port = 8765')
        self.acl(r"""
            $trusted = @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value,'S-1-5-18','S-1-5-32-544')
            foreach ($name in @('new','existing','settings','new\pitocore.db','existing\pitocore.db','settings\config.toml')) {
                $acl = Get-Acl -LiteralPath (Join-Path $env:PITO_ACL_FIXTURE $name)
                if (($name -notmatch '\\') -and -not $acl.AreAccessRulesProtected) {
                    throw 'An expected protected folder inherits ACLs'
                }
                $rules = $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
                if (@($rules).Count -ne 3 -or ($rules | Where-Object { $_.IdentityReference.Value -notin $trusted })) {
                    throw 'Unexpected principals on a protected core path'
                }
            }
        """)

    def test_does_not_repair_unrelated_nonempty_folder(self):
        (self.parent / 'unrelated.txt').touch()
        with self.assertRaisesRegex(ValueError, 'dedicated'):
            State(self.parent)
