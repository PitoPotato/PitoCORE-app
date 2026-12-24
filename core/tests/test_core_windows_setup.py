import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from pitocore import updater

SETUP = Path(__file__).parents[1] / 'deploy/windows/setup.ps1'
TASK = 'PitoCORE-' + 'a' * 32
# Stand in for the Task Scheduler as Windows answers: a short name on the task, the SID in its export.
FAKES = r"""
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($env:FAKE_SID) { $sid = $env:FAKE_SID }
function Get-ScheduledTask {
    if ($env:FAKE_ACTIONS -eq '[]') { return }
    $actions = @(foreach ($item in (ConvertFrom-Json $env:FAKE_ACTIONS)) { [pscustomobject]@{ Execute = $item.run; Arguments = $item.with } })
    [pscustomobject]@{ Actions = $actions; State = 'Running'; Settings = [pscustomobject]@{ Enabled = $true }
        Principal = [pscustomobject]@{ UserId = $env:USERNAME; LogonType = 'Interactive'; RunLevel = 'Limited' } }
}
function Export-ScheduledTask {
    "<Task xmlns='http://schemas.microsoft.com/windows/2004/02/mit/task'><Principals><Principal><UserId>$sid</UserId></Principal></Principals></Task>"
}
"""


@unittest.skipUnless(os.name == 'nt', 'Windows setup')
class WindowsSetupTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.local = Path(temporary.name).resolve()
        self.install = self.local / 'PitoCORE/windows-setup'
        self.install.mkdir(parents=True)
        self.launcher = self.install / 'update-launcher.py'
        self.launcher.write_text('')
        self.owner = self.shell('[Security.Principal.WindowsIdentity]::GetCurrent().Name')
        self.own = {'run': str(self.install / 'venv/Scripts/pythonw.exe').replace('/', '\\'), 'with': '-I -m pitocore serve'}
        self.base = {'run': r'C:\Python\pythonw.exe', 'with': f'-I "{self.launcher}" serve'}

    def shell(self, script, **env):
        powershell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
        done = subprocess.run([powershell, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', script],
                              capture_output=True, text=True, timeout=60,
                              env=os.environ | {'LOCALAPPDATA': str(self.local), 'APPDATA': str(self.local)} | env)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def check(self, *actions, sid='', **ledger):
        record = {'owner': self.owner, 'task': TASK, 'corePort': 1} | ledger
        (self.install / 'setup.json').write_text(json.dumps(record))
        return self.shell(FAKES + f"& '{SETUP}' -CheckTask", FAKE_ACTIONS=json.dumps(actions), FAKE_SID=sid).split()

    def test_tasks_of_every_release_are_recognized(self):
        self.assertEqual(self.check(self.own), [])  # Made by setup since 0.3.0.
        self.assertEqual(self.check(self.base, updaterPython=self.base['run']), [])  # After an update from the app.

    def test_changed_tasks_say_what_is_different(self):
        self.assertEqual(self.check(), ['missing'])
        self.assertEqual(self.check(self.own, task=None), ['missing'])
        self.assertEqual(self.check(self.own, self.own), ['actions'])
        self.assertEqual(self.check({'run': 'other.exe', 'with': ''}), ['program'])
        self.assertEqual(self.check(self.own | {'with': '-m pitocore serve'}), ['arguments'])
        self.assertEqual(self.check(self.own, sid='S-1-5-18'), ['account'])

    def test_the_settings_folder_is_secured_before_any_package_is_installed(self):
        script = SETUP.read_text(encoding='utf-8-sig')
        code = script.split("function Protect-Settings", 1)[1].split("@'", 1)[1].split("'@", 1)[0]
        folder = self.local / 'settings'
        # -S leaves out every installed package, as in a new Python.
        subprocess.run([sys._base_executable, '-I', '-S', '-c', code, str(SETUP.parents[2]), str(folder)],
                       check=True, timeout=30)
        self.assertTrue(folder.is_dir())

    def test_a_closed_port_ends_the_wait(self):
        with socket.create_server(('127.0.0.1', 0)) as server:
            port = server.getsockname()[1]
        with patch.object(updater, 'windows_task'):
            updater.windows_stop({'windows': {}, 'port': port})

    def test_the_core_ends_with_its_launcher(self):
        with socket.create_server(('127.0.0.1', 0)) as server:
            port = server.getsockname()[1]
        core = f"import socket,time; s = socket.create_server(('127.0.0.1', {port})); time.sleep(60)"
        launcher = subprocess.Popen([sys._base_executable, '-I', '-c', f"import sys; sys.path.insert(0, {str(SETUP.parents[2])!r}); "
                                     f'from pitocore import updater; updater.windows_child([{sys.executable!r}, "-c", {core!r}])'])
        self.addCleanup(launcher.kill)
        for _ in range(60):
            try:
                socket.create_connection(('127.0.0.1', port), timeout=0.5).close()
                break
            except OSError:
                time.sleep(0.25)
        else:
            self.fail('The core did not start')
        launcher.kill()  # What stopping the task does.
        launcher.wait()
        with patch.object(updater, 'windows_task'):
            updater.windows_stop({'windows': {}, 'port': port})

    def test_the_updater_accepts_the_same_task(self):
        real, record = updater.powershell, {'owner': self.owner, 'task': TASK, 'corePort': 1}
        (self.install / 'setup.json').write_text(json.dumps(record))
        windows = {'task': TASK, 'owner': self.owner, 'port': 1, 'pythonw': self.base['run'], 'launcher': str(self.launcher)}
        scheduler = """
function New-Object {
    $running = [pscustomobject]@{ Count = 1 } | Add-Member -PassThru ScriptMethod Item { [pscustomobject]@{ InstanceGuid = 'fixture' } }
    $task = New-Module -AsCustomObject { param($running) function GetInstances { $running } ; Export-ModuleMember -Function * } -ArgumentList $running
    New-Module -AsCustomObject { param($task) function Connect { } ; function GetFolder { $folder } ; function GetTask { $task }
        $folder = New-Module -AsCustomObject { param($task) function GetTask { $task } ; Export-ModuleMember -Function * } -ArgumentList $task
        Export-ModuleMember -Function * } -ArgumentList $task
}
"""
        with patch.object(updater, 'powershell', lambda script, error, timeout=15: real(FAKES + scheduler + script, error, 60)):
            with patch.dict(os.environ, {'FAKE_ACTIONS': json.dumps([self.own]), 'FAKE_SID': ''}):
                self.assertEqual(updater.windows_task(windows, 'inspect'), 'fixture')
                with patch.dict(os.environ, {'FAKE_SID': 'S-1-5-18'}), self.assertRaises(ValueError):
                    updater.windows_task(windows, 'inspect')


if __name__ == '__main__':
    unittest.main()
