[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $NotesFile,
    [string] $OutDir = (Join-Path $env:USERPROFILE 'Downloads\PitoCORE-releases'),
    [string] $Python,
    [string] $Makensis
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$core = Join-Path $repo 'core'
$app = Join-Path $repo 'app'
# Text from Get-Content carries properties that ConvertTo-Json would write into the manifest.
$notes = [IO.File]::ReadAllText((Convert-Path -LiteralPath $NotesFile), [Text.Encoding]::UTF8)
$versionPattern = '(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){2}'

function Read-Version([string] $Path, [string] $Pattern) {
    $match = [regex]::Match((Get-Content -Raw -Encoding UTF8 -LiteralPath $Path), $Pattern)
    if (!$match.Success) { throw 'Could not read a release version.' }
    return $match.Groups['version'].Value
}

$version = Read-Version (Join-Path $core 'pitocore\__init__.py') "(?m)^VERSION = '(?<version>$versionPattern)'\s*$"
$pubVersion = Read-Version (Join-Path $app 'pubspec.yaml') "(?m)^version: (?<version>$versionPattern)\+[0-9]+\s*$"
$appVersion = Read-Version (Join-Path $app 'lib\core\updates.dart') "(?m)^const appVersion = '(?<version>$versionPattern)';\s*$"
if ($version -ne $pubVersion -or $version -ne $appVersion) { throw 'The core and both app versions must agree.' }
if (!$Python) {
    $Python = Join-Path $core '.venv\Scripts\python.exe'
    if (!(Test-Path -LiteralPath $Python -PathType Leaf)) { $Python = (Get-Command python -ErrorAction Stop).Source }
}

$keyDir = [IO.Path]::GetFullPath((Join-Path $env:APPDATA 'PitoCORE-release'))
$repoPath = [IO.Path]::GetFullPath($repo).TrimEnd('\') + '\'
if ($keyDir.StartsWith($repoPath, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The signing key must be outside the repository.'
}
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.IO.Compression.FileSystem
$identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetOwner($identity)
$acl.SetAccessRuleProtection($true, $false)
$rule = New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
$acl.SetAccessRule($rule)
if (!(Test-Path -LiteralPath $keyDir)) { [void][IO.Directory]::CreateDirectory($keyDir) }
if ((Get-Item -Force -LiteralPath $keyDir).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'The signing directory cannot be a link.'
}
# Set-Acl would also write the audit list, which needs administrator rights.
[IO.Directory]::SetAccessControl($keyDir, $acl)
$keyFile = Join-Path $keyDir 'release-key.dpapi'
$scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
$format = [Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob
if (Test-Path -LiteralPath $keyFile) {
    if ((Get-Item -Force -LiteralPath $keyFile).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The signing key cannot be a link.'
    }
    $private = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($keyFile), $null, $scope)
    try { $key = [Security.Cryptography.CngKey]::Import($private, $format) }
    finally { [Array]::Clear($private, 0, $private.Length) }
} else {
    $parameters = New-Object Security.Cryptography.CngKeyCreationParameters
    $parameters.ExportPolicy = [Security.Cryptography.CngExportPolicies]::AllowPlaintextExport
    # A plain $null becomes an empty name, and Windows would then store the key a second time.
    $key = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256, [NullString]::Value, $parameters)
    $private = $key.Export($format)
    try {
        $protected = [Security.Cryptography.ProtectedData]::Protect($private, $null, $scope)
        $stream = [IO.File]::Open($keyFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.Write($protected, 0, $protected.Length); $stream.Flush($true) }
        finally { $stream.Dispose() }
    } finally { [Array]::Clear($private, 0, $private.Length) }
}
Write-Host 'Keep a copy of the signing keys away from this PC: tools\keys.ps1 makes one. Without them nobody can update the installed apps.'
$signer = New-Object Security.Cryptography.ECDsaCng($key)
$publicBlob = $key.Export([Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob)
if ($publicBlob.Length -ne 72) { throw 'Expected a P-256 release key.' }
$define = '--dart-define=PITOCORE_RELEASE_KEY=' + [Convert]::ToBase64String([byte[]]($publicBlob[8..71]))


# ---- The key that signs the Android app ----
# Releases up to 0.3.0 carry Android's debug key. The lineage says that key hands over to this one, so installed apps
# accept the change. The old key is needed only once, to write the lineage.
$java = Join-Path $env:JAVA_HOME 'bin\keytool.exe'
if (!$env:JAVA_HOME -or !(Test-Path -LiteralPath $java)) { $java = (Get-Command keytool.exe -ErrorAction Stop).Source }
$apksigner = Get-ChildItem -Path (Join-Path $env:ANDROID_HOME 'build-tools\*\apksigner.bat') |
    Sort-Object { [version]$_.Directory.Name } | Select-Object -Last 1 -ExpandProperty FullName
if (!$apksigner) { throw 'apksigner is missing. Load the Android SDK environment first.' }
$androidKey = Join-Path $keyDir 'android-release.p12'
$androidPass = Join-Path $keyDir 'android-release.dpapi'
$lineage = Join-Path $keyDir 'android-lineage.bin'
if (Test-Path -LiteralPath $androidPass) {
    $secret = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($androidPass), $null, $scope)
} else {
    if (Test-Path -LiteralPath $androidKey) { throw 'The password of the Android key is missing.' }
    $random = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($random)
    $secret = [Text.Encoding]::ASCII.GetBytes([Convert]::ToBase64String($random).TrimEnd('=').Replace('+', '-').Replace('/', '_'))
    [IO.File]::WriteAllBytes($androidPass, [Security.Cryptography.ProtectedData]::Protect($secret, $null, $scope))
}
$env:PITO_KS_PASS = [Text.Encoding]::ASCII.GetString($secret)
$env:PITO_OLD_PASS = 'android'
[Array]::Clear($secret, 0, $secret.Length)
try {
    if (!(Test-Path -LiteralPath $androidKey)) {
        & $java -genkeypair -keystore $androidKey -storetype PKCS12 -storepass:env PITO_KS_PASS -alias pitocore `
            -keyalg RSA -keysize 4096 -validity 18250 -dname 'CN=PitoCORE'
        if ($LASTEXITCODE -ne 0) { throw 'Could not create the Android release key.' }
    }
    if (!(Test-Path -LiteralPath $lineage)) {
        $oldKey = Join-Path $env:ANDROID_USER_HOME 'debug.keystore'
        & $apksigner rotate --out $lineage --old-signer --ks $oldKey --ks-pass env:PITO_OLD_PASS `
            --new-signer --ks $androidKey --ks-pass env:PITO_KS_PASS
        if ($LASTEXITCODE -ne 0) { throw 'Could not write the Android key lineage.' }
    }
} catch {
    Remove-Item Env:PITO_KS_PASS, Env:PITO_OLD_PASS -ErrorAction SilentlyContinue
    throw
}

if (!$Makensis) {
    $Makensis = @(
        (Get-Command makensis.exe -ErrorAction SilentlyContinue).Source
        (Join-Path ${env:ProgramFiles(x86)} 'NSIS\Bin\makensis.exe')
        Get-ChildItem -Path "$env:LOCALAPPDATA\electron-builder\Cache\nsis-3*\*\Bin\makensis.exe" -ErrorAction SilentlyContinue |
            ForEach-Object FullName
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (!$Makensis) { throw 'NSIS 3 is missing. Pass -Makensis <makensis.exe>.' }
}

$out = [IO.Path]::GetFullPath($OutDir)
$target = Join-Path $out $version
if (Test-Path -LiteralPath $target) { throw 'This release folder already exists.' }
[void][IO.Directory]::CreateDirectory($out)
$staging = Join-Path $out ('.release-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($staging)
try {
    & $Python -m pip --isolated --disable-pip-version-check wheel --no-index --no-deps --no-build-isolation --wheel-dir $staging $core
    if ($LASTEXITCODE -ne 0) { throw 'Core wheel build failed.' }
    Push-Location -LiteralPath $app
    try {
        flutter pub get --offline
        if ($LASTEXITCODE -ne 0) { throw 'Flutter dependencies are missing from the local cache.' }
        flutter build apk --no-pub --target-platform android-arm64 $define
        if ($LASTEXITCODE -ne 0) { throw 'Android build failed.' }
        flutter build windows --no-pub $define
        if ($LASTEXITCODE -ne 0) { throw 'Windows build failed.' }
    } finally { Pop-Location }

    $names = [ordered]@{
        core = "pitocore-$version-py3-none-any.whl"
        android = 'PitoCORE.apk'
        windows = 'PitoCORE-windows.zip'
    }
    # Android 9 and later read the lineage. The app needs Android 11, so older signature schemes add nothing.
    & $apksigner sign --ks $androidKey --ks-pass env:PITO_KS_PASS --lineage $lineage --rotation-min-sdk-version 28 `
        --v1-signing-enabled false --v2-signing-enabled false --v3-signing-enabled true --v4-signing-enabled false `
        --out (Join-Path $staging $names.android) (Join-Path $app 'build\app\outputs\flutter-apk\app-release.apk')
    if ($LASTEXITCODE -ne 0) { throw 'Could not sign the Android app.' }
    $bundle = Join-Path $app 'build\windows\x64\runner\Release'
    $archive = Join-Path $staging 'windows-bundle'
    [void][IO.Directory]::CreateDirectory($archive)
    Copy-Item -LiteralPath (Join-Path $bundle 'pitocore.exe') -Destination $archive
    Get-ChildItem -LiteralPath $bundle -File -Filter '*.dll' | Copy-Item -Destination $archive
    Copy-Item -LiteralPath (Join-Path $bundle 'data') -Destination $archive -Recurse
    # In data: the app replaces that folder as a whole when it updates itself, and refuses a new one beside it.
    $coreSetup = Join-Path $archive 'data\core-setup'
    [void][IO.Directory]::CreateDirectory((Join-Path $coreSetup 'deploy\windows'))
    [void][IO.Directory]::CreateDirectory((Join-Path $coreSetup 'pitocore'))
    Copy-Item -Path (Join-Path $core 'pitocore\*.py') -Destination (Join-Path $coreSetup 'pitocore')
    Copy-Item -LiteralPath (Join-Path $core 'deploy\windows\setup.ps1') -Destination (Join-Path $coreSetup 'deploy\windows')
    Copy-Item -Path (Join-Path $repo 'tools\windows\*.ps1') -Destination $coreSetup
    Copy-Item -LiteralPath (Join-Path $staging $names.core) -Destination $coreSetup
    foreach ($name in 'LICENSE', 'NOTICE', 'THIRD_PARTY.md') { Copy-Item -LiteralPath (Join-Path $repo $name) -Destination $coreSetup }
    [IO.Compression.ZipFile]::CreateFromDirectory($archive, (Join-Path $staging $names.windows))
    & $Makensis /V2 /INPUTCHARSET UTF8 "/DVERSION=$version" "/DAPP=$archive" "/DOUT=$(Join-Path $staging 'PitoCORE-Setup.exe')" (Join-Path $repo 'tools\windows\installer.nsi')
    if ($LASTEXITCODE -ne 0) { throw 'Windows installer build failed.' }
    Remove-Item -LiteralPath $archive -Recurse -Force
    $linux = Join-Path $core 'deploy\linux\install.sh'
    # Git may have checked it out with Windows line ends, which Bash refuses.
    [IO.File]::WriteAllText((Join-Path $staging 'install.sh'), [IO.File]::ReadAllText($linux).Replace("`r`n", "`n"))

    $files = [ordered]@{}
    foreach ($kind in $names.Keys) {
        $file = Get-Item -LiteralPath (Join-Path $staging $names[$kind])
        $files[$kind] = [ordered]@{ name = $file.Name; size = $file.Length; sha256 = (Get-FileHash -LiteralPath $file.FullName).Hash.ToLowerInvariant() }
    }
    $manifest = [ordered]@{ version = $version; notes = $notes; files = $files } | ConvertTo-Json -Depth 4
    $bytes = [Text.Encoding]::UTF8.GetBytes($manifest)
    if ($bytes.Length -gt 16384) { throw 'Release notes are too long.' }
    $signature = $signer.SignData($bytes, [Security.Cryptography.HashAlgorithmName]::SHA256)
    if ($signature.Length -ne 64) { throw 'Expected a 64-byte P-256 signature.' }
    [IO.File]::WriteAllBytes((Join-Path $staging 'release.json'), $bytes)
    [IO.File]::WriteAllBytes((Join-Path $staging 'release.sig'), $signature)
    [IO.Directory]::Move($staging, $target)
    Write-Host "Release $version is ready at $target."
} finally {
    Remove-Item Env:PITO_KS_PASS, Env:PITO_OLD_PASS -ErrorAction SilentlyContinue
    $signer.Dispose()
    $key.Dispose()
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
}
