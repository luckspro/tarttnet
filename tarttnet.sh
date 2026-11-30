#!/usr/bin/env bash
set +x
set -Eeuo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
unset SSLKEYLOGFILE

BASE=/opt/tarttnet
STATE=/etc/tarttnet
UNITS=/etc/systemd/system
SERVICE=tarttnet.service
RENEW=tarttnet-renew.service
TIMER=tarttnet-renew.timer
CURRENT=$BASE/sing-box
CONFIG=$STATE/config.json
LINKS=$STATE/links.txt

say() { printf '%s\n' "$*" >&2; }
die() { say "错误：$*"; exit 1; }
exists() { [[ -e $1 || -L $1 ]]; }

usage() {
    cat <<'EOF'
TarttNet · Debian 13 amd64
  sudo bash tarttnet.sh install [--domain FQDN] [--ipv4 PUBLIC_IP]
      [--acme auto|dns|http] [--token-file ROOT_ONLY_FILE]
      [--email EMAIL] [--reality-host FQDN]
  sudo bash tarttnet.sh links
  sudo bash tarttnet.sh status
  sudo bash tarttnet.sh update
  sudo bash tarttnet.sh rollback

auto 有 token 文件时选 DNS-01，否则交互选择，无终端时选 HTTP-01。
--token-file 为仅 root 可读的单行原始 token 文件。
EOF
}

prompt() {
    local message=$1
    IFS= read -r -p "$message" REPLY </dev/tty || die '无法读取终端输入。'
}

normalize_domain() {
    local name=${1%.} label
    name=${name,,}
    local -a labels
    [[ ${#name} -le 253 && $name == *.* && $name != *..* && $name != *. ]] || return 1
    IFS=. read -ra labels <<< "$name"
    for label in "${labels[@]}"; do
        [[ $label =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
    done
    [[ ${labels[-1]} =~ [a-z] ]] || return 1
    printf '%s\n' "$name"
}

global_ipv4() {
    python3 - "$1" <<'PY'
import ipaddress
import sys

try:
    address = ipaddress.IPv4Address(sys.argv[1])
except ValueError:
    sys.exit(1)
sys.exit(not (address.is_global and not address.is_multicast))
PY
}

get() {
    curl -q -4 --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --fail --silent --show-error --location --retry 2 --connect-timeout 10 --max-time 120 "$@"
}

listeners() {
    case $1 in
        tcp) ss -H -ltnp "sport = :$2" ;;
        udp) ss -H -lunp "sport = :$2" ;;
    esac
}

free_port() {
    local listeners_found
    listeners_found=$(listeners "$1" "$2") || die '无法检查监听端口。'
    [[ -z $listeners_found ]] || die "$1/$2 已被占用。请使用 ss 检查现有服务。"
}

fetch_binary() {
    local release tag digest url archive
    get https://api.github.com/repos/SagerNet/sing-box/releases/latest -o "$scratch/release.json"
    release=$(python3 - "$scratch/release.json" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    release = json.load(source)
tag = release["tag_name"]
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag) or release["prerelease"] or release["draft"]:
    sys.exit("Expected an official stable release.")
name = f"sing-box-{tag[1:]}-linux-amd64.tar.gz"
url = f"https://github.com/SagerNet/sing-box/releases/download/{tag}/{name}"
asset, = (item for item in release["assets"] if item["name"] == name)
digest = asset.get("digest") or ""
if asset["browser_download_url"] != url or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    sys.exit("Expected an official asset URL and SHA-256 digest.")
print(tag, digest[7:], url)
PY
    )
    read -r tag digest url <<< "$release"
    candidate_version=$tag
    archive=$scratch/release.tar.gz
    say "获取 sing-box 官方稳定版 $tag"
    get "$url" -o "$archive"
    printf '%s  %s\n' "$digest" "$archive" | sha256sum --check --status
    tar -xOzf "$archive" "sing-box-${tag#v}-linux-amd64/sing-box" > "$scratch/sing-box"
    chmod 0700 "$scratch/sing-box"
    local version_output
    version_output=$("$scratch/sing-box" version)
    [[ ${version_output%%$'\n'*} == "sing-box version ${tag#v}" ]] || die '二进制版本和发行版本不一致。'
}

check_config() {
    "$1" check -c "$CONFIG" > "$scratch/check.log" 2>&1 ||
        die 'sing-box 配置校验失败。配置含凭据，校验日志未输出。'
}

activate_binary() {
    ln -s -- "$1" "$scratch/active" || return 1
    mv -Tf -- "$scratch/active" "$CURRENT"
}

healthy() {
    local pid tcp udp
    systemctl is-active --quiet "$SERVICE" || return 1
    pid=$(systemctl show -p MainPID --value "$SERVICE") || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    tcp=$(listeners tcp 443) && udp=$(listeners udp 443) || return 1
    [[ $tcp == *"pid=$pid,"* && $tcp == *'0.0.0.0:443'* &&
       $udp == *"pid=$pid,"* && $udp == *'0.0.0.0:443'* ]]
}

wait_healthy() {
    local attempt
    for attempt in {1..12}; do
        if healthy; then
            sleep 1
            healthy && return 0
        fi
        sleep 1
    done
    return 1
}

write_config() {
    local binary=$1 keypair private public uuid short_id password
    keypair=$("$binary" generate reality-keypair)
    private=$(awk '$1 == "PrivateKey:" {print $2}' <<< "$keypair")
    public=$(awk '$1 == "PublicKey:" {print $2}' <<< "$keypair")
    uuid=$("$binary" generate uuid)
    short_id=$(openssl rand -hex 4)
    password=$(openssl rand -hex 32)
    [[ $private =~ ^[A-Za-z0-9_-]{43}$ && $public =~ ^[A-Za-z0-9_-]{43}$ &&
       $uuid =~ ^[a-f0-9-]{36}$ && $short_id =~ ^[a-f0-9]{8}$ &&
       $password =~ ^[a-f0-9]{64}$ ]] || die '生成的节点凭据格式异常。'

    cat > "$CONFIG" <<EOF
{
  "log": {"level": "warn", "timestamp": true},
  "dns": {"servers": [{"type": "local", "tag": "local"}], "strategy": "ipv4_only"},
  "inbounds": [
    {
      "type": "vless", "tag": "vless-in", "listen": "0.0.0.0", "listen_port": 443,
      "users": [{"name": "tarttnet-vless", "uuid": "$uuid", "flow": "xtls-rprx-vision"}],
      "tls": {
        "enabled": true, "server_name": "$reality_host",
        "reality": {
          "enabled": true, "handshake": {"server": "$reality_host", "server_port": 443},
          "private_key": "$private", "short_id": ["$short_id"]
        }
      }
    },
    {
      "type": "hysteria2", "tag": "hy2-in", "listen": "0.0.0.0", "listen_port": 443,
      "users": [{"name": "tarttnet-hy2", "password": "$password"}],
      "tls": {
        "enabled": true, "server_name": "$domain",
        "certificate_path": "$STATE/acme/live/node/fullchain.pem",
        "key_path": "$STATE/acme/live/node/privkey.pem"
      }
    }
  ],
  "outbounds": [{"type": "direct", "tag": "direct", "inet4_bind_address": "0.0.0.0"}],
  "route": {
    "default_domain_resolver": {"server": "local", "strategy": "ipv4_only"},
    "rules": [{"ip_version": 6, "action": "reject"}],
    "final": "direct"
  }
}
EOF
    printf '%s\n' \
        "vless://$uuid@$domain:443?encryption=none&security=reality&type=tcp&flow=xtls-rprx-vision&sni=$reality_host&fp=chrome&pbk=$public&sid=$short_id#TarttNet-VLESS" \
        "hysteria2://$password@$domain:443/?sni=$domain&insecure=0#TarttNet-HY2" > "$LINKS"
}

write_units() {
    cat > "$scratch/$SERVICE" <<EOF
[Unit]
Description=TarttNet sing-box
Wants=network-online.target
After=network-online.target

[Service]
ExecStart=$CURRENT run -c $CONFIG
Restart=on-failure
RestartSec=3
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_NETLINK
IPAddressDeny=::/0

[Install]
WantedBy=multi-user.target
EOF
    install -d -m 0700 "$STATE/acme/renewal-hooks/deploy"
    cat > "$STATE/acme/renewal-hooks/deploy/10-tarttnet" <<EOF
#!/bin/sh
exec /usr/bin/systemctl try-restart $SERVICE
EOF
    chmod 0700 "$STATE/acme/renewal-hooks/deploy/10-tarttnet"
    cat > "$scratch/$RENEW" <<EOF
[Unit]
Description=Renew TarttNet Let's Encrypt certificate
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
UMask=0077
PrivateTmp=yes
ExecStart=/usr/bin/certbot renew --non-interactive --quiet --config /dev/null --config-dir $STATE/acme --work-dir $STATE/acme-work --logs-dir $STATE/acme-logs --cert-name node
EOF
    cat > "$scratch/$TIMER" <<EOF
[Unit]
Description=Check TarttNet certificate renewal twice daily

[Timer]
OnCalendar=*-*-* 00,12:00:00
RandomizedDelaySec=45m
Persistent=true

[Install]
WantedBy=timers.target
EOF
    local unit
    for unit in "$SERVICE" "$RENEW" "$TIMER"; do
        exists "$UNITS/$unit" && die "已有 $unit。"
        install -m 0644 "$scratch/$unit" "$UNITS/$unit"
        installed_units+=("$unit")
    done
}

enroll_certificate() {
    local token source_info
    local -a options=()
    install -d -m 0700 "$STATE/acme" "$STATE/acme-work" "$STATE/acme-logs"
    if [[ $acme == dns ]]; then
        if [[ -n $token_file ]]; then
            [[ -f $token_file && ! -L $token_file ]] || die 'token 文件必须是普通文件。'
            source_info=$(stat -c '%u:%a' -- "$token_file")
            [[ $source_info == 0:600 || $source_info == 0:400 ]] || die 'token 文件须由 root 所有，权限为 600 或 400。'
            token=$(< "$token_file")
        else
            [[ $interactive == yes ]] || die 'DNS-01 需提供 --token-file 或在终端输入 token。'
            IFS= read -rs -p 'Cloudflare API token（不回显）: ' token </dev/tty || die '未读取到 token。'
            say ''
        fi
        [[ $token =~ ^[A-Za-z0-9_-]{20,256}$ ]] || die 'Cloudflare token 格式不正确。'
        printf 'dns_cloudflare_api_token = %s\n' "$token" > "$STATE/cloudflare.ini"
        unset token
        options+=(--dns-cloudflare --dns-cloudflare-credentials "$STATE/cloudflare.ini"
                  --dns-cloudflare-propagation-seconds 60)
    else
        free_port tcp 80
        options+=(--standalone --preferred-challenges http --http-01-address 0.0.0.0)
    fi

    if ! certbot certonly --non-interactive --agree-tos --email "$email" \
        --server https://acme-v02.api.letsencrypt.org/directory \
        --config /dev/null --config-dir "$STATE/acme" --work-dir "$STATE/acme-work" \
        --logs-dir "$STATE/acme-logs" --cert-name node -d "$domain" "${options[@]}" \
        > "$scratch/certbot.log" 2>&1; then
        die 'Let’s Encrypt 签发失败。请检查 DNS 和 CAA，DNS-01 检查 token 权限，HTTP-01 检查公网 TCP/80。签发日志可能包含敏感信息，安装回滚时会清理。'
    fi
    local cert_dir=$STATE/acme/live/node
    openssl verify -purpose sslserver -verify_hostname "$domain" \
        -untrusted "$cert_dir/chain.pem" "$cert_dir/cert.pem" >/dev/null
}

select_options() {
    local host_candidate
    if [[ -z $domain ]]; then
        host_candidate=$(hostname -f 2>/dev/null || true)
        domain=$(normalize_domain "$host_candidate" || true)
        if [[ $interactive == yes ]]; then
            prompt "节点域名${domain:+ [$domain]}: "
            domain=${REPLY:-$domain}
        fi
    fi
    domain=$(normalize_domain "$domain") || die '请提供有效节点域名，例如 --domain node.example.com。'
    reality_host=$(normalize_domain "$reality_host") || die 'REALITY 握手域名无效。'
    [[ $domain != "$reality_host" ]] || die 'REALITY 握手域名必须与节点域名不同。'

    if [[ $acme == auto ]]; then
        if [[ -n $token_file ]]; then
            acme=dns
        elif [[ $interactive == yes ]]; then
            prompt '证书验证方式 [dns/http，默认 dns]: '
            acme=${REPLY:-dns}
        else
            acme=http
        fi
    fi
    [[ $acme == dns || $acme == http ]] || die '证书验证方式必须为 auto、dns 或 http。'
    [[ $acme == dns || -z $token_file ]] || die '--token-file 仅用于 DNS-01。'
    [[ $acme != dns || -n $token_file || $interactive == yes ]] || die 'DNS-01 需要 --token-file 或交互终端。'
    if [[ -z $email && $interactive == yes ]]; then
        prompt 'Let’s Encrypt 联系邮箱: '
        email=$REPLY
    fi
    [[ $email =~ ^[A-Za-z0-9._+%-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die '请提供有效 --email。'
}

validate_dns() {
    local answer ipv4_answers ipv6_answers
    if [[ -z $public_ip ]]; then
        public_ip=$(get https://api.ipify.org) || die '无法自动检测公网 IPv4，请使用 --ipv4。'
    fi
    global_ipv4 "$public_ip" || die '需要有效的公网 IPv4。'
    answer=$(dig -4 +time=4 +tries=2 +noall +comments +answer "$domain." A)
    [[ $answer == *'status: NOERROR,'* ]] || die '节点域名 A 查询失败。'
    ipv4_answers=$(awk '$4 == "A" {print $5}' <<< "$answer" | sort -u)
    [[ $ipv4_answers == "$public_ip" ]] || die "节点域名的 A 记录必须只指向 $public_ip，并使用 DNS only。"
    answer=$(dig -4 +time=4 +tries=2 +noall +comments +answer "$domain." AAAA)
    [[ $answer == *'status: NOERROR,'* ]] || die '节点域名 AAAA 查询失败。'
    ipv6_answers=$(awk '$4 == "AAAA" {print $5}' <<< "$answer")
    [[ -z $ipv6_answers ]] || die '节点域名仍有 AAAA 解析。请检查节点记录。'
    timeout 15 openssl s_client -4 -connect "$reality_host:443" \
        -servername "$reality_host" -verify_hostname "$reality_host" -verify_return_error \
        -tls1_3 -brief </dev/null > "$scratch/reality.log" 2>&1 ||
        die 'REALITY 握手目标的 IPv4 TLS 1.3 验证失败，请检查或指定 --reality-host。'
}

cleanup() {
    local result=$? unit
    trap - EXIT
    trap '' INT TERM HUP
    if ((result != 0)); then
        if [[ -n $restore_target ]]; then
            say '正在恢复上一版本。'
            rm -f -- "$scratch/active"
            if activate_binary "$restore_target" && systemctl restart "$SERVICE" && wait_healthy; then
                say '已恢复旧版本及两个监听端口。'
            else
                say '自动恢复未通过，请检查 sudo journalctl -u tarttnet.service。'
            fi
        fi
        if [[ $installing == yes ]]; then
            for unit in "$TIMER" "$RENEW" "$SERVICE"; do
                if [[ " ${installed_units[*]} " == *" $unit "* ]]; then
                    if ! systemctl stop "$unit"; then
                        say "无法停止 $unit，请手动检查。"
                    fi
                    if [[ $unit != "$RENEW" ]] && ! systemctl disable "$unit" >/dev/null; then
                        say "无法取消 $unit 的开机启动，请手动检查。"
                    fi
                    rm -f -- "$UNITS/$unit"
                fi
            done
            if (("${#installed_units[@]}" > 0)); then
                systemctl daemon-reload || say 'systemd 重载失败，请手动检查。'
            fi
            [[ $own_state == no ]] || rm -rf -- "$STATE"
            [[ $own_base == no ]] || rm -rf -- "$BASE"
            say '已执行 TarttNet 安装回滚。已安装的 Debian 依赖包会保留。'
        fi
        say "操作失败（退出码 $result）。"
    fi
    [[ -z $scratch ]] || rm -rf -- "$scratch"
    exit "$result"
}

install_node() {
    local unit package
    local -a packages=(ca-certificates curl openssl python3 bind9-dnsutils iproute2 certbot)
    for package in "$BASE" "$STATE"; do
        if exists "$package"; then die "路径已存在：$package。已安装时请用 status 或 update。"; fi
    done
    for unit in "$SERVICE" "$RENEW" "$TIMER"; do
        [[ $(systemctl show -p LoadState --value "$unit" 2>/dev/null || true) == not-found ]] ||
            die "已有或无法检查 systemd 单元 $unit。"
        if exists "$UNITS/$unit"; then die "路径已存在：$UNITS/$unit。"; fi
    done
    select_options
    if command -v ss >/dev/null; then
        free_port tcp 443
        free_port udp 443
        [[ $acme != http ]] || free_port tcp 80
    fi
    [[ $acme != dns ]] || packages+=(python3-certbot-dns-cloudflare)
    say "节点 $domain，证书方式 $acme。开始检查 Debian 依赖。"
    apt-get -o DPkg::Lock::Timeout=60 update
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o DPkg::Lock::Timeout=60 \
        install -y --no-install-recommends --no-upgrade "${packages[@]}"
    free_port tcp 443
    free_port udp 443
    [[ $acme != http ]] || free_port tcp 80
    validate_dns
    installing=yes
    mkdir -m 0700 -- "$BASE"
    own_base=yes
    mkdir -m 0700 -- "$STATE"
    own_state=yes
    # Keep the temporary symlink on the same filesystem as CURRENT.
    scratch=$(mktemp -d "$BASE/.work.XXXXXXXX")
    fetch_binary
    enroll_certificate
    write_config "$scratch/sing-box"
    check_config "$scratch/sing-box"
    mv -T -- "$scratch/sing-box" "$BASE/sing-box-$candidate_version"
    activate_binary "sing-box-$candidate_version"
    write_units
    systemctl daemon-reload
    systemctl start "$SERVICE"
    wait_healthy || die '服务未通过 TCP/UDP 监听检查。请查看 systemd 日志。'
    systemctl enable "$SERVICE"
    systemctl enable --now "$TIMER"
    systemctl is-active --quiet "$TIMER"
    installing=no
    say "安装完成。查看链接：sudo cat $LINKS"
}

require_install() {
    [[ -f $CONFIG && -f $LINKS && -L $CURRENT && -x $CURRENT ]] ||
        die '未找到完整的 TarttNet 安装。'
}

switch_version() {
    local mode=$1 old_target new_target previous=$BASE/previous
    require_install
    old_target=$(readlink -- "$CURRENT")
    [[ $old_target =~ ^sing-box-v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die '当前版本路径无效。'
    scratch=$(mktemp -d "$BASE/.work.XXXXXXXX")
    if [[ $mode == update ]]; then
        fetch_binary
        new_target=sing-box-$candidate_version
        if [[ $new_target == "$old_target" ]] && cmp -s "$scratch/sing-box" "$CURRENT"; then
            say "已安装最新稳定版 $candidate_version。"
            return 0
        fi
        [[ $new_target != "$old_target" ]] || die '当前版本文件与官方发行资产不一致。'
        check_config "$scratch/sing-box"
        if exists "$BASE/$new_target"; then
            cmp -s "$scratch/sing-box" "$BASE/$new_target" || die '目标版本文件已存在且与官方资产不一致。'
        else
            mv -T -- "$scratch/sing-box" "$BASE/$new_target"
        fi
    else
        [[ -f $previous ]] || die '没有可回滚的上一版本。'
        new_target=$(< "$previous")
        [[ $new_target =~ ^sing-box-v[0-9]+\.[0-9]+\.[0-9]+$ &&
           $new_target != "$old_target" && -x $BASE/$new_target ]] || die '上一版本文件无效。'
        check_config "$BASE/$new_target"
    fi
    printf '%s\n' "$old_target" > "$scratch/previous"
    restore_target=$old_target
    activate_binary "$new_target"
    systemctl restart "$SERVICE"
    wait_healthy || die '切换后未通过监听检查。'
    mv -Tf -- "$scratch/previous" "$previous"
    restore_target=''
    say "当前版本：$new_target"
}

main() {
    local action=${1:-help}
    if [[ $action == help || $action == --help || $action == -h ]]; then usage; return; fi
    shift
    case $action in
        install|links|status|update|rollback) ;;
        *) usage >&2; die "未知命令：$action" ;;
    esac
    ((EUID == 0)) || die '请使用 sudo 或 root 执行。'
    [[ -r /etc/os-release ]] || die '需要 Debian 13。'
    # shellcheck source=/dev/null
    . /etc/os-release
    [[ $ID == debian && $VERSION_ID == 13 && $(dpkg --print-architecture) == amd64 &&
       $(uname -m) == x86_64 && -d /run/systemd/system ]] || die '需要 Debian 13 amd64 和 systemd。'

    scratch='' restore_target='' installing=no own_base=no own_state=no
    installed_units=()
    exec 9>/run/lock/tarttnet.lock
    flock -n 9 || die '另一个 TarttNet 操作正在运行。'
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    domain='' public_ip='' acme=auto token_file='' email='' reality_host=www.microsoft.com
    interactive=no
    if [[ -t 0 ]]; then interactive=yes; fi
    if [[ $action == install ]]; then
        while (($#)); do
            (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "选项缺少值：$1"
            case $1 in
                --domain) domain=$2 ;;
                --ipv4) public_ip=$2 ;;
                --acme) acme=$2 ;;
                --token-file) token_file=$2 ;;
                --email) email=$2 ;;
                --reality-host) reality_host=$2 ;;
                *) die "未知选项：$1" ;;
            esac
            shift 2
        done
        install_node
        return
    fi
    (($# == 0)) || die "$action 不接受选项。"
    case $action in
        links) require_install; cat -- "$LINKS" ;;
        status)
            require_install
            "$CURRENT" version
            systemctl --no-pager status "$SERVICE" "$TIMER"
            openssl x509 -in "$STATE/acme/live/node/cert.pem" -noout -enddate
            healthy || die '服务进程未同时监听 TCP/UDP 443。'
            ;;
        update|rollback) switch_version "$action" ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
