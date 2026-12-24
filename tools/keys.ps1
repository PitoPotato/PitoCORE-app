# Keeps a copy of the signing keys that can be opened on another computer, and puts them back there.
#   keys.ps1                                  makes a copy: one file, encrypted with a password you type
#   keys.ps1 -Server <ssh host>               also sends it to a server of your own
#   keys.ps1 -Restore <file.zip.gpg>          puts the keys back for the signed-in Windows account
# The file is OpenPGP (AES-256) around a ZIP, so any GnuPG opens it. No key is ever written to a disk unencrypted.
param(
    [string] $Restore,
    [string] $Server,
    [string] $ServerDir = '.pitocore-keys',
    [string] $KeyDir = (Join-Path $env:APPDATA 'PitoCORE-release'),
    [string] $OldKey,
    [string] $OutDir = (Join-Path $env:USERPROFILE 'PitoCORE-keys')
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
# With a byte order mark, .NET would send it to gpg ahead of the password.
[Console]::InputEncoding = New-Object Text.UTF8Encoding $false
$host.UI.RawUI.WindowTitle = 'PitoCORE'
Add-Type -AssemblyName System.Security, System.IO.Compression
$scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
$home1 = $null

function Say([string] $Text, [string] $Color = 'Gray') { Write-Host "  $Text" -ForegroundColor $Color }

function Invoke-Pipe([string] $File, [string] $Arguments, [byte[][]] $Parts) {
    $start = New-Object Diagnostics.ProcessStartInfo $File, $Arguments
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    $out = New-Object IO.MemoryStream
    $reading = $process.StandardOutput.BaseStream.CopyToAsync($out)
    $errors = $process.StandardError.ReadToEndAsync()
    try {
        foreach ($part in $Parts) { $process.StandardInput.BaseStream.Write($part, 0, $part.Length) }
        $process.StandardInput.BaseStream.Flush()
        $process.StandardInput.Close()
    } catch [IO.IOException] { }  # It ended early. The exit code says so.
    if (!$process.WaitForExit(120000)) { $process.Kill(); throw "$([IO.Path]::GetFileName($File)) không phản hồi." }
    $reading.Wait()
    if ($process.ExitCode -ne 0) { throw "$([IO.Path]::GetFileName($File)) báo lỗi: $($errors.Result.Trim())" }
    return , $out.ToArray()
}

function Invoke-Gpg([string] $Options, [byte[]] $Password, [byte[]] $Data) {
    # gpg takes the first line as the password and the rest as the data.
    # The one in Git for Windows takes only paths such as /c/Users.
    $folder = if ($gpg -like '*\usr\bin\gpg.exe') { '/' + $home1.Substring(0, 1) + $home1.Substring(2).Replace('\', '/') } else { $home1 }
    $common = "--homedir `"$folder`" --batch --no-options --no-autostart --pinentry-mode loopback --passphrase-fd 0"
    return , (Invoke-Pipe $gpg "$common $Options" @($Password, [byte[]](, 10), $Data))
}

function Read-Password([string] $Prompt) {
    $typed = Read-Host "  $Prompt" -AsSecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($typed)
    try {
        $bytes = New-Object byte[] $typed.Length
        for ($i = 0; $i -lt $typed.Length; $i++) {
            $code = [Runtime.InteropServices.Marshal]::ReadInt16($pointer, 2 * $i)
            # Others may be encoded differently on the computer that opens the file.
            if ($code -lt 32 -or $code -gt 126) { return $null }
            $bytes[$i] = $code
        }
        return , $bytes
    } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer); $typed.Dispose() }
}

function Test-Same([byte[]] $One, [byte[]] $Two) {
    return $One.Length -eq $Two.Length -and [BitConverter]::ToString($One) -ceq [BitConverter]::ToString($Two)
}

function Get-Hash([byte[]] $Data) {
    return [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($Data)).Replace('-', '').ToLower()
}

function New-PrivateFolder([string] $Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner($me)
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    [IO.Directory]::SetAccessControl($Path, $acl)
}

function Read-Zip([byte[]] $Data) {
    $files = [ordered]@{}
    $zip = New-Object IO.Compression.ZipArchive (New-Object IO.MemoryStream (, $Data)), 'Read'
    foreach ($entry in $zip.Entries) {
        $into = New-Object IO.MemoryStream
        $from = $entry.Open(); $from.CopyTo($into); $from.Dispose()
        $files[$entry.FullName] = $into.ToArray()
    }
    return $files
}

$names = 'release-key.pkcs8', 'android-release.p12', 'android-release.password.txt', 'android-lineage.bin', 'debug.keystore'
$guide = @'
KHÓA KÝ CỦA PITOCORE

Ai có tệp .zip.gpg cùng mật khẩu thì phát hành được bản PitoCORE giả. Đừng gửi cho ai.
Quên mật khẩu thì không ai mở lại được.

KHÔI PHỤC TRÊN PC WINDOWS MỚI
1. Cài Git for Windows (https://git-scm.com), trong đó có sẵn GnuPG.
2. Chép cả thư mục này sang PC mới.
3. Nhấp đúp KHOI-PHUC.cmd rồi gõ mật khẩu. Khóa về lại %APPDATA%\PitoCORE-release.
   Nếu ở đó đã có khóa khác, công cụ sẽ dừng và không ghi đè.

MỞ BẰNG TAY, trên máy nào có GnuPG cũng được
   gpg --output khoa.zip --decrypt <tên tệp>.zip.gpg

TRONG TỆP CÓ
- release-key.pkcs8: khóa ký bản phát hành (P-256, PKCS#8).
- android-release.p12 và android-release.password.txt: khóa ký app Android và mật khẩu của nó.
- android-lineage.bin: giấy chuyển từ khóa Android cũ sang khóa mới.
- debug.keystore: khóa Android cũ, mật khẩu "android". Chỉ cần khi phải làm lại giấy chuyển.
- SHA256SUMS: mã băm của từng tệp trên.
'@

$password = $again = $private = $secret = $plain = $null
$failed = $false
try {
    Write-Host ''
    $gpg = @(
        (Join-Path $env:ProgramFiles 'Git\usr\bin\gpg.exe')
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\usr\bin\gpg.exe')
        (Join-Path ${env:ProgramFiles(x86)} 'GnuPG\bin\gpg.exe')
        (Join-Path $env:ProgramFiles 'GnuPG\bin\gpg.exe')
        (Get-Command gpg.exe -ErrorAction SilentlyContinue).Source
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (!$gpg) { throw 'Chưa có GnuPG. Hãy cài Git for Windows từ https://git-scm.com rồi chạy lại.' }
    $home1 = Join-Path $env:LOCALAPPDATA ('Temp\pitocore-gpg-' + [guid]::NewGuid())
    New-PrivateFolder $home1

    if ($Restore) {
        $Restore = (Resolve-Path -LiteralPath $Restore).ProviderPath
        Say "Khôi phục khóa ký từ $([IO.Path]::GetFileName($Restore))" 'Cyan'
        while ($null -eq $plain) {
            $password = Read-Password 'Mật khẩu'
            if (!$password) { continue }
            try { $plain = Invoke-Gpg '--decrypt' $password ([IO.File]::ReadAllBytes($Restore)) }
            catch { Say 'Không mở được: sai mật khẩu hoặc tệp đã hỏng. Thử lại, hoặc đóng cửa sổ này.' 'Yellow' }
        }
        $files = Read-Zip $plain
        $sums = [Text.Encoding]::ASCII.GetString($files['SHA256SUMS'])
        foreach ($name in $names) {
            if (!$files.Contains($name) -or $sums -notmatch "(?m)^$(Get-Hash $files[$name])  $([regex]::Escape($name))`$") { throw "Tệp $name thiếu hoặc không khớp mã băm." }
        }
        if ((Test-Path -LiteralPath $KeyDir) -and @(Get-ChildItem -Force -LiteralPath $KeyDir).Count) {
            throw "$KeyDir đã có khóa. Tôi không ghi đè. Hãy đổi tên thư mục đó rồi chạy lại."
        }
        New-PrivateFolder $KeyDir
        $write = {
            param($name, $bytes) $path = Join-Path $KeyDir $name; [IO.File]::WriteAllBytes($path, $bytes)
            if (!(Test-Same ([IO.File]::ReadAllBytes($path)) $bytes)) { throw "Không ghi được $name." }
        }
        & $write 'release-key.dpapi' ([Security.Cryptography.ProtectedData]::Protect($files['release-key.pkcs8'], $null, $scope))
        & $write 'android-release.dpapi' ([Security.Cryptography.ProtectedData]::Protect($files['android-release.password.txt'], $null, $scope))
        foreach ($name in 'android-release.p12', 'android-lineage.bin', 'debug.keystore') { & $write $name $files[$name] }
        Say "Xong. Khóa đã về $KeyDir" 'Green'
    } else {
        Say 'Cất khóa ký của PitoCORE vào một tệp có mật khẩu' 'Cyan'
        Say 'Chỉ bạn biết mật khẩu này. Quên thì không ai mở lại được, nên hãy lưu vào nơi giữ mật khẩu của bạn.'
        Write-Host ''
        if (!$OldKey) {
            $OldKey = @(
                (Join-Path $KeyDir 'debug.keystore')
                $(if ($env:ANDROID_USER_HOME) { Join-Path $env:ANDROID_USER_HOME 'debug.keystore' })
                (Join-Path $env:USERPROFILE '.android\debug.keystore')
            ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
        }
        $sources = [ordered]@{}
        foreach ($name in 'release-key.dpapi', 'android-release.p12', 'android-release.dpapi', 'android-lineage.bin') { $sources[$name] = Join-Path $KeyDir $name }
        $sources['debug.keystore'] = $OldKey
        foreach ($name in $sources.Keys) {
            if (!$sources[$name] -or !(Test-Path -LiteralPath $sources[$name] -PathType Leaf)) { throw "Không thấy $name. Chưa cất được gì." }
        }
        $private = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($sources['release-key.dpapi']), $null, $scope)
        $secret = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($sources['android-release.dpapi']), $null, $scope)
        [Security.Cryptography.CngKey]::Import($private, [Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob).Dispose()
        $files = [ordered]@{
            'release-key.pkcs8' = $private
            'android-release.p12' = [IO.File]::ReadAllBytes($sources['android-release.p12'])
            'android-release.password.txt' = $secret
            'android-lineage.bin' = [IO.File]::ReadAllBytes($sources['android-lineage.bin'])
            'debug.keystore' = [IO.File]::ReadAllBytes($sources['debug.keystore'])
        }
        $files['SHA256SUMS'] = [Text.Encoding]::ASCII.GetBytes((($names | ForEach-Object { "$(Get-Hash $files[$_])  $_" }) -join "`n") + "`n")

        while ($true) {
            $password = Read-Password 'Đặt mật khẩu (ít nhất 14 ký tự)'
            if ($null -eq $password) { Say 'Chỉ dùng chữ không dấu, số và ký hiệu. Hãy tắt bộ gõ tiếng Việt rồi thử lại.' 'Yellow'; continue }
            if ($password.Length -lt 14 -or @($password | Select-Object -Unique).Count -lt 6) {
                Say 'Ngắn hoặc lặp quá nhiều. Bốn năm từ không liên quan nhau là vừa tốt vừa dễ nhớ.' 'Yellow'; continue
            }
            $again = Read-Password 'Gõ lại mật khẩu'
            if ($null -ne $again -and (Test-Same $password $again)) { break }
            Say 'Hai lần gõ khác nhau. Làm lại nhé.' 'Yellow'
        }

        $stream = New-Object IO.MemoryStream
        $zip = New-Object IO.Compression.ZipArchive $stream, 'Create', $true
        foreach ($name in $files.Keys) { $to = $zip.CreateEntry($name).Open(); $to.Write($files[$name], 0, $files[$name].Length); $to.Dispose() }
        $zip.Dispose()
        $plain = $stream.ToArray()
        $sealed = Invoke-Gpg '--symmetric --cipher-algo AES256 --s2k-mode 3 --s2k-digest-algo SHA512 --s2k-count 65011712 --compress-algo none' $password $plain

        New-PrivateFolder $OutDir
        $file = Join-Path $OutDir ('PitoCORE-keys-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.zip.gpg')
        [IO.File]::WriteAllBytes($file, $sealed)
        try {
            $opened = Read-Zip (Invoke-Gpg '--decrypt' $password ([IO.File]::ReadAllBytes($file)))
            foreach ($name in $files.Keys) {
                if (!$opened.Contains($name) -or !(Test-Same $opened[$name] $files[$name])) { throw "Mở lại thử thì $name không khớp." }
            }
        } catch { [IO.File]::Delete($file); throw }
        $hash = Get-Hash $sealed
        [IO.File]::WriteAllText((Join-Path $OutDir 'HUONG-DAN.txt'), $guide.Replace("`r", '').Replace("`n", "`r`n"), (New-Object Text.UTF8Encoding $true))
        if ($PSCommandPath -ne (Join-Path $OutDir 'keys.ps1')) { Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $OutDir 'keys.ps1') -Force }
        # The newest copy, since the names sort by time.
        [IO.File]::WriteAllText((Join-Path $OutDir 'KHOI-PHUC.cmd'), "@echo off`r`nfor /f `"delims=`" %%f in ('dir /b /on `"%~dp0PitoCORE-keys-*.zip.gpg`"') do set `"F=%~dp0%%f`"`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0keys.ps1`" -Restore `"%F%`"`r`n", [Text.Encoding]::ASCII)
        Write-Host ''
        Say "Đã cất $($names.Count) khóa, mở lại thử và khớp từng khóa." 'Green'
        Say "Bản trên PC: $file" 'Green'

        if ($Server) {
            Say 'Đang chép sang máy chủ...'
            try {
                if ($ServerDir -notmatch '^[\w./-]+$' -or $Server -notmatch '^[\w.@-]+$' -or $Server.StartsWith('-')) { throw 'Địa chỉ máy chủ không hợp lệ.' }
                $ssh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
                foreach ($path in $file, (Join-Path $OutDir 'HUONG-DAN.txt'), (Join-Path $OutDir 'keys.ps1'), (Join-Path $OutDir 'KHOI-PHUC.cmd')) {
                    $data = [IO.File]::ReadAllBytes($path)
                    $to = "$ServerDir/$([IO.Path]::GetFileName($path))"
                    $reply = Invoke-Pipe $ssh "-o BatchMode=yes -o ConnectTimeout=15 $Server `"umask 077; mkdir -p $ServerDir && chmod 700 $ServerDir && cat > $to.part && chmod 600 $to.part && mv $to.part $to && sha256sum $to && stat -c %a $to`"" @(, $data)
                    if ([Text.Encoding]::ASCII.GetString($reply) -notmatch "^$(Get-Hash $data) [^\n]*\n600\s*$") { throw 'Bản trên máy chủ không khớp mã băm.' }
                }
                Say "Bản trên máy chủ: $Server, thư mục ~/$ServerDir, đã khớp mã băm." 'Green'
            } catch {
                $failed = $true
                Say "Chưa chép được sang máy chủ: $($_.Exception.Message)" 'Yellow'
                Say 'Bản trên PC vẫn dùng được. Khi máy chủ nối lại, chạy lại công cụ này.' 'Yellow'
            }
        }
        Write-Host ''
        Say "SHA-256: $hash"
        Say 'Nên chép cả thư mục vừa mở ra USB và để USB ở chỗ khác.' 'Cyan'
        if ($OutDir -eq (Join-Path $env:USERPROFILE 'PitoCORE-keys')) { Start-Process explorer.exe "`"$OutDir`"" }
    }
} catch {
    $failed = $true
    Say $_.Exception.Message 'Red'
} finally {
    foreach ($bytes in $password, $again, $private, $secret, $plain) { if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) } }
    if ($home1 -and (Test-Path -LiteralPath $home1)) { Remove-Item -LiteralPath $home1 -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Host ''
[void](Read-Host '  Bấm Enter để đóng')
exit [int]$failed
