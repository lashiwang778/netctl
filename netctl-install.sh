#!/bin/sh
# netctl: Debian / Ubuntu / Alpine network manager
set -u
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077
NETCTL_VERSION=0.2.4
SELF=/usr/local/bin/netctl
STATE=/var/lib/netctl/v2
SYS=/proc/sys/net/ipv6/conf
RUN=/run
GAI=/etc/gai.conf
DNS=/etc/resolv.conf
NETWORKD=/etc/systemd/network
DROP=/etc/systemd/resolved.conf.d/90-netctl.conf
TABLE=netctl_v2_ipv4
WAIT=90
RSTATE=$RUN/netctl-v2
P=$RSTATE/pending
OS=linux
OSNAME=Linux
if [ -r /etc/os-release ]; then
    . /etc/os-release
    OS=${ID:-linux}
    OSNAME=${PRETTY_NAME:-Linux}
fi
say() { printf '%s\n' "$*"; }
err() { printf '错误：%s\n' "$*" >&2; return 1; }
has() { command -v "$1" >/dev/null 2>&1; }
yesno() { printf '%s [y/N] ' "$*"; IFS= read -r answer && case "$answer" in y|Y|yes|YES) return 0;; *) return 1;; esac; }
root() { [ "$(id -u)" -eq 0 ] || { err "请用 root 运行此操作"; exit 1; }; }
lock() {
    root
    has flock || { err "缺少 flock。Debian/Ubuntu 安装 util-linux，Alpine 可安装 flock。"; return 1; }
    mkdir -p "$STATE" "$RSTATE" && chmod 700 "$STATE" "$RSTATE" || return 1
    exec 9>"$STATE/lock" || return 1
    flock -w 20 9 || { err "另一项 netctl 操作正在运行"; return 1; }
}
ipv6_state() { cat "$SYS/all/disable_ipv6" 2>/dev/null; }
table_exists() { nft list table ip "$1" >/dev/null 2>&1; }
nft_check() { nft list tables >/dev/null 2>&1 || { err "无法检查 nftables（可能是容器权限不足）"; return 1; }; }
remote_family() {
    if [ -n "${SSH_CONNECTION:-}" ]; then
        set -- $SSH_CONNECTION
        case "${3:-}" in ::ffff:*|::FFFF:*) say 4;; *:*) say 6;; *.*) say 4;; *) say unknown;; esac
        return
    fi
    if [ -n "${SSH_CLIENT:-}${SSH_TTY:-}" ]; then say unknown; return; fi
    pid=$$
    while [ "$pid" -gt 1 ] 2>/dev/null; do
        comm=$(cat "/proc/$pid/comm" 2>/dev/null) || break
        case "$comm" in sshd|sshd-*) say unknown; return;; esac
        pid=$(awk '/^PPid:/ {print $2}' "/proc/$pid/status" 2>/dev/null)
    done
    say console
}
systemd_boot() { [ -d "$RUN/systemd/system" ]; }
snapshot_v6() {
    for file in "$SYS"/*/disable_ipv6; do
        [ -f "$file" ] || return 1
        val=$(cat "$file") || return 1
        case "$val" in 0|1) ;; *) return 1;; esac
        printf '%s\t%s\n' "$(basename "$(dirname "$file")")" "$val" || return 1
    done > "$1"
}
restore_v6() {
    fail=0
    [ -s "$1" ] || return 1
    # Writing all can reset existing interfaces. Restore all/default first, then each saved interface.
    for special in all default; do
        val=$(awk -v n="$special" '$1==n {print $2; exit}' "$1")
        case "$val" in 0|1) printf '%s\n' "$val" > "$SYS/$special/disable_ipv6" || fail=1;; *) fail=1;; esac
    done
    while IFS="$(printf '\t')" read -r nic val; do
        case "$nic" in all|default) continue;; esac
        file="$SYS/$nic/disable_ipv6"
        [ -f "$file" ] || continue
        printf '%s\n' "$val" > "$file" || fail=1
    done < "$1"
    [ "$fail" -eq 0 ]
}
pending() { [ -s "$P/token" ]; }
assert_idle() { ! pending || { err "已有待确认操作。请先运行 netctl --confirm 或 netctl --rollback"; return 1; }; }
rollback() {
    pending || { say "无待回滚操作。"; return 0; }
    [ -z "${1:-}" ] || [ "$(cat "$P/token")" = "$1" ] || return 0
    case "$(cat "$P/action")" in
        4) nft_check || return 1
           if table_exists "$TABLE"; then nft delete table ip "$TABLE" || return 1; fi ;;
        6) restore_v6 "$P/ipv6" || { err "IPv6 未完全恢复，请从控制台运行 netctl --rollback 重试"; return 1; } ;;
        *) err "无法识别待回滚操作"; return 1 ;;
    esac
    rm -rf "$P" || return 1
    say "已回滚。IPv6 地址或路由可能需要等待 RA/DHCP，或由网络管理器重新获取。"
}
arm() {
    token=$1
    if systemd_boot; then
        has systemd-run || { err "缺少 systemd-run，不能安全试停协议"; return 1; }
        systemd-run --quiet --unit="netctl-rollback-$token" --on-active="${WAIT}s" \
            --timer-property=AccuracySec=1s "$SELF" --rollback "$token" 9>&- || return 1
    else
        has nohup || { err "缺少 nohup，不能安全试停协议"; return 1; }
        nohup "$SELF" --watch "$token" </dev/null >>"$STATE/rollback.log" 2>&1 9>&- &
        i=0
        while [ ! -f "$P/ready" ] && [ "$i" -lt 5 ]; do sleep 1; i=$((i+1)); done
        [ -f "$P/ready" ] || { err "回滚进程未启动"; return 1; }
    fi
}
trial() {
    family=$1
    assert_idle || return 1
    [ -x "$SELF" ] || { err "请先安装，再运行 netctl"; return 1; }
    has ip || { err "缺少 ip 命令"; return 1; }
    ssh=$(remote_family)
    case "$ssh" in "$family"|unknown) err "当前 SSH 使用 IPv$family 或无法确认地址族，拒绝试停"; return 1;; esac
    if [ "$family" = 4 ]; then
        has nft || { err "试停 IPv4 需要 nftables。Debian/Ubuntu 安装 nftables；Alpine 执行 apk add nftables。"; return 1; }
        nft_check || return 1
        if table_exists "$TABLE" || table_exists netctl_ipv4; then err "已存在 netctl IPv4 阻断规则，请先恢复"; return 1; fi
        [ "$(ipv6_state)" = 0 ] && ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 || {
            err "未检测到可用的另一协议（IPv6 路由）；拒绝试停 IPv4"; return 1; }
    else
        [ "$(ipv6_state)" = 0 ] || { err "IPv6 已关闭或不可管理"; return 1; }
        if [ -f "$RSTATE/ipv4.confirmed" ]; then err "IPv4 有已确认的 netctl 阻断记录；请先恢复 IPv4"; return 1; fi
        if has nft; then
            nft_check || return 1
            if table_exists "$TABLE" || table_exists netctl_ipv4; then err "IPv4 已被 netctl 阻断；拒绝再关 IPv6"; return 1; fi
        fi
        ip -4 route get 1.1.1.1 >/dev/null 2>&1 || {
            err "未检测到可用的另一协议（IPv4 路由）；拒绝试停 IPv6"; return 1; }
    fi
    say "路由存在不代表外网或 DNS 可用。先准备另一条 SSH 连接或服务商控制台。"
    yesno "试停 IPv$family？未确认将在约 $WAIT 秒后回滚" || return 0
    stage=$(mktemp -d "$RSTATE/stage.XXXXXXXX") || return 1
    token=${stage##*.}
    if ! { printf '%s\n' "$token" > "$stage/token" &&
           printf '%s\n' "$family" > "$stage/action" &&
           { [ "$family" = 4 ] || snapshot_v6 "$stage/ipv6"; } &&
           mv "$stage" "$P"; }; then
        rm -rf "$stage"
        return 1
    fi
    if ! arm "$token"; then rm -rf "$P"; err "未建立回滚保护，网络未修改"; return 1; fi
    if [ "$family" = 4 ]; then
        if ! nft -f - <<'NFT'
table ip netctl_v2_ipv4 {
    chain inbound { type filter hook input priority -10; policy accept; iifname != "lo" drop; }
    chain outbound { type filter hook output priority -10; policy accept; oifname != "lo" drop; }
    chain transit { type filter hook forward priority -10; policy drop; }
}
NFT
        then rollback "$token"; return 1; fi
    else
        if ! { printf '1\n' > "$SYS/all/disable_ipv6" && printf '1\n' > "$SYS/default/disable_ipv6"; }; then
            rollback "$token"; return 1
        fi
    fi
    say "已试停 IPv$family。确认前请用另一条连接验证 SSH、DNS 和 VPN。"
    say "保留到本次开机结束：netctl --confirm"
    say "立即撤销：netctl --rollback"
}
commit() {
    pending || { say "无待确认操作，可能已自动回滚。"; return 0; }
    if [ "$(cat "$P/action")" = 6 ]; then
        cp "$P/ipv6" "$RSTATE/ipv6.saved.tmp" && mv -f "$RSTATE/ipv6.saved.tmp" "$RSTATE/ipv6.saved" || return 1
    else
        touch "$RSTATE/ipv4.confirmed" || return 1
    fi
    rm -rf "$P" || return 1
    say "已确认。该协议改动仅在本次开机内生效，不写开机配置。"
}
unblock4() {
    assert_idle || return 1
    has nft || { say "未找到 nft，不修改。"; return 0; }
    nft_check || return 1
    if table_exists "$TABLE"; then nft delete table ip "$TABLE" || return 1; fi
    rm -f "$RSTATE/ipv4.confirmed" || return 1
    if table_exists netctl_ipv4; then say "另有旧版 netctl_ipv4 表，请先确认旧版规则再单独清理。"; fi
    say "新版 netctl 的 IPv4 阻断已解除。"
}
unblock6() {
    assert_idle || return 1
    [ -s "$RSTATE/ipv6.saved" ] || { say "没有新版保存的试停记录；不覆盖系统或旧版脚本的 IPv6 设置。"; return 0; }
    restore_v6 "$RSTATE/ipv6.saved" || return 1
    rm -f "$RSTATE/ipv6.saved"
    say "已恢复试停前保存的 IPv6 设置；若地址未恢复，请检查 RA/DHCP。"
}
atomic() {
    af_src=$1 af_dst=$2
    af_tmp=$(mktemp "$(dirname "$af_dst")/.netctl.XXXXXXXX") || return 1
    if cp -p "$af_src" "$af_tmp" && mv -f "$af_tmp" "$af_dst"; then return 0; fi
    rm -f "$af_tmp"
    return 1
}
save_original() {
    so_path=$1 so_key=$2
    [ ! -L "$so_path" ] || { err "拒绝覆盖符号链接：$so_path"; return 1; }
    if [ ! -e "$STATE/$so_key.orig" ] && [ ! -e "$STATE/$so_key.absent" ]; then
        if [ -e "$so_path" ]; then
            [ -f "$so_path" ] && cp -p "$so_path" "$STATE/$so_key.orig.tmp" &&
                mv -f "$STATE/$so_key.orig.tmp" "$STATE/$so_key.orig" || return 1
        else
            touch "$STATE/$so_key.absent" || return 1
        fi
    fi
}
restore_original() {
    ro_path=$1 ro_key=$2
    [ -f "$STATE/$ro_key.orig" ] || [ -f "$STATE/$ro_key.absent" ] || return 0
    [ ! -L "$ro_path" ] || { err "拒绝替换符号链接：$ro_path"; return 1; }
    if [ -f "$STATE/$ro_key.orig" ]; then
        atomic "$STATE/$ro_key.orig" "$ro_path"
    elif [ -f "$STATE/$ro_key.absent" ]; then
        rm -f "$ro_path"
    fi
}
priority() {
    assert_idle || return 1
    mode=$1
    if [ "$OS" = alpine ] || ! has getconf || ! getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
        err "此系统不是 glibc；不能用 gai.conf 设置全局优先级。用应用自己的选项，例如 curl -$mode。"
        return 1
    fi
    save_original "$GAI" gai || return 1
    src=$GAI; [ -f "$src" ] || src=/dev/null
    tmp=$(mktemp "$STATE/gai.XXXXXXXX") || return 1
    if ! awk '/^# BEGIN NETCTL$/ {if (skip) exit 2; skip=1; next}
      /^# END NETCTL$/ {if (!skip) exit 2; skip=0; next}
      !skip {print} END {if (skip) exit 2}' "$src" >"$tmp"; then rm -f "$tmp"; return 1; fi
    if grep -Eq '^[[:space:]]*precedence[[:space:]]' "$tmp"; then
        rm -f "$tmp"; err "已有自定义 precedence，保留原文件，不覆盖。"; return 1
    fi
    pref=10; [ "$mode" = 4 ] && pref=100
    if ! { printf '\n# BEGIN NETCTL\nprecedence ::1/128 50\nprecedence ::/0 40\nprecedence 2002::/16 30\nprecedence ::/96 20\nprecedence ::ffff:0:0/96 %s\n# END NETCTL\n' "$pref" >>"$tmp" &&
        chmod 644 "$tmp" && atomic "$tmp" "$GAI"; }; then rm -f "$tmp"; return 1; fi
    rm -f "$tmp"
    say "已设 IPv$mode 优先。仅对遵循 glibc 地址选择的应用生效；长驻进程可能需重启。"
}
dns_mode() {
    if systemd_boot && has systemctl && systemctl is-active --quiet systemd-resolved; then
        case "$(readlink -f "$DNS" 2>/dev/null)" in
            "$RUN"/systemd/resolve/stub-resolv.conf|"$RUN"/systemd/resolve/resolv.conf) say resolved; return ;;
        esac
    fi
    if [ -L "$DNS" ] || [ ! -f "$DNS" ]; then say managed
    elif grep -Eqi '(generated|managed|created).*(NetworkManager|resolvconf|systemd-resolved|dhcp|dhcpcd)|^#.*(do not edit|nameserver configuration)' "$DNS"; then say managed
    elif has pidof && pidof udhcpc dhclient dhcpcd NetworkManager >/dev/null 2>&1; then say managed
    else say static
    fi
}
resolved_servers() {
    raw=$(LC_ALL=C timeout 8 resolvectl dns "$1") || return 1
    printf '%s\n' "$raw" | awk '
       /^Link [0-9]+ \(.*\):/ {sub(/^Link [0-9]+ \(.*\):[[:space:]]*/, ""); found++; raw=$0; next}
       /^[[:space:]]/ && found==1 { raw=raw " " $0 }
       END {if (found!=1) exit 1; $0=raw; $1=$1; print}'
}
resolved_write() (
    link=$1 list=$2
    set -f
    set -- $list
    [ "$#" -gt 0 ] || set -- ""
    timeout 10 resolvectl dns "$link" "$@"
)
resolved_canonical() (
    set -f
    for r_addr in $1; do
        case "$r_addr" in *:*) af=6;; *) af=4;; esac
        r_route=$(ip "-$af" route get "$r_addr" 2>/dev/null) || return 1
        printf '%s\n' "$r_route" | awk 'NR==1 {print ($1=="local"?$2:$1)}'
    done
)
networkd_dns_path() {
    has networkctl && systemctl is-active --quiet systemd-networkd || return 1
    info=$(LC_ALL=C SYSTEMD_COLORS=0 timeout 8 networkctl status "$1" --no-pager) || return 1
    profile=$(printf '%s\n' "$info" | awk '/^[[:space:]]*Network File:[[:space:]]*/ {
        sub(/^[[:space:]]*Network File:[[:space:]]*/, ""); print; exit
    }')
    case "$profile" in /*.network) ;; *) return 1;; esac
    confname=${profile##*/}
    case "$confname" in ''|[-.]*|*[!A-Za-z0-9_.-]*) return 1;; esac
    [ -r "$profile" ] || return 1
    # Avoid changing a shared profile or a wildcard match.
    awk -v dev="$1" '
      /^[[:space:]]*\[/ {m=($0 ~ /^[[:space:]]*\[Match\][[:space:]]*$/)}
      m && /^[[:space:]]*Name[[:space:]]*=/ {
        sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, "");
        if ($0==dev) exact++; else ambiguous++;
      }
      END {exit !(exact==1 && ambiguous==0)}
    ' "$profile" || return 1
    for confroot in /usr/lib/systemd/network /usr/local/lib/systemd/network /run/systemd/network "$NETWORKD"; do
        for conf in "$confroot/$confname.d/"*.conf; do
            [ -f "$conf" ] || continue
            case "$conf" in "$NETWORKD/$confname.d/90-netctl-dns.conf") continue;; esac
            # Don't assume a different drop-in's matching or DNS policy is safe to override.
            if grep -Eq '^[[:space:]]*\[Match\]|^[[:space:]]*(DNS|UseDNS)[[:space:]]*=' "$conf"; then return 1; fi
        done
    done
    say "$NETWORKD/$confname.d/90-netctl-dns.conf"
}
networkd_dns_commit() {
    out=$1 dns_values=$2
    [ ! -L "$out" ] || return 1
    if [ -e "$out" ] && ! grep -qx '# Managed by netctl DNS' "$out"; then return 1; fi
    mkdir -p "$(dirname "$out")" "$STATE/networkd-dns" || return 1
    confdir=$(dirname "$out"); confdir=${confdir##*/}
    tmpfile=$(mktemp "$STATE/networkd.XXXXXXXX") || return 1
    if ! { printf '# Managed by netctl DNS\n[Network]\nDNS=\nDNS=%s\n\n[DHCPv4]\nUseDNS=no\n\n[DHCPv6]\nUseDNS=no\n\n[IPv6AcceptRA]\nUseDNS=no\n' "$dns_values" >"$tmpfile" &&
        chmod 644 "$tmpfile" && touch "$STATE/networkd-dns/$confdir" && atomic "$tmpfile" "$out"; }; then
        rm -f "$tmpfile"
        return 1
    fi
    rm -f "$tmpfile"
}
restore_networkd_dns() {
    for net_record in "$STATE"/networkd-dns/*.network.d; do
        [ -f "$net_record" ] || continue
        net_name=${net_record##*/}
        net_out=$NETWORKD/$net_name/90-netctl-dns.conf
        if [ -L "$net_out" ]; then err "不删除符号链接：$net_out"; return 1; fi
        if [ -e "$net_out" ]; then
            grep -qx '# Managed by netctl DNS' "$net_out" || { err "DNS 配置已由外部修改，不删除：$net_out"; return 1; }
            rm -f "$net_out" || return 1
        fi
        rm -f "$net_record" || return 1
        restored_networkd=1
    done
}
resolved_apply() {
    has resolvectl || { err "缺少 resolvectl，未修改 DNS"; return 1; }
    link=
    for r_addr in "$1" "$2"; do
        [ -n "$r_addr" ] || continue
        case "$r_addr" in *:*) af=6;; *) af=4;; esac
        r_route=$(ip "-$af" route get "$r_addr" 2>/dev/null) || return 1
        dev=$(printf '%s\n' "$r_route" | route_devices)
        case "$dev" in ''|lo|[-.]*|*[!A-Za-z0-9_.:-]*) err "无法确定 DNS 的出口网卡，未修改"; return 1;; esac
        if [ -n "$link" ] && [ "$link" != "$dev" ]; then
            err "两个 DNS 经不同网卡出站，未修改。请选择走同一网卡的 DNS。"; return 1
        fi
        link=$dev
    done
    dns_target=$(networkd_dns_path "$link") || {
        err "未识别 $link 的独立 systemd-networkd 配置，或有其他 DNS 配置冲突。未做临时修改；请先查看 networkctl status $link。"; return 1;
    }
    previous=$(resolved_servers "$link") || { err "无法读取 $link 的原 DNS，未修改"; return 1; }
    wanted="$1${2:+ $2}"
    canonical=$(resolved_canonical "$wanted") || { err "无法核验 DNS 地址，未修改"; return 1; }
    say "原 DNS（$link）：${previous:-未设置}"
    yesno "将 $link 的 DNS 改为 $wanted？现在生效并写入开机配置，可能影响内网域名" || return 0
    backupdir=$RSTATE/dns-links
    mkdir -p "$backupdir" || return 1
    if [ ! -f "$backupdir/$link" ]; then
        tmp=$(mktemp "$RSTATE/dns-backup.XXXXXXXX") || return 1
        if ! { printf '%s\n' "$previous" >"$tmp" && mv -f "$tmp" "$backupdir/$link"; }; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if resolved_write "$link" "$wanted" &&
       timeout 10 resolvectl query --cache=no --interface="$link" example.com. >/dev/null 2>&1 &&
       actual=$(resolved_servers "$link") &&
       canonical_actual=$(resolved_canonical "$actual") &&
       [ "$canonical_actual" = "$canonical" ] &&
       networkd_dns_commit "$dns_target" "$wanted"; then
        say "$link DNS 已更新并通过解析测试：$actual"
        say "开机配置已保存：$dns_target"
        say "不重启网卡。下次开机加载持久配置；恢复 DNS 可选 15。"
        return 0
    fi
    if resolved_write "$link" "$previous"; then
        err "DNS 设置、验证或保存未通过，已恢复 $link 变更前的 DNS。"
    else
        err "DNS 验证失败，自动恢复也失败；可选 15 重试恢复。"
    fi
}
restore_dns() {
    assert_idle || return 1
    restored_networkd=0
    restore_networkd_dns || return 1
    restore_original "$DNS" dns || return 1
    if [ -e "$STATE/resolved.orig" ] || [ -e "$STATE/resolved.absent" ]; then
        restore_original "$DROP" resolved || return 1
        if systemd_boot && systemctl is-active --quiet systemd-resolved; then
            timeout 15 systemctl restart systemd-resolved || return 1
        fi
    fi
    for record in "$RSTATE"/dns-links/*; do
        [ -f "$record" ] || continue
        dev=${record##*/}
        saved=$(cat "$record") || return 1
        resolved_write "$dev" "$saved" || { err "无法恢复 $dev 的 DNS"; return 1; }
        rm -f "$record" || return 1
    done
    rm -f "$STATE"/dns.orig "$STATE"/dns.absent "$STATE"/resolved.orig "$STATE"/resolved.absent || return 1
    say "已处理 netctl 的 DNS 恢复记录。"
    [ "$restored_networkd" -eq 0 ] || say "已撤销开机配置；本次开机若无原始 DNS 记录，网管下次启动时恢复原配置。"
}
dns_set() {
    assert_idle || return 1
    d1=$1 d2=$2
    [ -n "$d1" ] || { err "首选 DNS 不能为空"; return 1; }
    has timeout || { err "缺少 timeout，不能验证 DNS；未修改"; return 1; }
    for addr in "$d1" "$d2"; do
        [ -n "$addr" ] || continue
        case "$addr" in
            *[!0-9a-fA-F.:]*) err "无效 DNS 地址：$addr"; return 1;;
            *:*) ip -6 route get "$addr" >/dev/null 2>&1 || { err "无法经 IPv6 路由到 $addr"; return 1; };;
            *.*) if has nft && { table_exists "$TABLE" || table_exists netctl_ipv4; }; then
                      err "IPv4 被阻断，请使用 IPv6 DNS"; return 1
                  fi
                  ip -4 route get "$addr" >/dev/null 2>&1 || { err "无法经 IPv4 路由到 $addr"; return 1; };;
            *) err "请输入 IPv4 或 IPv6 字面地址"; return 1;;
        esac
    done
    dm=$(dns_mode)
    case "$dm" in
        managed) err "resolv.conf 由网络服务管理；请到 DHCP、NetworkManager 或 resolvconf 更改，脚本不会接管。"; return 1;;
        resolved) resolved_apply "$d1" "$d2"; return $?;;
        static) target=$DNS; key=dns
                if has lsattr && lsattr -d "$DNS" 2>/dev/null | awk 'NR==1 && $1 ~ /i/ { exit 42 }' ; then :
                elif [ "$?" -eq 42 ]; then err "resolv.conf 已锁定；不自动解锁。确认是旧版设置后可手动执行 chattr -i /etc/resolv.conf。"; return 1; fi
                yesno "保存到静态 resolv.conf？只在没有其他服务接管此文件时可持久生效，不会用 chattr 锁定" || return 0;;
    esac
    save_original "$target" "$key" || return 1
    tmpdir=$(mktemp -d "$STATE/dns.XXXXXXXX") || return 1
    if [ -e "$target" ]; then cp -p "$target" "$tmpdir/previous" || { rm -rf "$tmpdir"; return 1; }; fi
    { printf '# Managed by netctl\nnameserver %s\n' "$d1"
      [ -z "$d2" ] || printf 'nameserver %s\n' "$d2"
      awk '$1 != "nameserver" && $0 != "# Managed by netctl" {print}' "$DNS"; } >"$tmpdir/new" ||
        { rm -rf "$tmpdir"; return 1; }
    if ! { chmod 644 "$tmpdir/new" && atomic "$tmpdir/new" "$target"; }; then rm -rf "$tmpdir"; return 1; fi
    if { if has nslookup; then timeout 8 nslookup example.com >/dev/null 2>&1
         elif has getent; then timeout 8 getent ahosts example.com >/dev/null 2>&1
         else false; fi; }; then
        rm -rf "$tmpdir"
        say "DNS 已写入，系统域名解析测试通过。"
        return 0
    fi
    if { if [ -f "$tmpdir/previous" ]; then atomic "$tmpdir/previous" "$target"; else rm -f "$target"; fi; }; then
        rm -rf "$tmpdir"
        err "域名解析验证未通过，已恢复变更前的 DNS。"
    else
        err "解析验证和自动恢复均未完成；请用菜单的恢复功能或控制台检查。"
    fi
}
preset() {
    setname=$1
    f=4
    if ! ip -4 route get 1.1.1.1 >/dev/null 2>&1 ||
       { has nft && { table_exists "$TABLE" || table_exists netctl_ipv4; }; }; then f=6; fi
    case "$setname:$f" in
        cf:4) dns_set 1.1.1.1 1.0.0.1;; gg:4) dns_set 8.8.8.8 8.8.4.4;;
        mix:4) dns_set 1.1.1.1 8.8.8.8;;
        cf:6) dns_set 2606:4700:4700::1111 2606:4700:4700::1001;;
        gg:6) dns_set 2001:4860:4860::8888 2001:4860:4860::8844;;
        mix:6) dns_set 2606:4700:4700::1111 2001:4860:4860::8888;;
    esac
}
restore_all() {
    if pending; then rollback || return 1; fi
    unblock4 && unblock6 || return 1
    restore_original "$GAI" gai || return 1
    restore_dns || return 1
    rm -f "$STATE"/gai.orig "$STATE"/gai.absent
    say "已恢复新版接管前的设置；未改动旧版备份或其他防火墙表。"
}
brief_lines() {
    awk -v max="$1" 'NF {n++; if (n<=max) printf "%s%s", (n==1?"":" | "), $0}
      END {if (!n) printf "无"; else if (n>max) printf " | 另有 %d 项", n-max; print ""}'
}
interface_addrs() {
    if result=$(ip -o "-$1" addr show scope global 2>/dev/null); then
        printf '%s\n' "$result" | awk '$3 == "inet" || $3 == "inet6" {print $2 " " $4}'
    elif result=$(ip "-$1" addr show scope global 2>/dev/null); then
        printf '%s\n' "$result" | awk '
          /^[0-9]+: / {dev=$2; sub(/:$/, "", dev); sub(/@.*/, "", dev)}
          ($1=="inet" || $1=="inet6") && dev!="" {print dev " " $2}'
    else return 1
    fi
}
route_devices() {
    awk '{for (i=1;i<NF;i++) if ($i=="dev" && !seen[$(i+1)]++) print $(i+1)}'
}
show_qdisc() {
    if has tc && qraw=$(tc qdisc show dev "$1" 2>/dev/null); then
        qval=$(printf '%s\n' "$qraw" | awk '
          $1=="qdisc" && $2!="ingress" && $2!="clsact" && ($0 ~ /[[:space:]]root([[:space:]]|$)/ || $0 ~ /[[:space:]]parent[[:space:]]/) && !seen[$2]++ {
              if (n++) printf " + "; printf "%s", $2}
          END {if (n) print ""}')
        [ -z "$qval" ] || { say "$qval"; return; }
    fi
    qval=$(ip link show dev "$1" 2>/dev/null | awk '
       NR==1 {for (i=1;i<NF;i++) if ($i=="qdisc") {print $(i+1); exit}}')
    if [ -n "$qval" ]; then say "$qval（仅根队列）"; else say "未知"; fi
}
network_summary() {
    limit=$1
    cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null) || cc=
    qcfg=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null) || qcfg=
    case "$cc" in
        bbr|bbr2|bbr3) say "BBR：已启用（$cc，本机新建 TCP）";;
        '') say "BBR：未知";;
        *) say "BBR：不是默认算法（当前 $cc）";;
    esac
    say "默认队列：${qcfg:-未知}（配置值）"
    if has ip; then
        if addr4=$(interface_addrs 4); then say "IPv4 地址：$(printf '%s\n' "$addr4" | brief_lines "$limit")"; else say "IPv4 地址：未知"; fi
        if addr6=$(interface_addrs 6); then say "IPv6 地址：$(printf '%s\n' "$addr6" | brief_lines "$limit")"; else say "IPv6 地址：未知"; fi
        if routes4=$(ip -4 route show default 2>/dev/null); then
            dev4=$(printf '%s\n' "$routes4" | route_devices)
            say "IPv4 默认出口：$(printf '%s\n' "$dev4" | brief_lines "$limit")"
        else dev4=; unset routes4; say "IPv4 默认出口：未知"; fi
        if routes6=$(ip -6 route show default 2>/dev/null); then
            dev6=$(printf '%s\n' "$routes6" | route_devices)
            say "IPv6 默认出口：$(printf '%s\n' "$dev6" | brief_lines "$limit")"
        else dev6=; unset routes6; say "IPv6 默认出口：未知"; fi
        devs=$(printf '%s\n%s\n' "$dev4" "$dev6" | awk 'NF && !seen[$0]++')
        if [ -n "$devs" ]; then
            printf '%s\n' "$devs" | while IFS= read -r dev; do
                printf '%s: %s\n' "$dev" "$(show_qdisc "$dev")"
            done | { res=$(brief_lines "$limit"); say "出口实际队列：$res"; }
        elif [ -z "${routes4+x}" ] || [ -z "${routes6+x}" ]; then
            say "出口实际队列：未知"
        else
            say "出口实际队列：未发现默认出口"
        fi
    else
        say "地址、默认出口和实际队列：缺少 ip，无法读取"
    fi
    case "$(ipv6_state)" in
        0) ip6state="未全局禁用";;
        1) ip6state="内核报告禁用";;
        *) ip6state="未知";;
    esac
    ip4state="防火墙未核对"
    if [ -f "$RSTATE/ipv4.confirmed" ]; then
        ip4state="有 netctl 阻断记录"
    elif has nft && nft list tables >/dev/null 2>&1; then
        if table_exists "$TABLE" || table_exists netctl_ipv4; then ip4state="被 netctl 阻断"; else ip4state="无 netctl 阻断"; fi
    fi
    say "协议状态：IPv4 $ip4state | IPv6 $ip6state"
    if [ -r "$DNS" ]; then
        dnslist=$(awk '$1=="nameserver" && NF>1 {
            if ($2=="127.0.0.53" || $2=="127.0.0.54") print $2 "（本地解析器）"; else print $2
        }' "$DNS" 2>/dev/null)
        say "DNS：$(printf '%s\n' "$dnslist" | brief_lines "$limit")"
    else
        say "DNS：未知"
    fi
}
status() {
    say "$OSNAME | $(uname -r) | netctl $NETCTL_VERSION"
    network_summary 999999
    if pending; then say "待确认：IPv$(cat "$P/action")（--confirm / --rollback）"; fi
    if [ -r "$GAI" ]; then awk '/^# BEGIN NETCTL$/ {on=1} /^# END NETCTL$/ {on=0} on && /^precedence ::ffff:/ {print "地址优先级：" ($3==100?"IPv4":"IPv6")}' "$GAI"; fi
    say "DNS 管理方式：$(dns_mode)"
    if [ "$(dns_mode)" = resolved ] && has resolvectl; then resolvectl dns 2>/dev/null || :; else cat "$DNS" 2>/dev/null || :; fi
    if has ip; then
        say "默认路由："
        ip -4 route show default
        ip -6 route show default
    fi
}
execute() {
    lock || return 1
    op=$1
    shift
    "$op" "$@"
    rc=$?
    exec 9>&-
    return "$rc"
}
install_self() {
    root
    src=$0
    case "$src" in /*) ;; *) src=./$src;; esac
    [ -f "$src" ] || { err "请先保存脚本文件，再使用 sh 文件名 --install"; return 1; }
    sh -n "$src" || return 1
    mkdir -p "$(dirname "$SELF")" || return 1
    [ ! -L "$SELF" ] && { [ ! -e "$SELF" ] || [ -f "$SELF" ]; } || { err "安装目标不是普通文件"; return 1; }
    if [ -e "$SELF" ] && cmp -s "$src" "$SELF"; then say "netctl $NETCTL_VERSION 已安装。"; return 0; fi
    lock || return 1
    assert_idle || return 1
    if [ -e "$SELF" ]; then
        backup=$(mktemp "$SELF.bak.XXXXXXXX") || return 1
        cp -p "$SELF" "$backup" || return 1
        say "旧命令已备份：$backup"
    fi
    it=$(mktemp "$(dirname "$SELF")/.netctl-install.XXXXXXXX") || return 1
    if cp "$src" "$it" && chmod 755 "$it" && mv -f "$it" "$SELF"; then
        say "已安装 netctl $NETCTL_VERSION。安装未修改网络。"
        return 0
    fi
    rm -f "$it"
    return 1
}
menu() {
    while :; do
        printf '\n'
        printf '%s\n' \
            "netctl ${NETCTL_VERSION} | ${OSNAME}" \
            '------------------------------'
        network_summary 2
        printf '\n'
        printf '%s\n' \
            'IPv4' \
            '   1. IPv4 优先' \
            '   5. 试停 IPv4' \
            '   6. 恢复 IPv4' \
            '' \
            'IPv6' \
            '   2. IPv6 优先' \
            '   3. 试停 IPv6' \
            '   4. 恢复 IPv6' \
            '' \
            'DNS' \
            '   7. Cloudflare DNS' \
            '   8. Google DNS' \
            '   9. 混合 DNS' \
            '  10. 自定义 DNS' \
            '  15. 恢复 DNS' \
            '' \
            '状态与恢复' \
            '  11. 查看状态' \
            '  12. 恢复新版修改' \
            '  13. 确认试停' \
            '  14. 立即回滚' \
            '' \
            '   0. 退出'
        printf '\n请选择 [0–15]：'
        IFS= read -r opt || return 0
        case "$opt" in
            1) execute priority 4;; 2) execute priority 6;;
            3) execute trial 6;; 4) execute unblock6;;
            5) execute trial 4;; 6) execute unblock4;;
            7) execute preset cf;; 8) execute preset gg;; 9) execute preset mix;;
            10) printf '首选 DNS：'; IFS= read -r a || return 0
                printf '备用 DNS（可留空）：'; IFS= read -r b || return 0
                execute dns_set "$a" "$b";;
            11) status;;
            15) if yesno "只恢复 netctl 修改过的 DNS？"; then execute restore_dns; fi;;
            12) if yesno "恢复新版修改？可能影响当前网络"; then execute restore_all; fi;;
            13) execute commit;; 14) execute rollback;; 0) return 0;;
            *) say "无效选项";;
        esac
    done
}
case "${1:-}" in
    '') menu;;
    --install) install_self;;
    --version|-V) say "netctl $NETCTL_VERSION";;
    --status) status;;
    --confirm) execute commit;;
    --rollback) execute rollback "${2:-}";;
    --watch)
        root
        [ "$#" -eq 2 ] && pending && [ "$(cat "$P/token")" = "$2" ] || exit 1
        touch "$P/ready" || exit 1
        sleep "$WAIT"
        execute rollback "$2";;
    --help|-h) say "netctl [--install | --status | --version | --confirm | --rollback]";;
    *) err "未知选项，使用 netctl --help"; exit 2;;
esac
