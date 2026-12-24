# Installs the PitoCORE core on this PC for someone who has nothing yet. Setup starts it in a window of its own.
# It fetches Python and Tailscale with winget when they are missing, then hands over to setup.ps1 and pairs a device.
# The app passes -NoPair: it shows the pairing code itself.
param([string]$Language = '1033', [switch]$NoPair)
$ErrorActionPreference = 'Stop'
$vietnamese = $Language -eq '1066'
$host.UI.RawUI.WindowTitle = 'PitoCORE'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

function Say([string]$Vi, [string]$En, [string]$Color = 'Gray') { Write-Host $(if ($vietnamese) { $Vi } else { $En }) -ForegroundColor $Color }
function Ask([string]$Vi, [string]$En) {
    $answer = Read-Host $(if ($vietnamese) { "$Vi [c/K]" } else { "$En [y/N]" })
    return $answer.Trim() -match '^(c|co|có|y|yes)$'
}
function Update-Path {
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}
function Test-Python {
    foreach ($name in 'py.exe', 'python.exe', 'python3.exe') {
        $found = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found -or $found.Source -like '*\WindowsApps\*') { continue }
        [string[]]$first = @(if ($name -eq 'py.exe') { '-3' })
        & $found.Source @first -c 'import sys; sys.exit(sys.version_info < (3,11))' 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
    }
    return $false
}
function Find-Tailscale {
    $found = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($found) { return $found.Source }
    $installed = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $installed -PathType Leaf) { return $installed }
}
function Get-Status([string]$Tailscale) {
    try { return (& $Tailscale status --json 2>$null) -join "`n" | ConvertFrom-Json } catch { return $null }
}
function Install-App([string]$Id, [string[]]$More) {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { return $false }
    & winget.exe install --exact --id $Id --source winget @More | Out-Host
    Update-Path
    return $true
}

try {
    $python = Test-Python
    $tailscale = Find-Tailscale
    Say 'Cài lõi PitoCORE để điều khiển PC này từ điện thoại hoặc máy khác.' 'Installing the PitoCORE core, so other devices can control this PC.' 'White'
    Write-Host ''
    Say 'Bộ cài sẽ:' 'This will:'
    if (-not $python) { Say '  - tải và cài Python cho tài khoản của bạn (winget)' '  - download and install Python for your account (winget)' }
    if (-not $tailscale) { Say '  - tải và cài Tailscale (winget, Windows sẽ hỏi quyền quản trị)' '  - download and install Tailscale (winget, Windows asks for an administrator)' }
    Say '  - cài lõi vào thư mục riêng của tài khoản này' '  - install the core in folders of this account'
    Say '  - thêm tác vụ chạy ẩn lõi mỗi khi bạn đăng nhập Windows' '  - add a task that starts the core hidden when you sign in'
    Say '  - thêm một địa chỉ Tailscale Serve, chỉ thiết bị trong tailnet của bạn vào được' '  - add a Tailscale Serve address that only devices in your tailnet can reach'
    Say 'Thiết bị bạn ghép và cho quyền sẽ mở được terminal và file của tài khoản này.' 'A device you pair and allow can use the terminal and files of this account.'
    Write-Host ''
    if (-not (Ask 'Tiếp tục?' 'Continue?')) { return }

    if (-not $python) {
        [void](Install-App 'Python.Python.3.13' @('--scope', 'user'))
        if (-not (Test-Python)) {
            throw $(if ($vietnamese) { 'Chưa có Python 3.11 trở lên. Hãy cài từ python.org, chọn "Add python.exe to PATH", rồi chạy lại.' } else { 'Python 3.11 or later is missing. Install it from python.org with "Add python.exe to PATH", then run this again.' })
        }
    }
    if (-not $tailscale) {
        [void](Install-App 'Tailscale.Tailscale' @())
        $tailscale = Find-Tailscale
        if (-not $tailscale) { throw $(if ($vietnamese) { 'Chưa có Tailscale. Hãy cài từ tailscale.com/download rồi chạy lại.' } else { 'Tailscale is missing. Install it from tailscale.com/download, then run this again.' }) }
    }
    $status = Get-Status $tailscale
    while (-not $status -or $status.BackendState -ne 'Running') {
        Say 'Hãy đăng nhập Tailscale: bấm biểu tượng Tailscale cạnh đồng hồ, chọn Log in.' 'Sign in to Tailscale: click its icon next to the clock and choose Log in.' 'Yellow'
        [void](Read-Host $(if ($vietnamese) { 'Đăng nhập xong thì bấm Enter' } else { 'Press Enter when you are signed in' }))
        $status = Get-Status $tailscale
    }
    while (-not $status.CertDomains) {
        Say 'Tailnet chưa bật HTTPS. Mở https://login.tailscale.com/admin/dns, bật MagicDNS rồi bấm Enable HTTPS ở cuối trang.' 'HTTPS is off for your tailnet. Open https://login.tailscale.com/admin/dns, turn on MagicDNS, then Enable HTTPS at the bottom.' 'Yellow'
        [void](Read-Host $(if ($vietnamese) { 'Bật xong thì bấm Enter' } else { 'Press Enter when it is on' }))
        $status = Get-Status $tailscale
    }

    $wheel = Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.whl' | Select-Object -First 1
    $setup = Join-Path $PSScriptRoot 'deploy\windows\setup.ps1'
    $changes = @(& $setup -CheckTask)
    $replace = [bool]$changes
    $asked = @($changes | Where-Object { $_ -notin 'missing', 'arguments' })
    if ($asked) {
        Write-Host ''
        Say 'Tác vụ chạy lõi khi đăng nhập đã bị sửa khác với lúc cài:' 'The task that starts the core at sign-in is not as it was installed:' 'Yellow'
        foreach ($change in $asked) {
            switch ($change) {
                'actions' { Say '  - có nhiều hơn một hành động, hoặc không có hành động nào' '  - it has no action, or more than one' }
                'program' { Say '  - chạy một chương trình khác' '  - it runs another program' }
                'account' { Say '  - chạy bằng một tài khoản khác' '  - it runs as another account' }
            }
        }
        Say 'Tôi có thể thay bằng tác vụ chuẩn. Bản đang có được lưu thành tệp trong %LOCALAPPDATA%\PitoCORE\windows-setup.' 'It can be replaced with the usual task. The present one is kept as a file in %LOCALAPPDATA%\PitoCORE\windows-setup.'
        if (-not (Ask 'Thay bằng tác vụ chuẩn?' 'Replace it?')) {
            Say 'Chưa đổi gì. Lõi đang có vẫn được giữ.' 'Nothing was changed. The present core stays.'
            return
        }
    }
    & $setup -ApproveInstall -ApproveSignIn -ApproveServe -ReplaceTask:$replace -Package $wheel.FullName
    $core = Join-Path $env:LOCALAPPDATA 'PitoCORE\windows-setup\venv\Scripts\python.exe'
    Write-Host ''
    if ($NoPair) { Say 'Đã cài xong lõi. Đóng cửa sổ này rồi ghép điện thoại trong PitoCORE.' 'The core is installed. Close this window and pair your phone in PitoCORE.' 'Green'; return }
    Say 'Đã cài xong lõi. Bây giờ ghép một thiết bị: mở PitoCORE trên điện thoại, chọn Ghép máy mới rồi quét mã dưới đây.' 'The core is installed. Now pair a device: open PitoCORE on your phone, choose Pair a new machine and scan the code below.' 'Green'
    & $core -I -m pitocore pair --allow control,files,terminal
    Write-Host ''
    Say 'Ghép thêm thiết bị sau này bằng lệnh:' 'To pair another device later, run:'
    Write-Host '& "$env:LOCALAPPDATA\PitoCORE\windows-setup\venv\Scripts\python.exe" -m pitocore pair --allow control,files,terminal'
} catch {
    Write-Host ''
    Say 'Chưa cài được lõi:' 'The core was not installed:' 'Red'
    Write-Host "  $($_.Exception.Message)"
    Say 'Ứng dụng PitoCORE vẫn dùng bình thường. Chạy lại bộ cài và chọn mục cài lõi để thử lại.' 'The PitoCORE app still works. Run Setup again and pick the core to retry.'
} finally {
    Write-Host ''
    [void](Read-Host $(if ($vietnamese) { 'Bấm Enter để đóng' } else { 'Press Enter to close' }))
}
