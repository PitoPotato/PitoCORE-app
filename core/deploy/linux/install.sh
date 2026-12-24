#!/usr/bin/env bash
pitocore_install() (
    set -euo pipefail
    umask 077
    local source=https://github.com/PitoPotato/PitoCORE-app/releases
    local share=$HOME/.local/share config=$HOME/.config/pitocore/config.toml
    local venv=$share/pitocore-venv data=$share/pitocore ledger=$share/.pitocore-linux tools=$share/pitocore-tools
    local unit=$HOME/.config/systemd/user/pitocore.service scratch= saved= config_copy= new_config=0
    local dropin=$unit.d/restic.conf service=pitocore.service
    local lang=${LC_ALL:-${LC_MESSAGES:-${LANG:-en}}} folder= family= tty=0 yes=0 dry=0 pair=1 docker=0 erase=0 remove=0
    local python= base= port= origin= dns= serve= route= user arch distro
    local restic=0 docker_source=0 active=0 enabled=0 interrupted=0 new_env=0 created_unit=0 created_route=0
    local created_dropin=0 restoring=0 release=0 socket entry word i
    local -a setting
    local -a packages=()

    say() { if [[ $lang == vi* ]]; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }
    fail() { say "$@" >&2; exit 1; }
    ask() {
        local answer
        (( tty )) || return 1
        say "$@" >&3
        read -r answer <&3 && [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
    }
    usage() {
        say 'Usage: install.sh [--from DIR] [--lang en|vi] [--yes] [--dry-run] [--with-docker] [--no-pair]' \
            'Cách dùng: install.sh [--from THƯ_MỤC] [--lang en|vi] [--yes] [--dry-run] [--with-docker] [--no-pair]'
        say '       install.sh uninstall [--delete-data] [--dry-run]' '       install.sh uninstall [--delete-data] [--dry-run]'
    }
    while (($#)); do
        case $1 in
            --lang) [[ ${2:-} == en || ${2:-} == vi ]] || { usage; exit 2; }; lang=$2; shift ;;
            --from) [[ -n ${2:-} ]] || { usage; exit 2; }; folder=$2; shift ;;
            --dry-run) dry=1 ;; --yes) yes=1 ;; --no-pair) pair=0 ;; --with-docker) docker=1 ;;
            uninstall) remove=1 ;; --delete-data) erase=1 ;;
            --help|-h) usage; exit 0 ;; *) usage; exit 2 ;;
        esac
        shift
    done
    (( remove || ! erase )) || { usage; exit 2; }
    [[ $(id -u) != 0 ]] || fail 'Run this as the regular Linux account that will run Core. Leave the root shell first.' \
        'Hãy thoát tài khoản root và chạy bằng tài khoản Linux sẽ sử dụng Core.'
    systemctl --user show-environment >/dev/null 2>&1 ||
        fail 'A running systemd user manager is required. Sign in directly as the Core account.' \
            'Cần systemd cho người dùng. Hãy đăng nhập trực tiếp bằng tài khoản chạy Core.'
    user=$(id -un)
    if { exec 3<>/dev/tty; } 2>/dev/null; then tty=1; fi

    # This helper handles structured data. Its output is consumed by the installer.
    py() {
        "$python" -I - "$@" <<'PY'
import base64, bz2, hashlib, http.client, json, re, shutil, socket, subprocess, sys, tempfile, tomllib
from contextlib import closing
from pathlib import Path
from urllib.parse import urlsplit

action, *args = sys.argv[1:]

def tailscale(*arguments):
    reply = subprocess.run(['tailscale', *arguments], capture_output=True, timeout=10, check=True)
    value = json.loads(reply.stdout) if reply.stdout.strip() != b'No serve config' else None
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise ValueError
    return value

def listeners(state, port):
    key = f':{port}'
    return (
        (state.get('TCP') or {}).get(str(port)),
        {k: v for k, v in (state.get('Web') or {}).items() if k.endswith(key)},
        {k: v for k, v in (state.get('AllowFunnel') or {}).items() if k.endswith(key)},
    )

def free(state, port):
    tcp, web, funnel = listeners(state, port)
    return tcp is None and not web and not funnel and all(
        free(child, port) for child in (state.get('Foreground') or {}).values()
    )

def available(port):
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(('127.0.0.1', port))
            return True
        except OSError:
            return False

def limited(path, size):
    if path.is_symlink() or not path.is_file():
        raise ValueError
    with path.open('rb') as file:
        content = file.read(size + 1)
    if len(content) > size:
        raise ValueError
    return content

try:
    if action in ('settings', 'write', 'delete-default'):
        path = Path(args[0])
        raw = tomllib.loads(path.read_text('utf-8')) if path.exists() else {}
        if action == 'delete-default':
            sys.exit(Path(raw.get('data_dir', args[1])).expanduser().resolve() != Path(args[1]).resolve())
        if action == 'settings':
            data = Path(raw.get('data_dir', '~/.local/share/pitocore')).expanduser().resolve()
            env = Path(args[1]).resolve()
            port, origin = raw.get('port', 8765), raw.get('public_url', '')
            if (type(port) is not int or not 1024 <= port <= 65535 or not isinstance(origin, str)
                    or any(c.isspace() for c in origin) or data.is_relative_to(env) or env.is_relative_to(data)):
                raise ValueError
            print(port, origin.rstrip('/') or '-', int('public_url' in raw), sep='\n')
        else:
            origin, port, docker = args[1:]
            public = f'public_url = {json.dumps(origin)}\n'
            if path.exists():
                if 'public_url' in raw or path.is_symlink():
                    raise ValueError
                # Root-level settings must precede any TOML tables.
                content, mode = public.encode() + path.read_bytes(), path.stat().st_mode & 0o777
            else:
                content = f'{public}port = {port}\nroots = ["~"]\n'
                if docker != '-':
                    content += f'\n[[docker]]\nname = "local"\nhost = {json.dumps(docker)}\n'
                content, mode = content.encode(), 0o600
            with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
                dest = Path(file.name)
                try:
                    file.write(content)
                    file.close()
                    dest.chmod(mode)
                    dest.replace(path)
                finally:
                    dest.unlink(missing_ok=True)
    elif action == 'port':
        print(next(p for p in range(8765, 65536) if available(p)))
    elif action == 'free':
        sys.exit(not available(int(args[0])))
    elif action == 'signed-in':
        sys.exit(tailscale('status', '--json').get('BackendState') != 'Running')
    elif action == 'tailnet':
        status = tailscale('status', '--json')
        name = status['Self']['DNSName'].rstrip('.').lower()
        if not re.fullmatch(r'[a-z0-9][a-z0-9.-]*\.ts\.net', name):
            raise ValueError
        print(name, int(name in [domain.rstrip('.').lower() for domain in status.get('CertDomains') or []]), sep='\n')
    elif action == 'configured-route':
        endpoint = urlsplit(args[0])
        if endpoint.scheme == 'https' and endpoint.hostname == args[1]:
            print(endpoint.port or 443)
    elif action == 'operator':
        prefs = tailscale('debug', 'prefs')
        user = prefs.get('OperatorUser', '')
        print('same' if user == args[0] else 'other' if user else 'unset')
    elif action in ('serve', 'route'):
        state = tailscale('serve', 'status', '--json')
        if action == 'serve':
            port = int(args[0])
            print(next(p for p in range(port, 65536) if free(state, p)))
        else:
            host, number, port = args
            tcp, web, funnel = listeners(state, int(number))
            expected = {f'{host}:{number}': {'Handlers': {'/': {'Proxy': f'http://127.0.0.1:{port}'}}}}
            if free(state, int(number)):
                print('free')
            elif (tcp == {'HTTPS': True} and web == expected and not any(funnel.values())
                  and all(free(child, int(number)) for child in (state.get('Foreground') or {}).values())):
                print('owned')
            else:
                print('other')
    elif action == 'manifest':
        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.asymmetric import ec
        from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
        root = Path(args[0])
        manifest = limited(root / 'release.json', 16384)
        sig = limited(root / 'release.sig', 64)
        point = base64.b64decode('3cbsKavBNjwmGSS34MCDmOEy6yUtC0kyRllJnanu1dDByzX3cGahfDgzskQetfp821hbS3UP0uuKgWeUQA6YWw==')
        key = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), b'\x04' + point)
        if len(sig) != 64:
            raise ValueError
        key.verify(encode_dss_signature(int.from_bytes(sig[:32], 'big'), int.from_bytes(sig[32:], 'big')),
                   manifest, ec.ECDSA(hashes.SHA256()))
        info = json.loads(manifest)
        version = info['version']
        if not re.fullmatch(r'(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}', version):
            raise ValueError
        item = info['files']['core']
        name = f'pitocore-{version}-py3-none-any.whl'
        size, digest = item['size'], item['sha256']
        if (item['name'] != name or type(size) is not int or not 0 < size <= 512 * 1024**2
                or not re.fullmatch(r'[a-f0-9]{64}', digest)):
            raise ValueError
        print(version, name, size, digest, sep='\n')
    elif action in ('wheel', 'restic'):
        path, destination = map(Path, args[:2])
        size, digest = int(args[2]), args[3]
        if path.is_symlink() or not path.is_file() or path.stat().st_size != size:
            raise ValueError
        if action == 'wheel' and path != destination:
            with path.open('rb') as file, destination.open('xb') as output:
                remaining = size + 1
                while remaining and (block := file.read(min(remaining, 1024 * 1024))):
                    output.write(block)
                    remaining -= len(block)
            path = destination
        with path.open('rb') as file:
            if path.stat().st_size != size or hashlib.file_digest(file, 'sha256').hexdigest() != digest:
                raise ValueError
            if action == 'restic':
                file.seek(0)
                with bz2.BZ2File(file) as compressed, destination.open('xb') as output:
                    shutil.copyfileobj(compressed, output)
                destination.chmod(0o700)
    elif action == 'hello':
        path = Path(args[1])
        login = tomllib.loads(path.read_text('utf-8')).get('tailscale_user', '').strip().lower()
        headers = {'Tailscale-User-Login': login} if login else {}
        with closing(http.client.HTTPConnection('127.0.0.1', int(args[0]), timeout=2)) as connection:
            connection.request('GET', '/api/v1/hello', headers=headers)
            reply = connection.getresponse()
            body = json.loads(reply.read(4096))
        sys.exit(not (reply.status == 200 and body.get('api') == 1 and body.get('machine_id')))
except Exception:
    sys.exit(1)
PY
    }

    unit_text() {
        cat <<'UNIT'
[Unit]
Description=PitoCORE private host API

[Service]
Type=simple
ExecStart=%h/.local/share/pitocore-venv/bin/pitocore serve
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
UNIT
    }
    dropin_text() {
        printf '[Service]\nEnvironment="PATH=%%h/.local/share/pitocore-tools:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"\n'
    }
    owned_unit() {
        [[ -f $ledger/unit && ! -L $unit ]] && cmp -s -- "$unit" <(unit_text)
    }
    record() {
        local temp
        temp=$(mktemp "$ledger/.entry.XXXXXXXX")
        printf '%s\n' "${2:-}" >"$temp"
        mv -fT -- "$temp" "$ledger/$1"
    }
    lock() {
        mkdir -p -- "$ledger"
        [[ ! -L $ledger && -O $ledger && $(stat -c %a -- "$ledger") == 700 ]] ||
            fail 'The installer ledger must be a private directory owned by this account.' \
                'Thư mục sổ cài đặt phải riêng tư và thuộc tài khoản này.'
        exec 9<"$ledger"
        flock -n 9 || fail 'Another installer is running.' 'Đang có trình cài đặt khác chạy.'
    }
    valid_python() { "$1" -I -c 'import sys; sys.exit(sys.version_info < (3, 11))' >/dev/null 2>&1; }
    find_python() {
        local name path
        for name in python3 python3.{11..16}; do
            path=$(type -P "$name") || continue
            if valid_python "$path" && { [[ $1 == any ]] ||
                "$path" -I -c 'import ensurepip, venv' >/dev/null 2>&1; }; then
                printf '%s\n' "$path"; return
            fi
        done
        return 1
    }
    forget_route() {
        local host public core state
        [[ -f $ledger/serve ]] || return 0
        read -r host public core <"$ledger/serve" || return 1
        [[ $host =~ ^[a-z0-9][a-z0-9.-]*\.ts\.net$ && $public =~ ^[0-9]{1,5}$ && $core =~ ^[0-9]{1,5}$ ]] || return 1
        state=$(py route "$host" "$public" "$core") || return 1
        if [[ $state == owned ]]; then
            tailscale serve "--https=$public" off >/dev/null 2>&1 || return 1
        elif [[ $state == other ]]; then
            say 'The recorded Serve port was changed. Its current routes were kept.' \
                'Cổng Serve đã thay đổi. Các tuyến hiện tại được giữ lại.'
        fi
        rm -- "$ledger/serve"
    }
    if (( remove )); then
        [[ -d $ledger ]] || { say 'No installer ledger was found.' 'Không tìm thấy sổ cài đặt.'; exit 0; }
        say 'Remove recorded service, environment, Serve route and private Restic. Keep system packages and tmux sessions.' \
            'Gỡ dịch vụ, môi trường, tuyến Serve và Restic riêng đã ghi. Giữ các gói hệ thống và phiên tmux.'
        if (( erase )); then
            say 'Also delete the settings and default data, including paired devices.' \
                'Xóa cả cấu hình và dữ liệu mặc định, gồm thiết bị đã ghép đôi.'
        fi
        for entry in packages tailscale docker linger; do
            if [[ -f $ledger/$entry ]]; then printf '  %s: %s\n' "$entry" "$(<"$ledger/$entry")"; fi
        done
        (( ! dry )) || exit 0
        lock
        python=$(find_python any || true)
        if [[ ! $python && -x $venv/bin/python ]]; then python=$venv/bin/python; fi
        if (( erase )); then
            if ! owned_unit && { [[ -f $unit ]] || systemctl --user is-active --quiet "$service"; }; then
                fail 'Remove the existing service before deleting its settings and data.' \
                    'Hãy gỡ dịch vụ có sẵn trước khi xóa cấu hình và dữ liệu của nó.'
            fi
            [[ $python && ! -L $config && ! -L $data ]] && py delete-default "$config" "$data" ||
                fail 'Cannot verify the default data directory. Keep the settings and data.' \
                    'Không xác minh được thư mục dữ liệu mặc định. Hãy giữ cấu hình và dữ liệu.'
            say 'Type DELETE to remove settings and data:' 'Gõ DELETE để xóa cấu hình và dữ liệu:' >&2
            (( tty )) && read -r word <&3 && [[ $word == DELETE ]] ||
                fail 'Data removal cancelled.' 'Đã hủy xóa dữ liệu.'
        fi
        forget_route || fail 'Cannot safely read or remove the recorded Serve route.' 'Không thể đọc hoặc gỡ tuyến Serve an toàn.'
        if owned_unit; then
            systemctl --user disable --now "$service"
            rm -- "$unit" "$ledger/unit"
        elif [[ -f $unit ]]; then
            say 'The existing service was kept.' 'Dịch vụ có sẵn được giữ lại.'
        fi
        if [[ -f $ledger/restic-dropin ]] && cmp -s -- "$dropin" <(dropin_text); then
            rm -- "$dropin" "$ledger/restic-dropin"; rmdir -- "$unit.d" 2>/dev/null || true
        fi
        systemctl --user daemon-reload
        if [[ -f $ledger/venv && ! -f $unit ]]; then rm -rf -- "$venv"; rm -- "$ledger/venv"; fi
        if [[ -f $ledger/restic && ! -f $dropin ]]; then rm -f -- "$tools/restic" "$ledger/restic"; rmdir -- "$tools" 2>/dev/null || true; fi
        if (( erase )); then rm -f -- "$config"; rm -rf -- "$data"; fi
        exit 0
    fi

    distro=$(cat /etc/os-release)
    arch=$(uname -m)
    local asset hash id_like
    case $arch in
        x86_64) asset=amd64; hash=680838f19d67151adba227e1570cdd8af12c19cf1735783ed1ba928bc41f363d ;;
        aarch64) asset=arm64; hash=87f53fddde38764095e9c058a3b31834052c37e5826d2acf34e18923c006bd45 ;;
        *) fail 'Supported architectures are x86_64 and aarch64.' 'Kiến trúc hỗ trợ: x86_64 và aarch64.' ;;
    esac
    os_value() { sed -n "s/^$1=//p" <<<"$distro" | tr -d '"'; }
    id_like=" $(os_value ID) $(os_value ID_LIKE) "
    say "Distribution: $(os_value PRETTY_NAME); architecture: $arch" "Bản phân phối: $(os_value PRETTY_NAME); kiến trúc: $arch"
    local version python_package docker_package
    version=$(os_value VERSION_ID)
    case $id_like in
        *' debian '*|*' ubuntu '*)
            family=apt; python_package=python3; docker_package=docker.io
            if [[ $version == 22.04 || $version == 20.04 || $id_like == *' debian '* && $version == 11 ]]; then
                python_package=python3.11
            fi ;;
        *' rhel '*|*' fedora '*|*' centos '*)
            family=dnf; python_package=python3; docker_package=moby-engine
            if [[ $version == 9 || $version == 9.* ]]; then python_package=python3.12; fi ;;
        *' arch '*|*' manjaro '*) family=pacman; python_package=python; docker_package=docker ;;
        *' suse '*|*' opensuse '*|*' opensuse-leap '*|*' opensuse-tumbleweed '*|*' sles '*)
            family=zypper; python_package=python311; docker_package=docker ;;
        *) fail 'This distribution has no supported package manager.' 'Bản phân phối này không có trình gói được hỗ trợ.' ;;
    esac
    python=$(find_python any || true)
    base=$(find_python venv || true)
    if [[ ! $base ]]; then
        packages+=("$python_package")
        if [[ $family == apt ]]; then packages+=("$python_package-venv"); fi
        if [[ $family == zypper ]]; then packages+=(python311-pip); fi
    fi
    tmux_ok() { [[ $(tmux -V 2>/dev/null) =~ ^tmux\ (3\.([2-9]|[1-9][0-9]+)|[4-9][0-9]*\.[0-9]+|[1-9][0-9]+\.[0-9]+)[a-z]?$ ]]; }
    restic_ok() {
        local result
        result=$("$1" version 2>/dev/null) || return 1
        [[ $result =~ ^restic\ ([1-9][0-9]*\.[0-9]+|0\.(1[7-9]|[2-9][0-9]|[1-9][0-9]{2,}))\.[0-9]+([[:space:]]|$) ]]
    }
    candidate() {
        case $family in
            apt) LC_ALL=C apt-cache policy restic | awk '/Candidate:/ {print $2; exit}' ;;
            dnf) LC_ALL=C dnf -C -q list --available restic | awk '/^restic\./ {print $2; exit}' ;;
            pacman) LC_ALL=C pacman -Si restic | awk '/^Version / {print $3; exit}' ;;
            zypper) LC_ALL=C zypper --no-refresh search -sx restic | awk -F '|' '$2 ~ /^ *restic *$/ {gsub(/ /,"",$4); print $4; exit}' ;;
        esac
    }
    tmux_ok || packages+=(tmux)
    if ! restic_ok restic && ! { [[ -f $ledger/restic ]] && restic_ok "$tools/restic"; }; then
        local offered
        offered=$(candidate 2>/dev/null || true); offered=${offered##*:}
        if [[ $offered =~ ^([1-9][0-9]*\.[0-9]+|0\.(1[7-9]|[2-9][0-9]|[1-9][0-9]{2,}))\.[0-9]+ ]]; then
            packages+=(restic)
        else
            restic=1
        fi
    fi
    local install_ts=0 login=1 linger=1 have_config=0 has_origin=0 socks=- rows operator planned= core_port
    if ! command -v tailscale >/dev/null; then install_ts=1
    elif [[ $python ]] && py signed-in; then login=0
    fi
    if [[ $folder ]]; then
        [[ -d $folder ]] || fail 'The release folder does not exist.' 'Thư mục bản phát hành không tồn tại.'
    fi
    if [[ ! $folder ]] || (( restic || install_ts )); then command -v curl >/dev/null || packages+=(curl); fi
    if command -v docker >/dev/null && docker --version >/dev/null 2>&1; then
        for socket in "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/docker.sock" /var/run/docker.sock; do
            if docker --host "unix://$socket" version --format '{{.Server.Version}}' >/dev/null 2>&1; then
                socks=unix://$socket; break
            fi
        done
        if [[ ! -e $config && $socks != - ]] && (( ! dry )) &&
            { (( docker && yes )) || { (( ! yes )) && ask 'Add this Docker source to the new settings? [y/N]' \
                'Thêm nguồn Docker này vào cấu hình mới? [y/N]'; }; }; then docker_source=1; fi
    elif (( docker )) || { (( ! dry && ! yes )) && ask \
        'Install Docker? Membership in the docker group grants root access. [y/N]' \
        'Cài Docker? Thành viên nhóm docker có quyền root. [y/N]'; }; then
        packages+=("$docker_package"); docker=2
    fi
    (( docker_source )) || socks=-
    if [[ -L $config && ! -e $config ]]; then
        fail 'The settings path is a dangling symbolic link.' 'Đường dẫn cấu hình là liên kết tượng trưng bị hỏng.'
    fi
    [[ ! -e $config ]] || have_config=1
    loginctl show-user "$user" -p Linger --value 2>/dev/null | grep -qx yes && linger=0
    local fragment
    fragment=$(systemctl --user show "$service" -p FragmentPath --value 2>/dev/null || true)
    [[ ! $fragment || $fragment == "$unit" || $fragment -ef $unit ]] ||
        fail 'The user service is defined at a different path.' 'Dịch vụ người dùng được định nghĩa ở đường dẫn khác.'
    read_settings() {
        if (( have_config )); then
            rows=$(py settings "$config" "$venv") ||
                fail 'Existing settings could not be read safely.' 'Không thể đọc cấu hình hiện tại an toàn.'
            mapfile -t setting <<<"$rows"
            port=${setting[0]} origin=${setting[1]} has_origin=${setting[2]}
        else
            port=$(py port) || fail 'No free loopback port was found.' 'Không tìm thấy cổng loopback trống.'
            origin=-
        fi
    }
    if [[ $python ]]; then read_settings; fi
    if [[ $python ]] && (( ! login && ! has_origin )); then planned=$(py serve 8445 || true); fi

    say 'Proposed installation changes:' 'Các thay đổi cài đặt dự kiến:'
    say '  Requirements: Python 3.11+ with venv, tmux 3.2+, Restic 0.17+.' \
        '  Yêu cầu: Python 3.11+ có venv, tmux 3.2+, Restic 0.17+.'
    printf '  %s: %s\n' "$family" "${packages[*]:--}"
    (( ! install_ts )) || say '  Download and run the official Tailscale installer (uses sudo).' '  Tải và chạy trình cài chính thức của Tailscale (dùng sudo).'
    (( ! login )) || say '  Sign in with sudo tailscale up if needed.' '  Đăng nhập bằng sudo tailscale up nếu cần.'
    (( docker != 2 )) || say '  Install Docker. The docker group grants root access.' '  Cài Docker. Nhóm docker có quyền root.'
    (( ! docker_source )) || say '  Add the accessible Docker source to the new settings.' '  Thêm nguồn Docker truy cập được vào cấu hình mới.'
    (( ! restic )) || say "  Download verified Restic 0.18.1 ($asset) to $tools and configure $dropin." \
        "  Tải Restic 0.18.1 đã xác minh ($asset) vào $tools và cấu hình $dropin."
    if (( ! restic )) && [[ -f $ledger/restic && ! -e $dropin ]]; then
        say "  Repair private Restic configuration: $dropin." "  Khôi phục cấu hình Restic riêng: $dropin."
    fi
    if [[ $folder ]]; then say '  Read the signed release from the supplied folder.' '  Đọc bản phát hành đã ký từ thư mục được cung cấp.'
    else say '  Download the signed manifest and wheel from GitHub Releases.' '  Tải bản kê đã ký và wheel từ GitHub Releases.'; fi
    say "  Install Python dependencies from PyPI as needed; create or update $venv." \
        "  Cài thư viện Python từ PyPI nếu cần; tạo hoặc cập nhật $venv."
    say "  Settings: $config (dated backup before adding a missing public_url); default data: $data." \
        "  Cấu hình: $config (sao lưu có ngày trước khi thêm public_url còn thiếu); dữ liệu mặc định: $data."
    say "  Loopback port: ${port:-first free from 8765}; create or retain $unit." \
        "  Cổng loopback: ${port:-cổng trống đầu tiên từ 8765}; tạo hoặc giữ $unit."
    say "  Reload changed units, enable and start $service as needed. Ledger: $ledger." \
        "  Nạp lại unit đã đổi, bật và chạy $service nếu cần. Sổ cài đặt: $ledger."
    (( ! linger )) || say '  Enable lingering for this account (may use sudo).' '  Bật chế độ chạy khi đăng xuất (có thể dùng sudo).'
    if (( has_origin )); then
        say '  Tailscale Serve: retain the configured origin and repair a missing installer route.' \
            '  Tailscale Serve: giữ địa chỉ hiện tại và sửa tuyến của trình cài nếu bị thiếu.'
    else
        say "  Tailscale Serve HTTPS port: ${planned:-first free from 8445}." \
            "  Cổng HTTPS Tailscale Serve: ${planned:-cổng trống đầu tiên từ 8445}."
    fi
    say '  Allow this account to operate Serve if a new route needs it, using sudo tailscale set --operator.' \
        '  Cho phép tài khoản này quản lý Serve nếu cần tuyến mới, bằng sudo tailscale set --operator.'
    (( ! dry )) || exit 0
    (( yes )) || ask 'Apply these changes? [y/N]' 'Áp dụng các thay đổi này? [y/N]' ||
        fail 'Installation cancelled. For unattended use, pass --yes.' 'Đã hủy cài đặt. Thêm --yes để chạy tự động.'

    lock
    scratch=$(mktemp -d "$share/.pitocore-install.XXXXXXXX")
    finish() {
        local status=$?
        trap - EXIT
        if (( status && ! release )); then
            set +e
            if (( interrupted || new_env )) && ! systemctl --user stop "$service" >/dev/null 2>&1; then
                restoring=1
            fi
            if (( enabled )); then systemctl --user disable "$service" >/dev/null 2>&1; fi
            if (( new_env && ! restoring )); then rm -rf -- "$venv"; fi
            if [[ $saved ]]; then
                if (( ! restoring )) && mv -T -- "$saved" "$venv"; then
                    say 'The previous Python environment was restored.' 'Đã khôi phục môi trường Python trước đó.'
                else
                    restoring=1
                    say "Restore failed. Previous environment: $saved" "Khôi phục thất bại. Môi trường trước đó: $saved" >&2
                fi
            fi
            if [[ $config_copy ]]; then cp -p -- "$config_copy" "$config"
            elif (( new_config )); then rm -f -- "$config"; fi
            if (( created_route )); then forget_route || true; fi
            if (( created_unit )); then rm -f -- "$unit" "$ledger/unit"; fi
            if (( created_dropin )); then rm -f -- "$dropin" "$ledger/restic-dropin"; fi
            if (( created_unit || created_dropin )); then systemctl --user daemon-reload >/dev/null 2>&1; fi
            if (( active && interrupted && ! restoring )) && ! systemctl --user start "$service"; then
                say 'The previous service did not restart. See journalctl --user -u pitocore.service.' \
                    'Dịch vụ trước đó không khởi động lại. Xem journalctl --user -u pitocore.service.' >&2
            fi
        fi
        if (( ! restoring )); then rm -rf -- "$scratch"; fi
        exit "$status"
    }
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    download() (
        local url=$1 path=$2 size=$3
        ulimit -f "$((size / 1024 + 2))"
        curl -q --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 180 \
            --user-agent PitoCORE --max-filesize "$size" --output "$path" --write-out '%{http_code}' -- "$url"
    )
    manifest() {
        local status
        status=$(download "$source/latest/download/release.json" "$scratch/release.json" 16384) || {
            [[ $status == 404 ]] || fail 'Release metadata could not be downloaded.' 'Không thể tải thông tin bản phát hành.'
        }
        if [[ $status == 404 ]]; then
            say 'No public release is available yet.' 'Chưa có bản phát hành công khai.'; exit 0
        fi
        [[ $status == 200 && $(download "$source/latest/download/release.sig" "$scratch/release.sig" 64) == 200 ]] ||
            fail 'Release metadata could not be downloaded.' 'Không thể tải thông tin bản phát hành.'
    }
    if [[ ! $folder ]] && command -v curl >/dev/null; then manifest; fi
    if (("${#packages[@]}")); then
        case $family in
            apt) sudo apt-get update && sudo apt-get install -y -- "${packages[@]}" ;;
            dnf) sudo dnf install -y -- "${packages[@]}" ;;
            pacman) sudo pacman -S --needed --noconfirm -- "${packages[@]}" ;;
            zypper) sudo zypper --non-interactive install -- "${packages[@]}" ;;
        esac || fail 'Package installation failed. A distribution Python 3.11+ with venv is required.' \
            'Cài gói thất bại. Cần Python 3.11+ có venv từ bản phân phối.'
        record packages "$(printf '%s\n' "$([[ ! -f $ledger/packages ]] || cat -- "$ledger/packages")" "${packages[@]}" |
            tr ' ' '\n' | sed '/^$/d' | sort -u | paste -sd ' ')"
        if (( docker == 2 )); then record docker "$docker_package"; fi
    fi
    base=$(find_python venv) || fail 'No distribution Python 3.11+ with venv is available.' 'Không có Python 3.11+ kèm venv từ bản phân phối.'
    python=$base
    tmux_ok || fail 'tmux 3.2 or newer is required from the distribution.' 'Cần tmux 3.2 trở lên từ bản phân phối.'
    if [[ ! $folder ]]; then [[ -f $scratch/release.sig ]] || manifest; folder=$scratch; fi
    local -a pip=( -I -m pip --isolated --disable-pip-version-check --no-input )
    pip_run() { PIP_CONFIG_FILE=/dev/null "$1" "${pip[@]}" "${@:2}"; }
    if [[ -x $venv/bin/python ]] && "$venv/bin/python" -I -c 'import cryptography' 2>/dev/null; then
        python=$venv/bin/python
    else
        "$base" -I -m venv "$scratch/verify"
        python=$scratch/verify/bin/python
        pip_run "$python" install --index-url https://pypi.org/simple --only-binary :all: 'cryptography>=42'
    fi
    rows=$(py manifest "$folder") ||
        fail 'The release signature or manifest is invalid.' 'Chữ ký hoặc bản kê phát hành không hợp lệ.'
    local -a signed
    mapfile -t signed <<<"$rows"
    local wheel=$scratch/${signed[1]} changed=1
    if [[ -x $venv/bin/python && -f $ledger/wheel && $(<"$ledger/wheel") == "${signed[3]}" ]] &&
        "$venv/bin/python" -I -c 'import aiohttp, cryptography, psutil, segno' >/dev/null 2>&1 &&
        "$venv/bin/python" -I -m pitocore check --update "${signed[0]}" >/dev/null 2>&1; then changed=0; fi
    if (( changed )) && [[ $folder == "$scratch" ]]; then
        [[ $(download "$source/download/v${signed[0]}/${signed[1]}" "$wheel" "${signed[2]}") == 200 ]] ||
            fail 'The wheel could not be downloaded.' 'Không thể tải wheel.'
    fi
    if (( changed )) || [[ $folder != "$scratch" ]]; then
        py wheel "$folder/${signed[1]}" "$wheel" "${signed[2]}" "${signed[3]}" ||
            fail 'The wheel size or SHA-256 does not match.' 'Kích thước hoặc SHA-256 của wheel không khớp.'
    fi
    if (( changed )); then
        pip_run "$python" download --index-url https://pypi.org/simple --only-binary :all: \
            --dest "$scratch" "$wheel[core]"
    fi
    python=$base
    if [[ ! $port ]]; then read_settings; fi
    if (( install_ts )); then
        [[ $(download https://tailscale.com/install.sh "$scratch/tailscale.sh" 1048576) == 200 ]] ||
            fail 'The Tailscale installer could not be downloaded.' 'Không thể tải trình cài Tailscale.'
        bash "$scratch/tailscale.sh"
        record tailscale official
    fi
    if ! py signed-in; then
        sudo tailscale up
        for ((i=0; i<30; i++)); do py signed-in && break; sleep 1; done
        py signed-in || fail 'Sign in to Tailscale and rerun the installer.' 'Hãy đăng nhập Tailscale rồi chạy lại trình cài.'
    fi
    local -a tailnet
    rows=$(py tailnet || true)
    mapfile -t tailnet <<<"$rows"
    dns=${tailnet[0]}
    local configured=
    if [[ $dns && $origin != - ]]; then configured=$(py configured-route "$origin" "$dns" || true); fi
    if (( ! has_origin )); then
        [[ $dns ]] || fail 'Enable MagicDNS in the tailnet DNS settings and rerun.' \
            'Hãy bật MagicDNS trong cài đặt DNS của tailnet rồi chạy lại.'
    fi
    if (( ! has_origin )) || [[ $configured ]]; then
        [[ ${tailnet[1]} == 1 ]] || fail \
            'Open https://login.tailscale.com/admin/dns and choose HTTPS Certificates → Enable HTTPS.' \
            'Mở https://login.tailscale.com/admin/dns và chọn HTTPS Certificates → Enable HTTPS.'
    fi
    if (( ! has_origin )); then
        serve=${planned:-$(py serve 8445 || true)}
        [[ $serve ]] || fail 'Cannot find a free Tailscale Serve port.' 'Không tìm được cổng Tailscale Serve trống.'
        origin=https://$dns:$serve
    elif [[ -f $ledger/serve ]]; then
        read -r dns serve core_port <"$ledger/serve"
        if [[ $origin != "https://$dns:$serve" || $port != "$core_port" ]]; then serve=; fi
    elif [[ $configured ]] && (( configured >= 8445 )); then
        if [[ $(py route "$dns" "$configured" "$port") == free ]]; then serve=$configured; fi
    fi
    if [[ $serve && $(py route "$dns" "$serve" "$port") == free ]]; then
        operator=$(py operator "$user") || fail 'Cannot verify the current Tailscale operator.' 'Không xác minh được tài khoản quản lý Tailscale.'
        case $operator in
            unset) sudo tailscale set "--operator=$user" ;;
            other) fail 'Ask the tailnet administrator to give this account Serve access, then rerun.' \
                'Hãy nhờ quản trị viên tailnet cấp quyền Serve cho tài khoản này rồi chạy lại.' ;;
        esac
    fi
    if (( restic )); then
        local archive=$scratch/restic.bz2
        [[ $(download "https://github.com/restic/restic/releases/download/v0.18.1/restic_0.18.1_linux_$asset.bz2" "$archive" 33554432) == 200 ]] &&
            py restic "$archive" "$scratch/restic" "$(wc -c <"$archive")" "$hash" ||
            fail 'Restic download or SHA-256 verification failed.' 'Tải hoặc xác minh SHA-256 của Restic thất bại.'
        [[ ! -e $tools/restic || -f $ledger/restic ]] || fail 'The private Restic path is already in use.' 'Đường dẫn Restic riêng đã được sử dụng.'
        mkdir -p -- "$tools"
        [[ ! -L $tools && -O $tools && $(stat -c %a -- "$tools") == 700 ]] ||
            fail 'The Restic tools directory must be private and owned by this account.' \
                'Thư mục công cụ Restic phải riêng tư và thuộc tài khoản này.'
        record restic 0.18.1
        mv -fT -- "$scratch/restic" "$tools/restic"
    fi
    if systemctl --user is-active --quiet "$service"; then active=1; fi
    if (( changed && active )); then interrupted=1; systemctl --user stop "$service"; fi
    if (( changed || ! active )); then
        py free "$port" || fail 'The configured loopback port is busy.' 'Cổng loopback đã cấu hình đang bận.'
    fi
    [[ ! -L $venv && ! -L $unit ]] || fail 'The environment or unit is a symbolic link.' 'Môi trường hoặc unit là liên kết tượng trưng.'
    if (( changed )); then
        if [[ -d $venv ]]; then
            mv -T -- "$venv" "$scratch/previous-env"
            saved=$scratch/previous-env
        fi
        new_env=1
        "$base" -I -m venv "$venv"
        pip_run "$venv/bin/python" install --no-index --find-links "$scratch" "$wheel[core]"
    fi
    export PITOCORE_CONFIG=$config
    if (( ! has_origin )); then
        mkdir -p -- "${config%/*}"
        if (( have_config )); then
            [[ ! -L $config ]] || fail 'The settings path is a symbolic link.' 'Đường dẫn cấu hình là liên kết tượng trưng.'
            local backup
            backup=$(mktemp "$config.$(date +%Y%m%d-%H%M%S).XXXXXXXX.bak")
            cp -p -- "$config" "$backup"
            config_copy=$backup
        else
            new_config=1
        fi
        py write "$config" "$origin" "$port" "$socks"
    fi
    "$venv/bin/python" -I -m pitocore check --update "${signed[0]}" >/dev/null 2>&1 ||
        fail 'Core or its settings did not pass validation.' 'Core hoặc cấu hình không vượt qua kiểm tra.'
    if [[ ! -e $unit ]]; then
        mkdir -p -- "${unit%/*}"
        created_unit=1
        unit_text >"$unit"
        record unit
    fi
    if [[ -f $ledger/restic && ! -e $dropin ]]; then
        mkdir -p -- "$unit.d"
        created_dropin=1
        dropin_text >"$dropin"
        record restic-dropin
    fi
    if (( created_unit || created_dropin )); then systemctl --user daemon-reload; fi
    if ! systemctl --user is-enabled --quiet "$service"; then
        enabled=1; systemctl --user enable "$service"
    fi
    if (( linger )); then
        loginctl enable-linger "$user" || sudo loginctl enable-linger "$user"
        record linger enabled
    fi
    if (( active && ! changed )) && { (( created_dropin || new_config )) || [[ $config_copy ]]; }; then
        interrupted=1; systemctl --user restart "$service" ||
            fail 'Core could not restart. See journalctl --user -u pitocore.service.' \
                'Core không khởi động lại được. Xem journalctl --user -u pitocore.service.'
    elif (( ! active || changed )); then
        interrupted=1; systemctl --user start "$service" ||
            fail 'Core could not start. See journalctl --user -u pitocore.service.' \
                'Core không khởi động được. Xem journalctl --user -u pitocore.service.'
    fi
    local ready=0
    for ((i=0; i<30; i++)); do
        if systemctl --user is-active --quiet "$service" && py hello "$port" "$config"; then ready=1; break; fi
        sleep 1
    done
    (( ready )) || fail 'Core did not answer /hello. See journalctl --user -u pitocore.service.' \
        'Core không phản hồi /hello. Xem journalctl --user -u pitocore.service.'
    if [[ $serve ]]; then
        route=$(py route "$dns" "$serve" "$port") ||
            fail 'Cannot verify the selected Serve port.' 'Không xác minh được cổng Serve đã chọn.'
        if [[ $route == free ]]; then
            record serve "$dns $serve $port"
            created_route=1
            tailscale serve --bg "--https=$serve" "http://127.0.0.1:$port" >/dev/null 2>&1 ||
                fail 'Serve failed. Check HTTPS Certificates at https://login.tailscale.com/admin/dns.' \
                    'Serve thất bại. Kiểm tra HTTPS Certificates tại https://login.tailscale.com/admin/dns.'
        elif [[ $route != owned || ! -f $ledger/serve ]]; then
            fail 'The chosen Serve port is already in use. Existing routes were kept.' \
                'Cổng Serve đã được sử dụng. Các tuyến hiện tại được giữ lại.'
        fi
    fi
    if (( new_env )) && [[ ! $saved ]]; then record venv; fi
    if (( changed )); then record wheel "${signed[3]}"; fi
    release=1
    if (( pair && tty )) && [[ $origin != - ]]; then
        local allow=control,files,terminal,agents,ports
        say 'Now pair a device: open PitoCORE on it, choose to pair a machine and scan the code.' \
            'Bây giờ ghép một thiết bị: mở PitoCORE trên thiết bị đó, chọn Ghép máy mới rồi quét mã.' >&3
        if ask 'Only let this device watch? Otherwise it can do what this account can: terminal, files, services. [y/N]' \
            'Chỉ cho thiết bị này xem? Nếu không, nó làm được mọi việc tài khoản này làm được: terminal, file, dịch vụ. [y/N]'
        then allow=; fi
        "$venv/bin/pitocore" pair ${allow:+--allow "$allow"} <&3 >&3 || true
    fi
    say "Status: PitoCORE ${signed[0]} is running." "Trạng thái: PitoCORE ${signed[0]} đang chạy."
    say 'Pair another device: ~/.local/share/pitocore-venv/bin/pitocore pair --allow control,files,terminal,agents,ports' \
        'Ghép thiết bị khác: ~/.local/share/pitocore-venv/bin/pitocore pair --allow control,files,terminal,agents,ports'
    say "Remove: curl -fsSL $source/latest/download/install.sh | bash -s -- uninstall" \
        "Gỡ cài đặt: curl -fsSL $source/latest/download/install.sh | bash -s -- uninstall"
)
if true; then pitocore_install "$@"; fi
