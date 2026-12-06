#!/usr/bin/env bash
# Tailscale Manager (tsm) v1.1.0 | Debian / Ubuntu / systemd LXC
# Installing the manager does not change Tailscale or network settings.
set -u
VERSION=1.1.0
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

# Official Tailscale updates and host-scoped APT proxy settings.
APT_PROXY_FILE=/etc/apt/apt.conf.d/99-tailscale-proxy
APT_HOST=pkgs.tailscale.com
APT_PROBE=https://pkgs.tailscale.com/stable/
APT_LOCK_WAIT=300

auto_values() {
    has tailscale && has python3 || { printf '未知\t未知\n'; return; }
    timeout 3 tailscale debug prefs 2>/dev/null | python3 -c '
import json,sys
try:
    a=json.load(sys.stdin).get("AutoUpdate") or {}
    def state(v): return "开启" if v is True else "关闭" if v is False else "未明确设置"
    print(state(a.get("Check"))+"\t"+state(a.get("Apply")))
except Exception: print("未知\t未知")
'
}
auto_status() {
    local check apply
    IFS=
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
    printf '  自动更新：%s    GitHub：%s\n' "$(auto_label)" "$(github_label)"
    printf '  软件源下载：%s\n' "$(proxy_label)"
    printf '  IPv4 转发：%s    IPv6 转发：%s\n' "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo '?')" "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo '?')"
}
install_core() {
    if has tailscale; then
        tailscale version
        opt 1 '检查可用更新'; opt 2 '更新当前发布渠道'; opt 0 '返回'
        read -r -p '请选择：' n || return
        case "$n" in
            1) apt_wait && run tailscale update --dry-run;;
            2) core_update;;
        esac
    else
        warn '将通过 Tailscale 官方安装脚本安装软件及服务，不会主动登录。'
        ask '确认安装？' || return
        apt_wait || return
        has curl || { err '缺少 curl，请先安装 curl。'; return; }
        local tmp
        tmp=$(mktemp) || return
        if curl -fsSL --connect-timeout 15 --max-time 120 https://tailscale.com/install.sh -o "$tmp"; then
            if run bash "$tmp"; then core_health; else update_failure /dev/null; fi
        else err '下载安装脚本失败。'; fi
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
a=d.get("AutoUpdate") or {}
print("自动更新：",{True:"开启",False:"关闭"}.get(a.get("Apply"),"未明确设置"))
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
    printf '%s  TAILSCALE  /  组网管理中心                 v%s%s\n' "$B$C" "$VERSION" "$N"
    line; status_header; line
    printf '\n%s  [ 基础管理 · 连接与诊断 ]%s\n' "$B$C" "$N"
    opt 01 '安装 / 升级 Tailscale'
    opt 02 '连接 / 登录管理'
    opt 03 '查看节点与当前配置'
    opt 04 '网络检测（NAT / UDP / DERP）'
    opt 05 '节点直连检测（自动列表 / 手动 / 全部）'
    printf '\n%s  [ 网络配置 · 路由与服务 ]%s\n' "$B$C" "$N"
    opt 06 '子网路由 / SNAT 管理'
    opt 07 '出口节点管理'
    opt 08 'IP 转发设置'
    opt 09 'DNS / SSH / 节点名称'
    opt 10 '本机网络与路由诊断'
    printf '\n%s  [ 系统维护 · 更新与下载 ]%s\n' "$B$C" "$N"
    opt 11 '服务 / 开机自启管理'
    opt 12 '查看运行日志'
    opt 16 'Tailscale 自动更新管理'
    opt 17 'Tailscale 软件源代理 / 测速'
    printf '\n%s  [ 管理工具 · 脚本自身 ]%s\n' "$B$C" "$N"
    opt 13 '更新管理脚本'
    opt 15 'GitHub 下载渠道（加速 / 直连）'
    opt 14 '卸载管理脚本（保留 Tailscale）'
    printf '\n'
    opt 00 '退出'
    line
    printf '  管理脚本：%s\n' "$DEST"
    read -r -p '  请选择 [00-17]：' choice || exit 0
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
        16) auto_menu;;
        17) proxy_menu;;
        00|0) exit 0;;
        *) warn '无效选项。';;
    esac
    pause
done
\t' read -r check apply <<< "$(auto_values)"
    printf '  自动检查：%s    自动安装：%s\n' "${check:-未知}" "${apply:-未知}"
}
auto_label() {
    local check apply
    IFS=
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
\t' read -r check apply <<< "$(auto_values)"
    printf '%s' "${apply:-未知}"
}

# Read APT's merged configuration (including pre-existing manual settings).
apt_value() {
    apt-config dump 2>/dev/null | awk -v key="$1" '
        tolower($1)==tolower(key) {
            sub(/^[^[:space:]]+[[:space:]]+"/,"")
            sub(/";[[:space:]]*$/,"")
            value=$0
        }
        END { if (length(value)) print value }'
}
proxy_effective() {
    local p key
    has apt-config || return 1
    for key in "Acquire::https::Proxy::$APT_HOST" "Acquire::http::Proxy::$APT_HOST"; do
        p=$(apt_value "$key")
        if [[ -n "$p" ]]; then printf '%s\n' "$p"; return; fi
    done
    for key in Acquire::https::Proxy-Auto-Detect Acquire::http::Proxy-Auto-Detect Acquire::https::ProxyAutoDetect Acquire::http::ProxyAutoDetect; do
        p=$(apt_value "$key")
        if [[ -n "$p" ]]; then printf '%s\n' 'AUTO'; return; fi
    done
    for key in Acquire::https::Proxy Acquire::http::Proxy; do
        p=$(apt_value "$key")
        if [[ -n "$p" ]]; then printf '%s\n' "$p"; return; fi
    done
    # Environment or APT-specific overrides may also affect individual calls.
    if [[ -n "${https_proxy:-}${http_proxy:-}${HTTPS_PROXY:-}${HTTP_PROXY:-}${APT_CONFIG:-}" ]]; then
        printf '%s\n' 'AUTO'
    else
        printf '%s\n' 'DIRECT'
    fi
}
proxy_safe_url() {
    # No credentials, shell metacharacters, or arbitrary APT syntax.
    # DNS names, IPv4, and bracketed IPv6 are supported.
    has python3 || return 1
    python3 -c '
import ipaddress,re,sys,urllib.parse
s=sys.argv[1]
try:
    p=urllib.parse.urlsplit(s)
    assert p.scheme=="http" and p.hostname and p.port and 1<=p.port<=65535
    assert not p.username and p.password is None and not p.path and not p.query and not p.fragment
    h=p.hostname
    if ":" in h: ipaddress.IPv6Address(h)
    elif re.fullmatch(r"[0-9.]+",h): ipaddress.IPv4Address(h)
    else:
        assert len(h)<=253 and all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?",x) for x in h.rstrip(".").split("."))
    assert re.fullmatch(r"http://(?:\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]+):[0-9]{1,5}",s)
except (ValueError,AssertionError): sys.exit(1)
' "$1"
}
proxy_label() {
    local p
    p=$(proxy_effective) || { printf '未知'; return; }
    case "$p" in
        DIRECT|direct) printf '官方直连（APT 配置）';;
        AUTO) printf '外部自动 / 环境代理';;
        *) if proxy_safe_url "$p"; then printf 'HTTP 代理 · %s' "${p#http://}"; else printf '外部代理（地址已隐藏）'; fi;;
    esac
}
proxy_status() {
    printf '  软件源模式：%s\n' "$(proxy_label)"
    printf '  生效范围：APT → %s（不修改其他域名）\n' "$APT_HOST"
    if [[ -f "$APT_PROXY_FILE" ]]; then
        printf '  专用文件：%s\n' "$APT_PROXY_FILE"
    else
        printf '  专用文件：未创建（可能继承其他 APT 设置）\n'
    fi
    printf '  当前设置以 APT 合并配置为准；不显示其他代理的凭据。\n'
}
proxy_write() {
    local value="$1" tmp effective
    has apt-config || { err '当前系统没有 APT。'; return 1; }
    [[ "$value" == DIRECT ]] || proxy_safe_url "$value" || { err '代理地址不合法，或缺少 python3。'; return 1; }
    if [[ -e "$APT_PROXY_FILE" ]] && ! grep -Eq '^Acquire::https::Proxy::pkgs\.tailscale\.com ' "$APT_PROXY_FILE"; then
        err "已有同名非标准文件：$APT_PROXY_FILE，请先人工核对。"; return 1
    fi
    if [[ -f "$APT_PROXY_FILE" ]] && grep -Ev '^[[:space:]]*($|//|#|Acquire::(https|http)::Proxy::pkgs\.tailscale\.com[[:space:]]+"[^"]+";[[:space:]]*$)' "$APT_PROXY_FILE" | grep -q .; then
        err '该文件含其他 APT 设置，拒绝覆盖，请人工核对。'; return 1
    fi
    tmp=$(mktemp /etc/apt/apt.conf.d/.tsm-proxy.XXXXXX) || return 1
    if printf 'Acquire::https::Proxy::%s "%s";\n' "$APT_HOST" "$value" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$APT_PROXY_FILE"; then
        effective=$(proxy_effective)
        if [[ "$effective" == "$value" ]]; then
            ok "已保存并读取生效配置：$(proxy_label)"
        else
            warn '已保存，但 APT 合并配置不一致；可能存在优先级更高的配置，请检查。'
            return 1
        fi
    else
        rm -f "$tmp"; err '写入代理配置失败。'; return 1
    fi
}
# Curl explicitly selects a route and ignores curlrc and inherited no_proxy.
source_probe() {
    local proxy="$1" url="$2" speed="${3:-no}" rc
    local -a opts=(--connect-timeout 10 --max-time 35 --fail --silent --show-error --output /dev/null)
    has curl || { err '缺少 curl。'; return 1; }
    if [[ "$proxy" == DIRECT || "$proxy" == direct ]]; then
        opts+=(--noproxy '*' --proxy '')
        info '测试方式：官方直连（仅本次请求）'
    elif proxy_safe_url "$proxy"; then
        opts+=(--noproxy '' --proxy "$proxy")
        info "测试方式：HTTP 代理 · ${proxy#http://}"
    else
        err '无法安全复现外部代理配置；请先设置本脚本支持的 HTTP 代理。'; return 1
    fi
    if [[ "$speed" == yes ]]; then
        opts+=(--range 0-2097151 --max-filesize 4194304)
    fi
    printf '  测试地址：%s\n' "$url"
    curl -q "${opts[@]}" --write-out '  HTTP：%{http_code}  下载：%{size_download} B  平均：%{speed_download} B/s  耗时：%{time_total} s\n' "$url"
    rc=$?
    if ((rc==0)); then ok '请求成功'; else
        case "$rc" in
            5|6) err 'DNS 解析失败，请检查代理地址或系统 DNS。';;
            7) err '连接失败或端口拒绝；请检查 Sing-box 监听地址、端口、防火墙和路由。';;
            22) err '服务器返回 HTTP 错误。';;
            28) err '请求超时，可能是线路不通或速度过慢。';;
            35|60) err 'TLS 连接或证书异常；不会跳过证书验证。';;
            63) err '服务器可能不支持分段下载，已停止以限制测速流量。';;
            *) err "请求失败（curl $rc）。";;
        esac
    fi
    return "$rc"
}
proxy_configure() {
    local host port proxy
    has python3 || { err '缺少 python3。'; return; }
    read -r -p '  代理 IP / 主机名（IPv6 用方括号）：' host || return
    read -r -p '  HTTP / Mixed 端口 [7893]：' port || return
    port="${port:-7893}"; proxy="http://$host:$port"
    proxy_safe_url "$proxy" || { err 'IP、主机名或端口不合法。'; return; }
    source_probe "$proxy" "$APT_PROBE" || { warn '测试失败，原 APT 配置保持不变。'; return; }
    ask '确认永久保存此 Tailscale 软件源代理？' && proxy_write "$proxy"
}
source_speed() {
    local proxy url
    has apt-get || { err '缺少 apt-get。'; return; }
    # Use the actual candidate package URL (also works when already up to date).
    url=$(timeout 10 apt-get --print-uris download tailscale 2>/dev/null | awk -F"'" '$2 ~ /^https:\/\/pkgs\.tailscale\.com\/[A-Za-z0-9._\/%+~:-]+\.deb$/ {print $2; exit}')
    [[ -n "$url" ]] || { err '无法读取官方候选软件包地址；请确认 Tailscale APT 软件源及索引。'; return; }
    proxy=$(proxy_effective) || return
    info '使用当前 APT 代理设置下载实际候选软件包的前 2 MiB；不安装、不写入 APT 缓存。'
    source_probe "$proxy" "$url" yes
}
proxy_menu() {
    local n p
    has apt-config || { err '当前环境没有 APT。'; return; }
    while true; do
        headpage '软件源 · 下载与代理'
        proxy_status; line
        opt 01 '设置 / 修改 HTTP 代理（先检测，再保存）'
        opt 02 '测试当前软件源下载方式'
        opt 03 '测试指定 HTTP 代理（不保存）'
        opt 04 '测试官方直连（不修改配置）'
        opt 05 '实际软件包下载测速（2 MiB）'
        opt 06 '查看当前代理设置'
        opt 07 '恢复官方直连（仅 Tailscale 软件源）'
        opt 00 '返回主菜单'
        read -r -p '  请选择 [00-07]：' n || return
        case "$n" in
            0|00) return;;
            1|01) proxy_configure;;
            2|02) p=$(proxy_effective) && source_probe "$p" "$APT_PROBE";;
            3|03)
                local host port
                read -r -p '  代理 IP / 主机名：' host || return
                read -r -p '  HTTP / Mixed 端口 [7893]：' port || return
                source_probe "http://$host:${port:-7893}" "$APT_PROBE";;
            4|04) source_probe DIRECT "$APT_PROBE";;
            5|05) source_speed;;
            6|06) proxy_status;;
            7|07) ask '确认仅让 pkgs.tailscale.com 的 HTTPS APT 请求恢复直连？' && proxy_write DIRECT;;
            *) warn '无效选项。';;
        esac
        pause
    done
}

# Inspect kernel advisory locks, not mere existence of lock files.
apt_lock_owners() {
    python3 -c '
import os,sys
paths=("/var/lib/dpkg/lock-frontend","/var/lib/dpkg/lock","/var/lib/apt/lists/lock","/var/cache/apt/archives/lock")
keys=set()
for path in paths:
    try:
        s=os.stat(path); keys.add((os.major(s.st_dev),os.minor(s.st_dev),s.st_ino))
    except FileNotFoundError: pass
with open("/proc/locks") as f:
    for l in f:
        a=l.split()
        if len(a)<6 or a[1]=="->": continue
        try:
            major,minor,ino=a[5].split(":")
            if (int(major,16),int(minor,16),int(ino)) in keys: print(a[4])
        except ValueError: pass
' | sort -u
    return "${PIPESTATUS[0]}"
}
apt_wait() {
    has apt-get || return 0
    has python3 || { warn '缺少 python3，无法预检 APT 锁；由 APT 自身保护。'; return 0; }
    local owners pid elapsed=0
    while true; do
        owners=$(apt_lock_owners) || { warn '无法读取内核锁信息；由 APT 自身保护。'; return 0; }
        [[ -n "$owners" ]] || return 0
        if ((elapsed % 15 == 0)); then
            warn "APT / dpkg 正在使用中（已等待 ${elapsed}s / ${APT_LOCK_WAIT}s）。"
            while IFS= read -r pid; do
                [[ "$pid" =~ ^[0-9]+$ ]] || continue
                ps -p "$pid" -o pid=,etime=,args= 2>/dev/null || true
            done <<< "$owners"
        fi
        if ((elapsed>=APT_LOCK_WAIT)); then
            err '等待超时，已安全取消。不会删除锁或终止进程。'; return 1
        fi
        sleep 5 || { warn '已取消等待。'; return 1; }
        elapsed=$((elapsed+5))
    done
}
update_failure() {
    local log="$1"
    if grep -Eqi 'could not get lock|unable to acquire.*lock|held by process' "$log"; then
        warn 'APT 锁冲突（可能在预检后被其他进程取得）；请稍后再试。'
    elif grep -Eqi 'connection refused|connect \(111' "$log"; then
        warn '下载连接被拒绝：检查软件源代理 IP、端口（Sing-box 模板为 7893）和监听状态。'
    elif grep -Eqi 'temporary failure resolving|could not resolve|name or service not known' "$log"; then
        warn 'DNS 解析失败：检查代理主机名及系统 DNS。'
    elif grep -Eqi 'timed out|timeout|connection failed|failed to fetch' "$log"; then
        warn '下载失败：检查网络、软件源或代理；可在菜单 17 进行检测。'
    elif grep -Eqi 'dpkg was interrupted|unmet dependencies|dependency problems' "$log"; then
        warn '软件包状态或依赖异常：请检查 dpkg/APT，不自动修复或卸载软件。'
    else
        warn '更新失败，请根据上方官方输出排查。'
    fi
}
core_health() {
    local i
    info '当前客户端版本：'
    tailscale version | head -n 1
    if has systemctl && [[ -d /run/systemd/system ]]; then
        for ((i=0;i<10;i++)); do
            if systemctl is-active --quiet "$UNIT"; then
                ok 'tailscaled 服务运行中'
                if timeout 5 tailscale status >/dev/null 2>&1; then
                    ok '客户端状态查询成功'
                else warn '服务已启动，但组网状态尚未确认，请检查菜单 03。'; fi
                return 0
            fi
            sleep 1 || break
        done
        warn '服务未确认运行，请检查菜单 11 / 12；不会自动重启或修改网络。'
    fi
}
core_update() {
    ts_ready || return
    danger '确认更新当前发布渠道的 Tailscale？更新可能短暂中断组网。' || return
    apt_wait || return
    local log rc
    log=$(mktemp) || return
    info "软件源下载：$(proxy_label)"
    tailscale update --yes 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    if ((rc==0)); then ok '官方更新命令执行成功'; core_health
    else err "更新失败（退出码 $rc）。"; update_failure "$log"; fi
    rm -f "$log"
    return "$rc"
}
auto_menu() {
    local n
    ts_ready || return
    while true; do
        headpage 'Tailscale · 自动更新'
        printf '  当前版本：%s\n' "$(tailscale version 2>/dev/null | head -n 1)"
        auto_status; printf '  软件源下载：%s\n' "$(proxy_label)"; line
        opt 01 '开启官方自动更新'
        opt 02 '关闭官方自动更新'
        opt 03 '查看自动更新状态'
        opt 04 '检查当前渠道可用更新'
        opt 05 '立即更新（APT 锁保护）'
        opt 00 '返回主菜单'
        read -r -p '  请选择 [00-05]：' n || return
        case "$n" in
            0|00) return;;
            1|01) ask '确认启用官方自动更新？更新时组网可能短暂中断。' && run tailscale set --auto-update=true;;
            2|02) ask '确认关闭自动安装？' && run tailscale set --auto-update=false;;
            3|03) auto_status; info '未明确设置表示本机未指定值；可能继承默认或管理后台策略。';;
            4|04) apt_wait && run tailscale update --dry-run;;
            5|05) core_update;;
            *) warn '无效选项。';;
        esac
        pause
    done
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
