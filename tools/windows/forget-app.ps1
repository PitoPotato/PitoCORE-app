# Removes what the app keeps about its paired machines: the list, the log and the device keys.
# The settings of a core on this PC live in the same folder and stay.
$ErrorActionPreference = 'Stop'
$folder = Join-Path $env:APPDATA 'PitoCORE'
$state = Join-Path $folder 'app.json'
Add-Type -AssemblyName System.Core
if (Test-Path -LiteralPath $state -PathType Leaf) {
    try { $machines = @((Get-Content -Raw -Encoding UTF8 -LiteralPath $state | ConvertFrom-Json).machines) } catch { $machines = @() }
    foreach ($id in $machines.key_id) {
        if ("$id" -notmatch '^[A-Za-z0-9_-]{1,80}$') { continue }
        foreach ($name in "PitoCORE.$id.session", "PitoCORE.$id.unlock") {
            foreach ($provider in 'Microsoft Platform Crypto Provider', 'Microsoft Software Key Storage Provider') {
                try {
                    $store = New-Object Security.Cryptography.CngProvider $provider
                    if ([Security.Cryptography.CngKey]::Exists($name, $store)) { [Security.Cryptography.CngKey]::Open($name, $store).Delete() }
                } catch { }
            }
        }
    }
}
Get-ChildItem -LiteralPath $folder -File -Force -ErrorAction SilentlyContinue | Remove-Item -Force
if (-not (Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $folder -ErrorAction SilentlyContinue }
