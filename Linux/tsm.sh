#!/usr/bin/env bash
# Tailscale Manager (tsm) v1.0.3 | Debian / Ubuntu / systemd LXC
# Installing the manager does not change Tailscale or network settings.
set -u
VERSION=1.0.3
DEST=/usr/local/bin/tsm
URL=https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/tsm.sh
UNIT=tailscaled.service
export LC_ALL=C
if [[ $EUID -ne 0 ]]; then
    echo "请使用 root 或 sudo 运行。"; exit 1
fi
install_self() {
    local tmp
    tmp=$(mktemp /usr/local/bin/.tsm.XXXXXX) || return 1
    if bash -n "$1" && install -m 755 "$1" "$tmp" && mv -f "$tmp" "$DEST"; then
        echo "管理脚本已安装：$DEST"; echo "输入 tsm 打开管理菜单。"
    else
        rm -f "$tmp"; return 1
    fi
}
if [[ "$#" -gt 0 ]]; then
    case "$1" in
        --install) install_self "$0"; exit $? ;;
        --version) echo "$VERSION"; exit 0 ;;
        *) echo "用法：tsm [--install|--version]"; exit 2 ;;
    esac
fi
if [[ ! -t 0 || ! -t 1 ]]; then
    if [[ -r /dev/tty && -w /dev/tty ]]; then
        exec </dev/tty >/dev/tty 2>&1 || exit 1
    else
        echo "请在交互式终端运行 tsm。"; exit 1
    fi
fi
R='' G='' Y='' C='' B='' N=''
if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
    R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'; B=$'\033[1m'; N=$'\033[0m'
fi
line() { printf '%s%s%s\n' "$C" '────────────────────────────────────────────────────────────' "$N"; }
info() { printf '%s%s%s\n' "$C" "$*" "$N"; }
warn() { printf '%s%s%s\n' "$Y" "$*" "$N"; }
err() { printf '%s%s%s\n' "$R" "$*" "$N" >&2; }
ok() { printf '%s%s%s\n' "$G" "$*" "$N"; }
pause() { printf '\n'; read -r -p '按 Enter 返回菜单...' _ || exit 0; }
ask() { read -r -p "$1 [y/N] " answer || return 1; [[ "$answer" == y || "$answer" == Y ]]; }
danger() {
    warn '此操作可能影响远程 SSH、子网转发或出口流量。'
    if [[ -n "$SSH_CONNECTION" ]]; then warn '检测到 SSH 会话，请先确保有独立管理通道。'; fi
    ask "$1"
}
# SSH_CONNECTION may be unset on a console.
SSH_CONNECTION=$(printenv SSH_CONNECTION || true)
has() { command -v "$1" >/dev/null 2>&1; }
ts_ready() { has tailscale || { err '未安装 Tailscale，请先使用 01 安装。'; return 1; }; }
systemd_ready() {
    has systemctl && [[ -d /run/systemd/system ]] || { err '当前环境不是 systemd 容器/主机，请在宿主机管理服务。'; return 1; }
    [[ $(systemctl show -p LoadState --value "$UNIT" 2>/dev/null) == loaded ]] || { err '未找到 tailscaled 服务。'; return 1; }
}
run() {
    printf '%s执行：%s' "$C" "$N"; printf ' %q' "$@"; printf '\n'
    local rc=0
    "$@" || rc=$?
    if ((rc==0)); then ok '操作成功'; else err "操作失败（退出码 $rc），请查看上方信息。"; fi
    return "$rc"
}
opt() { printf '  %s%2s%s  %s\n' "$C" "$1" "$N" "$2"; }
headpage() { printf '\n%s%s%s\n' "$B" "$1" "$N"; line; }
# GitHub mirror selection, independent of tailscaled and shell proxy variables.
GH_MIRROR=https://gh-proxy.com
GH_CONFIG=/etc/tsm/github-mode
github_mode() {
    local mode=''
    [[ ! -f "$GH_CONFIG" ]] || IFS= read -r mode < "$GH_CONFIG"
    case "$mode" in direct) printf 'direct';; *) printf 'mirror';; esac
}
github_label() {
    if [[ $(github_mode) == direct ]]; then printf 'GitHub 直连'; else printf 'gh-proxy.com 加速'; fi
}
github_url() {
    if [[ "$1" == direct ]]; then printf '%s\n' "$URL"; else printf '%s/%s\n' "$GH_MIRROR" "$URL"; fi
}
github_save() {
    local tmp
    mkdir -p "$(dirname "$GH_CONFIG")" || return 1
    tmp=$(mktemp "$(dirname "$GH_CONFIG")/.github-mode.XXXXXX") || return 1
    if printf '%s\n' "$1" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$GH_CONFIG"; then
        ok "已切换：$(github_label)"
    else rm -f "$tmp"; err '保存下载模式失败。'; return 1; fi
}
github_download() {
    local mode="$1" dest="$2" url
    url=$(github_url "$mode")
    info "下载地址：$url"
    if ! curl -fsSL --connect-timeout 12 --max-time 90 "$url" -o "$dest"; then
        err '下载失败，请检查网络或切换下载渠道。'; return 1
    fi
    if ! grep -q '^# Tailscale Manager (tsm)' "$dest" || ! grep -q '^VERSION=[0-9]' "$dest" || ! bash -n "$dest"; then
        err '返回内容不是有效管理脚本，已拒绝使用。'; return 1
    fi
}
github_test() {
    local mode="$1" tmp
    tmp=$(mktemp) || return 1
    if github_download "$mode" "$tmp"; then ok '下载测试成功（已通过脚本标识及 Bash 语法检查）。'; else warn '下载测试失败。'; fi
    rm -f "$tmp"
}
github_menu() {
    has curl || { err '缺少 curl。'; return; }
    headpage 'GitHub 下载渠道'
    printf '  当前渠道：%s\n  中转地址：%s\n' "$(github_label)" "$GH_MIRROR"
    printf '\n'
    opt 1 '使用 gh-proxy.com 中转加速（默认）'
    opt 2 '使用 GitHub 原始地址直连'
    opt 3 '测试中转加速'
    opt 4 '测试 GitHub 直连'
    opt 5 '恢复默认下载渠道（中转加速）'
    opt 0 '返回'
    read -r -p '请选择：' n || return
    case "$n" in
        1) github_save mirror;;
        2) github_save direct;;
        3) github_test mirror;;
        4) github_test direct;;
        5) rm -f "$GH_CONFIG" && ok '已恢复默认中转加速。';;
    esac
    info '仅影响管理脚本从 GitHub 下载更新，不改变 Tailscale 服务、网络或系统代理。'
}

status_header() {
    local ver='未安装' svc='未知' boot='未知' ip='未连接' state='未知' node
    node=$(hostname 2>/dev/null || echo unknown)
    if has tailscale; then
        ver=$(tailscale version 2>/dev/null | head -n 1); [[ -n "$ver" ]] || ver='未知'
        ip=$(timeout 3 tailscale ip -4 2>/dev/null | head -n 1); [[ -n "$ip" ]] || ip='未连接'
        if has python3; then
            state=$(timeout 3 tailscale status --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print({"Running":"已连接","Stopped":"已断开","NeedsLogin":"待登录","NeedsMachineAuth":"待授权","Starting":"启动中"}.get(d.get("BackendState"),"未知"))' 2>/dev/null)
            [[ -n "$state" ]] || state='未知'
        else
            [[ "$ip" != '未连接' ]] && state='有虚拟 IP'
        fi
    fi
    if has systemctl && [[ -d /run/systemd/system ]]; then
        case "$(systemctl is-active "$UNIT" 2>/dev/null)" in active) svc='运行中';; inactive) svc='已停止';; failed) svc='故障';; esac
        case "$(systemctl is-enabled "$UNIT" 2>/dev/null)" in enabled|enabled-runtime) boot='已启用';; disabled) boot='已关闭';; masked) boot='已屏蔽';; esac
    fi
    printf '  主机：%s    内核：%s\n' "$node" "$ver"
    printf '  服务：%s    自启：%s    组网：%s\n' "$svc" "$boot" "$state"
    printf '  Tailscale IP：%s\n' "$ip"
    printf '  GitHub 下载：%s\n' "$(github_label)"
    printf '  IPv4 转发：%s    IPv6 转发：%s\n' "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo '?')" "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo '?')"
}
install_core() {
    if has tailscale; then
        tailscale version
        opt 1 '检查可用更新'; opt 2 '更新当前发布渠道'; opt 0 '返回'
        read -r -p '请选择：' n || return
        case "$n" in
            1) run tailscale update --dry-run;;
            2) danger '确认更新 Tailscale？' && run tailscale update --yes;;
        esac
    else
        warn '将通过 Tailscale 官方安装脚本安装软件及服务，不会主动登录。'
        ask '确认安装？' || return
        has curl || { err '缺少 curl，请先安装 curl。'; return; }
        local tmp
        tmp=$(mktemp) || return
        if curl -fsSL --connect-timeout 15 --max-time 120 https://tailscale.com/install.sh -o "$tmp"; then run bash "$tmp"; else err '下载安装脚本失败。'; fi
        rm -f "$tmp"
    fi
}
show_prefs() {
    ts_ready || return
    has python3 || { warn '缺少 python3，无法解析设置；请安装 python3。'; return; }
    # Only selected fields are printed; do not dump identity or keys.
    tailscale debug prefs | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit("无法读取当前配置，请确认 tailscaled 正常运行。")
def flag(k): return {True:"开启",False:"关闭"}.get(d.get(k),"未知")
r=d.get("AdvertiseRoutes")
r=r if isinstance(r,list) else []
print("发布子网：",", ".join(x for x in r if x not in ("0.0.0.0/0","::/0")) or "无")
print("发布出口：","开启" if any(x in ("0.0.0.0/0","::/0") for x in r) else "关闭")
print("接收路由：",flag("RouteAll"))
print("子网 SNAT：",{"开启":"关闭","关闭":"开启"}.get(flag("NoSNAT"),"未知"))
print("接收 DNS：",flag("CorpDNS"))
print("Tailscale SSH：",flag("RunSSH"))
print("出口节点：",d.get("ExitNodeIP") if d.get("ExitNodeIP") not in (None,"","invalid IP","0.0.0.0","::") else d.get("ExitNodeID") or "未选择")
print("出口允许 LAN：",flag("ExitNodeAllowLANAccess"))
print("自定义控制服务器：",d.get("ControlURL") or "默认")
'
}
peer_list() {
    # Peer contains other nodes only; Self is never included.
    timeout 8 tailscale status --json | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit("无法读取节点列表，请确认 Tailscale 服务正常。")
if not isinstance(d.get("Peer"),dict): sys.exit(0)
for p in sorted(d["Peer"].values(),key=lambda x:(x.get("HostName") or "").lower()):
    ips=p.get("TailscaleIPs") or []
    ip=next((i for i in ips if ":" not in i),ips[0] if ips else "")
    name=p.get("HostName") or p.get("DNSName") or ip
    name=" ".join(name.split())
    online=p.get("Online")
    state="在线" if online is True else "离线" if online is False else "未知"
    if ip: print(ip+"\t"+name+"\t"+state)
'
}
ping_target() {
    local target="$1"
    [[ -n "$target" && "$target" != -* && "$target" != *[[:space:]]* ]] || { err '目标无效'; return 1; }
    timeout 30 tailscale ping --c=5 --timeout=3s --until-direct=true "$target" || { warn '检测未正常完成，请查看上方输出。'; return 1; }
}
ping_menu() {
    ts_ready || return
    local target peers ip name state n i index
    local -a ips=() names=() states=()
    while true; do
        headpage '节点直连检测'
        ips=(); names=(); states=()
        if has python3; then
            if peers=$(peer_list); then
                while IFS=$'\t' read -r ip name state; do
                    [[ -n "$ip" ]] || continue
                    ips+=("$ip"); names+=("$name"); states+=("$state")
                done <<< "$peers"
            else warn '自动读取失败，可以使用手动检测。'; fi
        else warn '自动读取节点需要 python3，可以使用手动检测。'; fi
        if (("${#ips[@]}" > 0)); then
            printf '  已发现 %s 个其他节点（自动排除本机）\n\n' "${#ips[@]}"
            printf '  %-4s %-24s %-39s %s\n' '编号' '节点名称' 'Tailscale IP' '状态'
            line
            for i in "${!ips[@]}"; do
                printf '  %s%02d%s   %-24s %-39s ' "$C" "$((i+1))" "$N" "${names[i]}" "${ips[i]}"
                case "${states[i]}" in
                    在线) printf '%s在线%s\n' "$G" "$N";;
                    离线) printf '%s离线%s\n' "$Y" "$N";;
                    *) printf '未知\n';;
                esac
            done
        else
            warn '没有读取到可选节点。'
        fi
        line
        opt A '检测全部节点（包括离线节点）'
        opt M '手动输入 IP 或节点名称'
        opt R '刷新节点列表'
        opt 00 '返回主菜单'
        read -r -p '请选择节点编号或功能 [A/M/R/00]：' n || return
        case "$n" in
            0|00) return;;
            r|R) continue;;
            m|M)
                read -r -p '输入节点名称或 IP：' target || return
                headpage "手动检测：$target"
                ping_target "$target" || true;;
            a|A)
                if (("${#ips[@]}" == 0)); then warn '没有可检测的节点。'; else
                    for i in "${!ips[@]}"; do
                        headpage "${names[i]} (${ips[i]})"
                        ping_target "${ips[i]}" || true
                    done
                fi;;
            *)
                if [[ "$n" =~ ^[0-9]{1,6}$ ]]; then
                    index=$((10#$n-1))
                    if ((index>=0 && index<${#ips[@]})); then
                        headpage "${names[index]} (${ips[index]})"
                        ping_target "${ips[index]}" || true
                    else warn '节点编号不存在。'; fi
                else warn '无效选项，请输入节点编号、A、M、R 或 00。'; fi;;
        esac
        printf '\n'
        info 'via IP:端口 = 直连（可能是局域网 IP）；via DERP = 中继；peer-relay = 节点中继。'
        read -r -p '按 Enter 返回节点检测菜单...' _ || return
    done
}
forward_status() {
    printf 'IPv4 forwarding: '; cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
    printf 'IPv6 forwarding: '; cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || true
}
routes_menu() {
    ts_ready || return
    show_prefs; printf '\n'
    opt 1 '设置发布子网（完整列表）'; opt 2 '停止发布所有子网'
    opt 3 '接收其他节点的子网路由'; opt 4 '关闭接收子网路由'
    opt 5 '开启子网 SNAT'; opt 6 '关闭子网 SNAT'; opt 0 '返回'
    read -r -p '请选择：' n || return
    local routes
    case "$n" in
        1)
            has python3 || { err '需要 python3 校验 CIDR。'; return; }
            read -r -p '输入全部要发布的网段（逗号分隔）：' routes || return
            routes=$(python3 -c 'import ipaddress,sys
try:
    a=[ipaddress.ip_network(x.strip(),strict=True) for x in sys.argv[1].split(",")]
    if any(x.prefixlen==0 for x in a): raise ValueError("请通过出口节点菜单设置默认路由")
    print(",".join(dict.fromkeys(map(str,a))))
except ValueError as e: sys.exit(str(e))' "$routes") || return
            forward_status
            warn "将替换已有发布子网为：$routes；不是追加。"
            warn '如果没有开启对应协议的 IP 转发，请先使用 08。'
            danger '确认修改？' && run tailscale set "--advertise-routes=$routes";;
        2) danger '确认停止发布全部子网？' && run tailscale set --advertise-routes=;;
        3) danger '确认接收其他节点子网？可能影响现有路由。' && run tailscale set --accept-routes=true;;
        4) danger '确认关闭接收子网路由？' && run tailscale set --accept-routes=false;;
        5) danger '确认开启 SNAT？' && run tailscale set --snat-subnet-routes=true;;
        6) warn '关闭 SNAT 需要正确配置回程路由。'; danger '确认关闭 SNAT？' && run tailscale set --snat-subnet-routes=false;;
    esac
    info '新增子网可能还需要控制面板审批；本脚本不会自动审批。'
}
exit_menu() {
    ts_ready || return
    show_prefs; printf '\n'; tailscale status
    opt 1 '将本机发布为出口节点'; opt 2 '取消本机出口节点'
    opt 3 '使用其他节点作为出口（保留 LAN）'; opt 4 '取消使用出口节点'
    opt 0 '返回'
    read -r -p '请选择：' n || return
    local node
    case "$n" in
        1) forward_status; danger '确认发布本机为出口节点？' && run tailscale set --advertise-exit-node=true;;
        2) danger '确认取消本机出口节点？' && run tailscale set --advertise-exit-node=false;;
        3) read -r -p '输入出口节点名称或 Tailscale IP：' node || return
           [[ -n "$node" && "$node" != -* && "$node" != *[[:space:]]* ]] || { err '目标无效'; return; }
           danger '确认切换默认出口？' && run tailscale set "--exit-node=$node" --exit-node-allow-lan-access=true;;
        4) danger '确认恢复本机默认出口？' && run tailscale set --exit-node=;;
    esac
    info '出口节点可能需要控制面板批准。'
}
forward_menu() {
    forward_status
    opt 1 '持久开启 IPv4 转发'; opt 2 '持久开启 IPv4 + IPv6 转发'; opt 0 '返回'
    read -r -p '请选择：' n || return
    [[ "$n" == 1 || "$n" == 2 ]] || return
    warn 'LXC/Docker 若无权限，需要在宿主机或容器配置中开启转发。'
    danger '确认开启 IP 转发？' || return
    local file=/etc/sysctl.d/99-tsm-forward.conf tmp
    run sysctl -w net.ipv4.ip_forward=1 || return
    if [[ "$n" == 2 ]]; then
        run sysctl -w net.ipv6.conf.all.forwarding=1 || { warn 'IPv4 已开启，但 IPv6 失败，未写入新持久配置。'; return; }
    fi
    mkdir -p /etc/sysctl.d || return
    tmp=$(mktemp /etc/sysctl.d/.tsm.XXXXXX) || return
    { printf 'net.ipv4.ip_forward = 1\n'; if [[ "$n" == 2 ]] || grep -q '^net.ipv6.conf.all.forwarding = 1$' "$file" 2>/dev/null; then printf 'net.ipv6.conf.all.forwarding = 1\n'; fi; } > "$tmp"
    if chmod 644 "$tmp" && mv -f "$tmp" "$file"; then ok "已保存：$file"; else rm -f "$tmp"; err '运行时已开启，但持久化失败。'; fi
}
service_menu() {
    opt 1 '启动 tailscaled'; opt 2 '重启 tailscaled'; opt 3 '停止 tailscaled'
    opt 4 '开启开机自启'; opt 5 '关闭开机自启'; opt 6 '查看服务详情'; opt 0 '返回'
    read -r -p '请选择：' n || return
    [[ "$n" != 0 ]] || return
    systemd_ready || return
    case "$n" in
        1) run systemctl start "$UNIT";;
        2) danger '确认重启？' && run systemctl restart "$UNIT";;
        3) danger '确认停止？' && run systemctl stop "$UNIT";;
        4) run systemctl enable "$UNIT";;
        5) ask '确认关闭自启（不停止当前服务）？' && run systemctl disable "$UNIT";;
        6) systemctl status "$UNIT" --no-pager -l;;
    esac
}
connect_menu() {
    ts_ready || return
    opt 1 '连接 / 恢复组网（保留设置）'; opt 2 '断开组网（保留登录状态）'; opt 3 '登录 / 切换认证'; opt 4 '退出登录'; opt 0 '返回'
    read -r -p '请选择：' n || return
    case "$n" in
        1) run tailscale up;;
        2) danger '确认断开组网？' && run tailscale down;;
        3) danger '确认进入登录流程？' && run tailscale login;;
        4) warn '退出登录后，需要重新认证。'; danger '确认退出登录？' && run tailscale logout;;
    esac
}
advanced_menu() {
    ts_ready || return
    show_prefs; printf '\n'
    opt 1 '开启接收 Tailscale DNS'; opt 2 '关闭接收 Tailscale DNS'
    opt 3 '开启 Tailscale SSH'; opt 4 '关闭 Tailscale SSH'
    opt 5 '修改 Tailscale 节点名称'; opt 0 '返回'
    read -r -p '请选择：' n || return
    local name
    case "$n" in
        1) danger '确认修改 DNS？' && run tailscale set --accept-dns=true;;
        2) danger '确认关闭 Tailscale DNS？' && run tailscale set --accept-dns=false;;
        3) danger '确认开启 Tailscale SSH（需 ACL 允许）？' && run tailscale set --ssh=true;;
        4) danger '确认关闭 Tailscale SSH？' && run tailscale set --ssh=false;;
        5) read -r -p '输入节点名称：' name || return
           [[ "$name" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || { err '名称须为 1–63 位字母、数字或连字符。'; return; }
           ask '确认修改名称？' && run tailscale set "--hostname=$name";;
    esac
}
diagnostics() {
    headpage '当前路由与网络诊断'
    if has ip; then ip -brief addr; printf '\n'; ip route; printf '\n'; ip rule; printf '\n'; ip route show table 52 2>/dev/null || true; printf '\n'; ip -6 route show table 52 2>/dev/null || true; fi
    printf '\n'; forward_status
    if has tailscale; then printf '\n'; tailscale status; printf '\n'; show_prefs; fi
}
logs_menu() {
    has journalctl && [[ -d /run/systemd/system ]] || { err '当前环境没有 systemd 日志。'; return; }
    opt 1 '最近 100 行'; opt 2 '实时日志（Ctrl+C 退出）'; opt 0 '返回'
    read -r -p '请选择：' n || return
    case "$n" in 1) journalctl -u "$UNIT" -n 100 --no-pager;; 2) journalctl -u "$UNIT" -n 30 -f;; esac
}
update_manager() {
    has curl || { err '缺少 curl。'; return; }
    ask '确认从 GitHub 更新管理脚本（不修改 Tailscale 配置）？' || return
    local tmp
    tmp=$(mktemp) || return
    if github_download "$(github_mode)" "$tmp" && install_self "$tmp"; then
        rm -f "$tmp"; ok '已更新，重新进入菜单。'; exec "$DEST"
    else rm -f "$tmp"; err '更新失败，原脚本未主动删除。'; fi
}
# Ctrl+C ends foreground diagnostics, not the entire menu.
trap ':' INT
while true; do
    if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then printf '\033[2J\033[H'; fi
    line
    printf '%s  TAILSCALE  ·  组网管理中心  v%s%s\n' "$B$C" "$VERSION" "$N"
    line; status_header; line
    printf '%s  基础管理%s\n' "$B" "$N"
    opt 01 '安装 / 升级 Tailscale'
    opt 02 '连接 / 登录管理'
    opt 03 '查看节点与当前配置'
    opt 04 '网络检测（NAT / UDP / DERP）'
    opt 05 '节点直连检测（自动列表 / 手动 / 全部）'
    printf '%s  网络设置%s\n' "$B" "$N"
    opt 06 '子网路由 / SNAT 管理'
    opt 07 '出口节点管理'
    opt 08 'IP 转发设置'
    opt 09 'DNS / SSH / 节点名称'
    opt 10 '本机网络与路由诊断'
    printf '%s  系统维护%s\n' "$B" "$N"
    opt 11 '服务 / 开机自启管理'
    opt 12 '查看运行日志'
    opt 13 '更新管理脚本'
    opt 14 '卸载管理脚本（保留 Tailscale）'
    opt 15 'GitHub 下载渠道（加速 / 直连）'
    opt 00 '退出'
    line
    printf '  管理脚本：%s\n' "$DEST"
    read -r -p '  请选择 [00-15]：' choice || exit 0
    printf '\n'
    case "$choice" in
        01|1) install_core;;
        02|2) connect_menu;;
        03|3) if ts_ready; then tailscale status; printf '\n'; show_prefs; fi;;
        04|4) if ts_ready; then run timeout 45 tailscale netcheck; fi;;
        05|5) ping_menu;;
        06|6) routes_menu;;
        07|7) exit_menu;;
        08|8) forward_menu;;
        09|9) advanced_menu;;
        10) diagnostics;;
        11) service_menu;;
        12) logs_menu;;
        13) update_manager;;
        14) if ask '确认只删除管理脚本（不修改网络或卸载 Tailscale）？'; then rm -f "$DEST" && ok '已卸载管理脚本'; exit 0; fi;;
        15) github_menu;;
        00|0) exit 0;;
        *) warn '无效选项。';;
    esac
    pause
done
