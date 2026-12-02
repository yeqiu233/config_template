#!/usr/bin/env bash
# Tailscale Manager (tsm) v1.0.1 | Debian / Ubuntu / systemd LXC
# Installing the manager does not change Tailscale or network settings.
set -u
VERSION=1.0.1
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
# Proxy configuration belongs only to this manager.
PD=/etc/tsm
DROP=/etc/systemd/system/tailscaled.service.d/99-tsm-proxy.conf
ENVFILE=/etc/tsm/tailscaled-proxy.env
DL=/etc/tsm/download-proxy
proxy_mode() {
    if [[ ! -f "$DROP" ]]; then printf '原始配置'
    elif grep -q '^UnsetEnvironment=' "$DROP"; then printf '直连'
    elif grep -q '^EnvironmentFile=' "$DROP"; then printf '代理'
    else printf '未知'; fi
}
download_mode() {
    local p=''
    [[ ! -f "$DL" ]] || IFS= read -r p < "$DL"
    case "$p" in http://*|https://*) printf '代理';; direct) printf '直连';; *) printf '继承环境';; esac
}
proxy_url() {
    local value port
    read -r -p '输入 HTTP/Mixed 代理地址（如 http://192.168.200.21:7890）：' value || return 1
    [[ "$value" =~ ^https?://([a-zA-Z0-9._-]+|\[[0-9a-fA-F:]+\]):([0-9]{1,5})$ ]] || { err '仅支持 http(s)://主机:端口，不支持认证、路径或 SOCKS 端口。'; return 1; }
    port=$((10#${BASH_REMATCH[2]}))
    ((port>=1 && port<=65535)) || { err '端口必须为 1–65535。'; return 1; }
    printf '%s\n' "$value"
}
save_private() {
    local dest="$1" tmp
    tmp=$(mktemp "$(dirname "$dest")/.tsm.XXXXXX") || return 1
    if cat > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$dest"; then return 0; fi
    rm -f "$tmp"; return 1
}
manager_curl() {
    local p=''
    [[ ! -f "$DL" ]] || IFS= read -r p < "$DL"
    case "$p" in
        http://*|https://*) curl --proxy "$p" --noproxy '' "$@";;
        direct) curl --proxy '' --noproxy '*' "$@";;
        *) curl "$@";;
    esac
}
probe_url() {
    local mode="$1" url="$2" proxy="$3" code
    local -a args=()
    if [[ "$mode" == proxy ]]; then args=(--proxy "$proxy" --noproxy ''); else args=(--proxy '' --noproxy '*'); fi
    code=$(curl "${args[@]}" -sS -o /dev/null -w '%{http_code}' --connect-timeout 6 --max-time 12 "$url") || { warn "$url 连接失败"; return 1; }
    if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then ok "$url  HTTP $code"; return 0; fi
    warn "$url  HTTP $code（未通过）"; return 1
}
proxy_process() {
    local pid
    pid=$(systemctl show -p MainPID --value "$UNIT" 2>/dev/null)
    [[ "$pid" =~ ^[1-9][0-9]*$ && -r "/proc/$pid/environ" ]] || { warn '无法读取运行中的 tailscaled 环境。'; return 1; }
    if tr '\0' '\n' < "/proc/$pid/environ" | grep -Eq '^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|http_proxy|https_proxy|all_proxy)=.+'; then
        info '实际运行环境：存在显式代理变量'
    else info '实际运行环境：未发现显式代理变量'; fi
}
proxy_restore() {
    local backup="$1" rc=0
    rm -f "$DROP" "$ENVFILE" || rc=1
    if [[ -f "$backup/drop" ]]; then cp -p "$backup/drop" "$DROP" || rc=1; fi
    if [[ -f "$backup/env" ]]; then cp -p "$backup/env" "$ENVFILE" || rc=1; fi
    systemctl daemon-reload && systemctl restart "$UNIT" || rc=1
    return "$rc"
}
apply_service_proxy() {
    local mode="$1" proxy="${2:-}" backup rc=0
    systemd_ready || return
    systemctl is-active --quiet "$UNIT" || { err '请先启动 tailscaled，再修改代理。'; return; }
    danger '需重启 tailscaled 才能生效，确认修改？' || return
    mkdir -p "$PD" "$(dirname "$DROP")" || return
    backup=$(mktemp -d "$PD/rollback.XXXXXX") || return
    if [[ -f "$DROP" ]]; then cp -p "$DROP" "$backup/drop" || { rm -rf "$backup"; return; }; fi
    if [[ -f "$ENVFILE" ]]; then cp -p "$ENVFILE" "$backup/env" || { rm -rf "$backup"; return; }; fi
    case "$mode" in
        proxy)
            printf 'HTTP_PROXY=%s\nHTTPS_PROXY=%s\nhttp_proxy=%s\nhttps_proxy=%s\nALL_PROXY=\nall_proxy=\nNO_PROXY=localhost,127.0.0.1,::1\nno_proxy=localhost,127.0.0.1,::1\n' "$proxy" "$proxy" "$proxy" "$proxy" | save_private "$ENVFILE" || rc=1
            if ((rc==0)); then printf '[Service]\nEnvironmentFile=%s\n' "$ENVFILE" | save_private "$DROP" || rc=1; fi;;
        direct)
            printf '[Service]\nUnsetEnvironment=HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy\n' | save_private "$DROP" || rc=1
            if ((rc==0)); then rm -f "$ENVFILE" || rc=1; fi;;
        inherit) rm -f "$DROP" "$ENVFILE" || rc=1;;
        *) rc=1;;
    esac
    if ((rc==0)) && systemctl daemon-reload && systemctl restart "$UNIT" && systemctl is-active --quiet "$UNIT"; then
        rm -rf "$backup"
        ok '服务已重启，代理配置已应用。'
        proxy_process
        warn '服务运行不代表控制面已连通，请使用网络检测和节点直连检测进一步确认。'
        if [[ "$mode" == proxy ]]; then warn '其他 systemd 配置可能覆盖代理变量。'; fi
    else
        err '应用失败，尝试恢复原配置。'
        if proxy_restore "$backup"; then rm -rf "$backup"; ok '原配置已恢复。'; else err "恢复失败，备份保留在 $backup，请通过独立管理通道检查。"; fi
    fi
}
proxy_menu() {
    local n p
    headpage '代理 / 直连管理'
    printf '  服务模式：%s\n  下载模式：%s\n' "$(proxy_mode)" "$(download_mode)"
    if [[ -f "$ENVFILE" ]]; then grep '^HTTPS_PROXY=' "$ENVFILE" | sed 's/^HTTPS_PROXY=/  服务代理：/'; fi
    if [[ -f "$DL" && $(download_mode) == '代理' ]]; then printf '  下载代理：'; cat "$DL"; fi
    if has systemctl && [[ -d /run/systemd/system ]]; then proxy_process || true; fi
    printf '\n'
    opt 1 '设置 Tailscale 服务代理'
    opt 2 'Tailscale 服务切换为直连'
    opt 3 '恢复 Tailscale 原始代理配置'
    opt 4 '测试直连（控制服务器 / GitHub）'
    opt 5 '测试指定代理（控制服务器 / GitHub）'
    opt 6 '设置管理脚本下载代理'
    opt 7 '管理脚本下载切换为直连'
    opt 8 '管理脚本下载恢复继承环境'
    opt 0 '返回'
    read -r -p '请选择：' n || return
    case "$n" in
        1|5|6)
            has curl || { err '缺少 curl。'; return; }
            p=$(proxy_url) || return
            case "$n" in
                1) if ! probe_url proxy https://controlplane.tailscale.com/derpmap/default "$p"; then warn '官方控制服务器测试失败；自定义控制服务器场景可能不同。'; ask '仍要应用代理？' || return; fi
                   apply_service_proxy proxy "$p";;
                5) probe_url proxy https://controlplane.tailscale.com/derpmap/default "$p"; probe_url proxy https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/tsm.sh "$p";;
                6) probe_url proxy https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/tsm.sh "$p" || { ask '测试失败，仍要保存？' || return; }
                   mkdir -p "$PD" && printf '%s\n' "$p" | save_private "$DL" && ok '已保存下载代理。';;
            esac;;
        2) apply_service_proxy direct;;
        3) apply_service_proxy inherit;;
        4) has curl || { err '缺少 curl。'; return; }
           probe_url direct https://controlplane.tailscale.com/derpmap/default ''; probe_url direct https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/tsm.sh '';;
        7) mkdir -p "$PD" && printf 'direct\n' | save_private "$DL" && ok '下载已切换为直连。';;
        8) rm -f "$DL" && ok '下载已恢复继承当前环境。';;
    esac
    info '服务代理仅用于支持代理的 HTTP(S) 连接；UDP 打洞仍由 Tailscale 自己处理。'
    info '下载代理仅用于脚本的 curl 下载，不会自动代理 APT 或 tailscale update。'
    info '直连指不使用显式应用层代理；透明网关仍可能转发流量。'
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
    printf '  服务代理：%s    下载代理：%s\n' "$(proxy_mode)" "$(download_mode)"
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
        if manager_curl -fsSL --connect-timeout 15 --max-time 120 https://tailscale.com/install.sh -o "$tmp"; then run bash "$tmp"; else err '下载安装脚本失败。'; fi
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
    tailscale status --json | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit("无法读取节点列表")
for p in sorted((d.get("Peer") or {}).values(),key=lambda x:x.get("HostName","")):
    ips=p.get("TailscaleIPs") or []
    ip=next((i for i in ips if ":" not in i),ips[0] if ips else "")
    if ip: print(ip+"\t"+(p.get("HostName") or ip))
'
}
ping_menu() {
    ts_ready || return
    tailscale status
    printf '\n'; opt 1 '检测指定节点（尝试 P2P 直连）'; opt 2 '逐个检测全部其他节点'; opt 0 '返回'
    read -r -p '请选择：' n || return
    local target peers ip name
    case "$n" in
        1) read -r -p '输入节点名称或 Tailscale IP：' target || return
           [[ -n "$target" && "$target" != -* && "$target" != *[[:space:]]* ]] || { err '目标无效'; return; }
           run timeout 30 tailscale ping --c=5 --timeout=3s --until-direct=true "$target";;
        2) has python3 || { err '批量检测需要 python3。'; return; }
           peers=$(peer_list) || return
           [[ -n "$peers" ]] || { warn '没有可检测的其他节点。'; return; }
           while IFS=$'\t' read -r ip name; do
               [[ -n "$ip" ]] || continue
               headpage "$name ($ip)"
               timeout 25 tailscale ping --c=5 --timeout=3s --until-direct=true "$ip" || warn '未获得正常结果，请查看上方输出。'
           done <<< "$peers";;
    esac
    printf '\n'; info 'via IP:端口 = 直连（可能是局域网 IP）；via DERP = 中继；peer-relay = 节点中继。'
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
    if manager_curl -fsSL --connect-timeout 10 --max-time 60 "$URL" -o "$tmp" && grep -q '^# Tailscale Manager (tsm)' "$tmp" && bash -n "$tmp" && install_self "$tmp"; then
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
    opt 05 '节点直连检测（单个 / 全部）'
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
    opt 15 '代理 / 直连管理'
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
        14) if ask '确认只删除管理脚本（保留 Tailscale 及代理配置）？'; then rm -f "$DEST" && ok '已卸载管理脚本'; exit 0; fi;;
        15) proxy_menu;;
        00|0) exit 0;;
        *) warn '无效选项。';;
    esac
    pause
done
