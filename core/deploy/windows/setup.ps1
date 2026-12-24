#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Remove,
    [switch]$DeleteData,
    [switch]$ApproveInstall,
    [switch]$ApproveSignIn,
    [switch]$ApproveServe,
    # Put the usual sign-in task in place of one that is missing or was changed. The old one is kept as a file.
    [switch]$ReplaceTask,
    # Only says what is different about the recorded task: missing, actions, program, arguments, account.
    [switch]$CheckTask,
    [string]$Package
)

$ErrorActionPreference = 'Stop'
if ($DeleteData -and -not $Remove) { throw '-DeleteData requires -Remove.' }
$operation = if ($CheckTask) {
    'Look at the recorded sign-in task'
} elseif ($Remove) {
    'Remove only the recorded PitoCORE task, Serve route and setup files'
} else {
    'Prepare a user virtual environment, check and start the core, offer private Serve and sign-in startup, then pair'
}
if (-not $PSCmdlet.ShouldProcess('PitoCORE Windows setup', $operation)) { return }

$approvals = $PSBoundParameters
$unattended = @('ApproveInstall','ApproveSignIn','ApproveServe').Where({ $approvals.ContainsKey($_) }).Count -eq 3
$installDir = Join-Path $env:LOCALAPPDATA 'PitoCORE\windows-setup'
$dataDir = Join-Path $env:LOCALAPPDATA 'PitoCORE\core'
$configDir = Join-Path $env:APPDATA 'PitoCORE\core'
$configFile = Join-Path $configDir 'config.toml'
$ledgerFile = Join-Path $installDir 'setup.json'
$venv = Join-Path $installDir 'venv'
$python = Join-Path $venv 'Scripts\python.exe'
$pythonw = Join-Path $installDir 'venv\Scripts\pythonw.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run setup as the signed-in user in a non-elevated PowerShell window.'
}
$user = $identity.Name
$repoCore = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))

function Approve([string]$Message, [string]$Switch = '') {
    if ($Switch -and $approvals.ContainsKey($Switch)) { return [bool]$approvals[$Switch] }
    return (Read-Host "$Message Type yes to approve") -ceq 'yes'
}

function Save-Ledger {
    $json = ConvertTo-Json -InputObject $record -Depth 5
    $pending = "$ledgerFile.new"
    [IO.File]::WriteAllText($pending, $json)
    if ([IO.File]::Exists($ledgerFile)) {
        [IO.File]::Replace($pending, $ledgerFile, [NullString]::Value)
    } else {
        [IO.File]::Move($pending, $ledgerFile)
    }
}

function Ts-Json([string[]]$Arguments) {
    $result = & $tailscale @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'Could not read Tailscale configuration.' }
    $json = $result -join "`n"
    if (-not $json.Trim()) { return [pscustomobject]@{} }
    return ConvertFrom-Json -InputObject $json
}

function Find-Tailscale {
    $command = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $installed = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $installed -PathType Leaf) { return $installed }
    throw 'Install Tailscale and sign in before enabling private Serve.'
}

function Is-ServePortFree($Serve, [int]$Port) {
    if ($Serve.TCP -and $Serve.TCP.PSObject.Properties["$Port"]) { return $false }
    foreach ($table in @($Serve.Web, $Serve.AllowFunnel)) {
        if ($table -and ($table.PSObject.Properties.Name -like "*:$Port")) { return $false }
    }
    return $true
}

function Show-Serve($Serve) {
    Write-Output 'Existing Tailscale Serve listeners (host names and proxy targets omitted):'
    if ($Serve.TCP) {
        foreach ($entry in $Serve.TCP.PSObject.Properties) {
            $kind = if ($entry.Value.HTTPS) { 'HTTPS' } elseif ($entry.Value.HTTP) { 'HTTP' } else { 'TCP' }
            Write-Output "  $kind port $($entry.Name)"
        }
    }
    if ($Serve.Web) {
        foreach ($site in $Serve.Web.PSObject.Properties) {
            $number = ($site.Name -split ':')[-1]
            Write-Output "  Port $number has $(@($site.Value.Handlers.PSObject.Properties).Count) web route(s)."
        }
    }
    if (-not $Serve.TCP -and -not $Serve.Web) { Write-Output '  None.' }
}

function Assert-OwnedTree([string]$Path, [string]$Expected) {
    $fullPath = [IO.Path]::GetFullPath($Path)
    if ($fullPath -ine $Expected -or $fullPath -ieq [IO.Path]::GetPathRoot($fullPath)) {
        throw 'Unexpected setup removal path.'
    }
    $cursor = Get-Item -LiteralPath $fullPath -Force
    while ($cursor) {
        if ($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'A removal path is a reparse point.' }
        $cursor = $cursor.Parent
    }
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($fullPath)
    while ($pending.Count) {
        foreach ($entry in (Get-ChildItem -LiteralPath $pending.Pop() -Force)) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'A setup folder contains a reparse point. Review it manually.'
            }
            if ($entry.PSIsContainer) { $pending.Push($entry.FullName) }
        }
    }
}

function Read-Task {
    if (-not $record.task) { return }
    if ($record.task -cnotmatch '^PitoCORE-[0-9a-f]{32}$') { throw 'Invalid recorded PitoCORE task name.' }
    $task = Get-ScheduledTask -TaskPath '\' -TaskName $record.task -ErrorAction SilentlyContinue
    return $task
}

function Task-Changes($Task) {
    if (-not $Task) { return 'missing' }
    if (@($Task.Actions).Count -ne 1) { return 'actions' }
    $action = $Task.Actions[0]
    $legacy = $action.Execute -ieq $pythonw -and $action.Arguments -ceq '-I -m pitocore serve'
    $launcher = Join-Path $installDir 'update-launcher.py'
    $managed = $record.updaterPython -and $action.Execute -ieq $record.updaterPython -and
        $action.Arguments -ceq ('-I "{0}" serve' -f $launcher) -and (Test-Path -LiteralPath $launcher -PathType Leaf)
    if (-not $legacy -and -not $managed) {
        if ($action.Execute -inotin @($pythonw, $record.updaterPython)) { 'program' } else { 'arguments' }
    }
    # Get-ScheduledTask gives a name without its computer or domain. The exported task has the SID.
    $account = ([xml](Export-ScheduledTask -TaskPath '\' -TaskName $record.task)).Task.Principals.Principal.UserId
    try {
        if ($account -notmatch '^S-1-') { $account = [Security.Principal.NTAccount]::new($account).Translate([Security.Principal.SecurityIdentifier]).Value }
    } catch { }
    if ($account -cne $identity.User.Value) { 'account' }
}

function Register-Task {
    $action = New-ScheduledTaskAction -Execute $pythonw -Argument '-I -m pitocore serve'
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -Force -TaskPath '\' -TaskName $record.task -Action $action -Trigger $trigger -Principal $principal -Settings (Task-Settings) | Out-Null
}

function Task-Settings {
    $options = @{
        AllowStartIfOnBatteries = $true; DontStopIfGoingOnBatteries = $true
        ExecutionTimeLimit = [TimeSpan]::Zero; MultipleInstances = 'IgnoreNew'
        RestartCount = 3; RestartInterval = New-TimeSpan -Minutes 1
    }
    New-ScheduledTaskSettingsSet @options
}

function Protect-Settings([string]$Interpreter, [string[]]$Prefix) {
    $code = @'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from pitocore.windows_folder import windows_private_folder
with windows_private_folder(Path(sys.argv[2]), ('config.toml',)):
    pass
'@
    & $Interpreter @Prefix -I -c $code $repoCore $configDir
    if ($LASTEXITCODE -ne 0) { throw 'Could not secure the Windows settings folder.' }
}

function Read-HealthTarget {
    $code = 'import json; from pitocore.config import Config; from pitocore.state import State; c = Config.load(); s = State(c.data_dir); print(json.dumps([c.port, c.tailscale_user, s.machine_id])); s.close()'
    $json = & $python -I -c $code
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the local core health target.' }
    $values = ConvertFrom-Json -InputObject ($json -join '')
    return @{ port = $values[0]; login = $values[1]; machine = $values[2] }
}

# A stopped task no longer counts as running while its core still ends, holding the port and its files for a moment.
function Retry([scriptblock]$Work) {
    $limit = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { return & $Work } catch { if ($limit.Elapsed.TotalSeconds -ge 15) { throw } }
        Start-Sleep -Milliseconds 250
    }
}

function Assert-PortFree([int]$Port) {
    try {
        Retry {
            $socket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
            $socket.ExclusiveAddressUse = $true
            try { $socket.Start() } finally { $socket.Stop() }
        }
    } catch { throw 'The core port is still in use. Close a manually started core first.' }
}

function Start-Probe {
    # Closing the pipe also stops the actual Python child behind a venv redirector.
    $code = 'import os, sys, threading; from pitocore.__main__ import main; threading.Thread(target=lambda: (sys.stdin.buffer.read(), os._exit(0)), daemon=True).start(); sys.exit(main(["serve"]))'
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($code))
    $start = [Diagnostics.ProcessStartInfo]::new($python, "-I -c ""import base64; exec(base64.b64decode('$payload'))""")
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    return [Diagnostics.Process]::Start($start)
}

function Stop-Probe($Process) {
    try {
        $Process.StandardInput.Close()
        if (-not $Process.WaitForExit(5000)) { throw 'The temporary health-check core did not stop.' }
    } finally { $Process.Dispose() }
}

function Wait-Hello($Target, $Process = $null) {
    $headers = @{}
    if ($Target.login) { $headers['Tailscale-User-Login'] = $Target.login }
    $limit = [Diagnostics.Stopwatch]::StartNew()
    while ($limit.Elapsed.TotalSeconds -lt 15 -and (-not $Process -or -not $Process.HasExited)) {
        try {
            $hello = Invoke-RestMethod -Uri "http://127.0.0.1:$($Target.port)/api/v1/hello" -Headers $headers -TimeoutSec 1
            if ($hello.api -eq 1 -and $hello.machine_id -ceq $Target.machine -and (-not $Process -or -not $Process.HasExited)) {
                return
            }
        } catch { }
        Start-Sleep -Milliseconds 250
    }
    throw 'The core did not answer /hello on its loopback port.'
}

function Install-Package {
    & $python -I -m pip install "$packagePath[core]"
    if ($LASTEXITCODE -ne 0) { throw 'Could not install PitoCORE in the user environment.' }
    & $python -I -m pitocore check
    if ($LASTEXITCODE -ne 0) { throw 'PitoCORE check failed.' }
}

function Test-Core {
    if (-not (Test-Path -LiteralPath $python -PathType Leaf)) { return $false }
    # Windows PowerShell takes a redirected error line for an error of its own.
    $ErrorActionPreference = 'Continue'
    & $python -I -c 'import pitocore.__main__, pitocore.http, pitocore.metrics' 2>$null
    return $LASTEXITCODE -eq 0
}

function Stop-Task {
    Stop-ScheduledTask -TaskPath '\' -TaskName $record.task
    for ($i = 0; $i -lt 40; $i++) {
        if ((Read-Task).State -ne 'Running') { return }
        Start-Sleep -Milliseconds 250
    }
    throw 'The recorded task did not stop.'
}

if ($CheckTask) {
    if (Test-Path -LiteralPath $ledgerFile -PathType Leaf) {
        $record = Get-Content -LiteralPath $ledgerFile -Raw -Encoding UTF8 | ConvertFrom-Json
        Task-Changes (Read-Task)
    }
    return
}

if ($Remove) {
    if (-not (Test-Path -LiteralPath $ledgerFile -PathType Leaf)) { throw 'No recorded setup was found.' }
    Assert-OwnedTree $installDir (Join-Path $env:LOCALAPPDATA 'PitoCORE\windows-setup')
    $record = Get-Content -LiteralPath $ledgerFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($record.owner -cne $user) { throw 'Only the original user may remove this setup.' }
    if ($record.task) {
        $task = Read-Task
        if ($task) {
            $changes = @(Task-Changes $task)
            if ($changes) { Write-Output "The recorded sign-in task was changed: $($changes -join ', ')." }
            if (-not (Approve 'Stop and remove the recorded sign-in task?' $(if (-not $changes) { 'ApproveSignIn' }))) { return }
            Stop-Task
            Unregister-ScheduledTask -InputObject $task -Confirm:$false
        }
        $record.task = $null
        Save-Ledger
    }
    if ($record.servePort) {
        $tailscale = Find-Tailscale
        $serve = Ts-Json @('serve','status','--json')
        $site = if ($serve.Web) { $serve.Web.PSObject.Properties[$record.endpoint] }
        if ($site) {
            $handlers = $site.Value.Handlers.PSObject.Properties
            if (@($handlers).Count -ne 1 -or -not $handlers['/'] -or
                $handlers['/'].Value.Proxy -cne "http://127.0.0.1:$($record.corePort)" -or
                ($serve.AllowFunnel -and $serve.AllowFunnel.PSObject.Properties[$record.endpoint].Value)) {
                throw 'The recorded Serve route changed. Review it manually.'
            }
            if (-not (Approve 'Remove the recorded private Tailscale Serve route?' 'ApproveServe')) { return }
            & $tailscale serve "--https=$($record.servePort)" off | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Could not remove the recorded Serve route.' }
        }
        $record.servePort = $null
        Save-Ledger
    }
    if (Test-Path -LiteralPath $configFile) {
        $settingsFile = Get-Item -LiteralPath $configFile -Force
        if (-not ($settingsFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            (Get-FileHash -LiteralPath $configFile).Hash -ceq $record.configHash) {
            Remove-Item -LiteralPath $configFile
        } else {
            Write-Output 'Settings were edited and have been kept.'
        }
    }
    if ($DeleteData -and (Test-Path -LiteralPath $dataDir)) {
        if (-not $record.createdData) { throw 'The data folder predates this setup and will be kept.' }
        if (-not (Approve 'Permanently delete this setup’s paired devices and history?')) { return }
        Assert-OwnedTree $dataDir (Join-Path $env:LOCALAPPDATA 'PitoCORE\core')
        Remove-Item -LiteralPath $dataDir -Recurse -Force
    }
    Retry { Remove-Item -LiteralPath $installDir -Recurse -Force }
    return
}

if ($env:PITOCORE_CONFIG) { throw 'Close the shell with PITOCORE_CONFIG set and run setup from a new shell.' }
if (-not (Approve 'Install or update PitoCORE in the user environment?' 'ApproveInstall')) { return }
$packagePath = if ($Package) { (Resolve-Path -LiteralPath $Package).ProviderPath } else { $repoCore }
$previous = Join-Path $installDir 'previous-venv'
if ((Test-Path -LiteralPath $ledgerFile -PathType Leaf) -and -not (Test-Path -LiteralPath $previous)) {
    $record = Get-Content -LiteralPath $ledgerFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $record.task -and -not (Test-Core)) {
        Write-Output 'An earlier installation did not finish. Starting again.'
        & $PSCommandPath -Remove -ApproveSignIn -ApproveServe
    }
}
if (Test-Path -LiteralPath $ledgerFile -PathType Leaf) {
    Assert-OwnedTree $installDir (Join-Path $env:LOCALAPPDATA 'PitoCORE\windows-setup')
    $record = Get-Content -LiteralPath $ledgerFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($record.owner -cne $user) { throw 'Only the original user may update this setup.' }
    $task = Read-Task
    $changes = @(Task-Changes $task)
    # A task that still runs this core, only with other arguments, is put right without asking.
    $renewTask = [bool]($changes -and ($ReplaceTask -or -not ($changes -ne 'arguments')))
    if ($task -and $changes -and -not $renewTask) {
        Write-Output "The recorded sign-in task was changed: $($changes -join ', ')."
        # 3 tells the app to ask in a window.
        if ($approvals.ContainsKey('ApproveSignIn')) { exit 3 }
        if (-not (Approve 'Replace it with the usual one? The changed task is kept as a file.')) { return }
        $renewTask = $true
    }
    $taskEnabled = [bool]($task -and $task.Settings.Enabled)
    if (Test-Path -LiteralPath $previous) {
        # The last update was cut short, perhaps by closing its window, and left the task off.
        Write-Output 'The last update did not finish. Recovering first.'
        if ($task) {
            Disable-ScheduledTask -TaskPath '\' -TaskName $record.task | Out-Null
            Stop-Task
            $taskEnabled = $true
        }
        if (Test-Core) {
            Assert-OwnedTree $previous (Join-Path $installDir 'previous-venv')
            Remove-Item -LiteralPath $previous -Recurse -Force
        } else {
            if (Test-Path -LiteralPath $venv) {
                Assert-OwnedTree $venv (Join-Path $installDir 'venv')
                Retry { Remove-Item -LiteralPath $venv -Recurse -Force }
            }
            Retry { [IO.Directory]::Move($previous, $venv) }
        }
    }
    $refreshTask = $task -and -not $renewTask -and (Approve 'Apply the current battery and restart settings to the recorded task?' 'ApproveSignIn')
    if (-not (Test-Path -LiteralPath $configFile -PathType Leaf)) { throw 'The recorded setup has no settings file.' }
    Protect-Settings $python @()
    $oldTask = if ($task) { Export-ScheduledTask -TaskPath '\' -TaskName $record.task }
    if ($task -and $renewTask) {
        [IO.File]::WriteAllText((Join-Path $installDir "changed-task-$(Get-Date -Format 'yyyyMMdd-HHmmss').xml"), $oldTask, [Text.Encoding]::Unicode)
    }
    $taskSettingsChanged = $false
    $taskInterrupted = $false
    $backedUp = $false
    try {
        if ($taskEnabled) {
            $taskInterrupted = $true
            Disable-ScheduledTask -TaskPath '\' -TaskName $record.task | Out-Null
            Stop-Task
        }
        $target = Read-HealthTarget
        Assert-PortFree $target.port
        $basePython = & $python -I -c 'import sys; print(sys._base_executable)'
        if ($LASTEXITCODE -ne 0) { throw 'Could not locate the base Python for this environment.' }
        Retry { [IO.Directory]::Move($venv, $previous) }
        $backedUp = $true
        & $basePython -I -m venv $venv
        if ($LASTEXITCODE -ne 0) { throw 'Could not recreate the Python environment.' }
        Install-Package
        # After a failed rollback the launcher refuses to start. The environment is new now, so set that note aside.
        $updateNote = if ($record.updaterFolder) { Join-Path $record.updaterFolder 'status.json' }
        if ($updateNote -and (Test-Path -LiteralPath $updateNote -PathType Leaf) -and
            (Get-Content -LiteralPath $updateNote -Raw | ConvertFrom-Json).step -eq 'rollback') {
            Move-Item -LiteralPath $updateNote -Destination "$updateNote.failed" -Force
        }
        if ($renewTask) {
            $taskSettingsChanged = $true
            if (-not $record.task) {
                $record.task = "PitoCORE-$([Guid]::NewGuid().ToString('N'))"
                Save-Ledger
            }
            Register-Task
            $taskEnabled = $true
        } elseif ($refreshTask) {
            $settings = Task-Settings
            $settings.Enabled = $taskEnabled
            $taskSettingsChanged = $true
            Set-ScheduledTask -TaskPath '\' -TaskName $record.task -Settings $settings | Out-Null
        }
        if ($taskEnabled) {
            Enable-ScheduledTask -TaskPath '\' -TaskName $record.task | Out-Null
            Start-ScheduledTask -TaskPath '\' -TaskName $record.task
            Wait-Hello $target
        } else {
            $probe = Start-Probe
            try { Wait-Hello $target $probe } finally { Stop-Probe $probe }
        }
    } catch {
        if ($taskEnabled -and (Read-Task)) {
            Disable-ScheduledTask -TaskPath '\' -TaskName $record.task | Out-Null
            Stop-Task
        }
        if ($backedUp) {
            if (Test-Path -LiteralPath $venv) {
                Assert-OwnedTree $venv (Join-Path $installDir 'venv')
                Retry { Remove-Item -LiteralPath $venv -Recurse -Force }
            }
            Retry { [IO.Directory]::Move($previous, $venv) }
        }
        if ($taskSettingsChanged) {
            if ($oldTask) { Register-ScheduledTask -Force -TaskPath '\' -TaskName $record.task -Xml $oldTask | Out-Null }
            elseif (Read-Task) { Unregister-ScheduledTask -TaskPath '\' -TaskName $record.task -Confirm:$false }
        }
        if ($taskInterrupted) {
            Enable-ScheduledTask -TaskPath '\' -TaskName $record.task | Out-Null
            Start-ScheduledTask -TaskPath '\' -TaskName $record.task
        }
        throw
    }
    Assert-OwnedTree $previous (Join-Path $installDir 'previous-venv')
    Remove-Item -LiteralPath $previous -Recurse -Force
    Write-Output 'PitoCORE was updated and answered /hello.'
    return
}
if ((Test-Path -LiteralPath $installDir) -or (Test-Path -LiteralPath $configFile)) {
    throw 'PitoCORE settings or a recorded setup already exist. Keep them or remove the recorded setup first.'
}

$base = $null
foreach ($name in @('py.exe','python.exe','python3.exe')) {
    $candidate = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $candidate -or $candidate.Source -like '*\WindowsApps\*') { continue }
    [string[]]$nativeArgs = @(if ($name -eq 'py.exe') { '-3' })
    $probe = & $candidate.Source @nativeArgs -c 'import sys; sys.exit(sys.version_info < (3,11))'
    if ($LASTEXITCODE -eq 0) {
        $base = $candidate.Source
        break
    }
}
if (-not $base) { throw 'Install Python 3.11 or later for this user and add it to PATH.' }

$publicUrl = ''
$servePort = $null
$endpoint = $null
if (-not $approvals.ContainsKey('ApproveServe') -or $ApproveServe) {
    try {
        $tailscale = Find-Tailscale
        $serve = Ts-Json @('serve','status','--json')
        Show-Serve $serve
    } catch {
        Write-Output 'The existing Serve configuration could not be read.'
        $tailscale = $null
    }
}
if (Approve 'Add a private Tailscale Serve route for pairing?' 'ApproveServe') {
    if (-not $tailscale) { throw 'Tailscale and its current Serve configuration must be available first.' }
    $tailnet = Ts-Json @('status','--json')
    $dnsName = ([string]$tailnet.Self.DNSName).TrimEnd('.')
    if ($tailnet.BackendState -ne 'Running' -or $dnsName -notmatch '^[A-Za-z0-9.-]+\.ts\.net$') {
        throw 'Sign in to Tailscale and enable MagicDNS for this device first.'
    }
    if ($unattended -and $dnsName -notin @($tailnet.CertDomains | ForEach-Object { "$_".TrimEnd('.') })) {
        throw 'Enable HTTPS certificates in the tailnet before running unattended Serve setup.'
    }
    $servePort = 8445..8499 | Where-Object {
        Is-ServePortFree $serve $_
    } | Select-Object -First 1
    if (-not $servePort) { throw 'No dedicated HTTPS port was found for PitoCORE.' }
    $endpoint = "$($dnsName):$servePort"
    $publicUrl = "https://$endpoint"
}

$reservation = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$reservation.Start()
try { $port = $reservation.LocalEndpoint.Port } finally { $reservation.Stop() }

try {
    New-Item -ItemType Directory -Path $installDir -ErrorAction Stop | Out-Null
    $record = [pscustomobject]@{ owner = $user; configHash = $null; corePort = $port; endpoint = $endpoint
        servePort = $null; task = $null; createdData = -not (Test-Path -LiteralPath $dataDir) }
    Save-Ledger
    & $base @nativeArgs -m venv (Join-Path $installDir 'venv')
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the Python environment.' }
    Protect-Settings $base $nativeArgs
    # TOML basic strings use the same escape for Windows path backslashes.
    $homeRoot = ConvertTo-Json -InputObject ([Environment]::GetFolderPath('UserProfile')) -Compress
    $settings = "port = $port`nroots = [$homeRoot]`npublic_url = `"$publicUrl`"`n"
    $stream = [IO.File]::Open($configFile, [IO.FileMode]::CreateNew)
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($settings)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
    $record.configHash = (Get-FileHash -LiteralPath $configFile).Hash
    Save-Ledger
    Install-Package

    $target = Read-HealthTarget
    Assert-PortFree $target.port
    $process = Start-Probe
    try {
        Wait-Hello $target $process
        if ($servePort) {
            if (-not (Is-ServePortFree (Ts-Json @('serve','status','--json')) $servePort)) {
                throw 'The chosen HTTPS port is now in use. The existing Serve configuration was kept.'
            }
            $record.servePort = $servePort
            Save-Ledger
            & $tailscale serve --bg "--https=$servePort" "http://127.0.0.1:$port" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Tailscale Serve could not be enabled.' }
            if ($unattended) {
                Write-Output 'Run python.exe -m pitocore pair --allow control,files,terminal when ready.'
            } else {
                & $python -m pitocore pair --allow control,files,terminal
                if ($LASTEXITCODE -ne 0) { Write-Output 'Pairing ended. Run the pair command again when ready.' }
            }
        } else {
            Write-Output 'Pairing needs a private HTTPS origin. Configure Serve before running the pair command.'
        }
        if (Approve 'Start PitoCORE in a hidden window when this Windows user signs in?' 'ApproveSignIn') {
            $record.task = "PitoCORE-$([Guid]::NewGuid().ToString('N'))"
            Save-Ledger
            Register-Task
        }
    } finally {
        Stop-Probe $process
    }
} catch {
    # Nothing half done may stand in the way of the next try. Paired devices and history stay.
    $problem = $_
    if (Test-Path -LiteralPath $ledgerFile) {
        try { & $PSCommandPath -Remove -ApproveSignIn -ApproveServe } catch { Write-Output "Could not undo everything: $($_.Exception.Message)" }
    }
    throw $problem
}
if ($record.task) {
    Start-ScheduledTask -TaskName $record.task
} else {
    Write-Output 'Run the user environment’s python.exe -m pitocore serve to start the core.'
}
