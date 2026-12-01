#!/usr/bin/env bash
# dc 1.1.4 - LT Docker LXC public reply routing manager
# Installation only installs this menu; it does not change network rules.
set -u
umask 022

SELF=/usr/local/bin/dc
V1=/usr/local/sbin/npm-reply-route
V2=/usr/local/sbin/public-reply-v2
U1=npm-reply-route.service
U2=public-reply-v2.service
TIMER=public-reply-v2-rollback.timer
UNITDIR=/etc/systemd/system
OLD_BACKUP=/var/backups/dc/v1
VERSION=1.1.4

die(){ printf '错误：%s\n' "$*" >&2; exit 1; }
err(){ printf '错误：%s\n' "$*" >&2; return 1; }
[[ $EUID -eq 0 ]] || die '请使用 root 运行'
command -v systemctl >/dev/null || die '需要 systemd 环境'
command -v ip >/dev/null || die '缺少 iproute2'

install_menu(){
    local src tmp
    src=$(readlink -f -- "$0") || return 1
    [[ $src == "$SELF" ]] && return 0
    bash -n "$src" || return 1
    if [[ -e $SELF && ! -f $SELF ]]; then
        err "$SELF 不是普通文件"; return 1
    fi
    if [[ -e $SELF ]] && ! grep -qF '# dc 1.0.0 - LT Docker LXC public reply routing manager' "$SELF" &&
       ! grep -qE '^# dc [0-9.]+ - LT Docker LXC public reply routing manager$' "$SELF"; then
        err "$SELF 已被其他程序使用，拒绝覆盖"; return 1
    fi
    tmp=$(mktemp /usr/local/bin/.dc.XXXXXX) || return 1
    if ! install -m 0755 "$src" "$tmp" || ! mv -fT "$tmp" "$SELF"; then
        rm -f "$tmp"; return 1
    fi
    echo "管理菜单已安装：$SELF（输入 dc 即可进入）"
}

have(){
    [[ -x "$1" && -f "$UNITDIR/$2" ]]
}
running(){ systemctl is-active --quiet "$1"; }
enabled(){ systemctl is-enabled --quiet "$1"; }
confirm(){
    local answer
    read -r -p "$1 [y/N]：" answer || return 1
    [[ $answer == y || $answer == Y || $answer == yes || $answer == YES ]]
}
pause(){ read -r -p '按回车返回菜单...' _ || true; }
check_v2(){
    running "$U2" &&
    ip -4 rule show | grep -Eq '^9996:.*fwmark 0x40000000/0x40000000.*lookup main' &&
    ip -4 rule show | grep -Eq '^9997:.*fwmark 0x40000000/0x40000000.*lookup 101' &&
    ip -4 route show table 101 2>/dev/null | grep -qF 'default via 192.168.100.1 dev eth0' &&
    nft list table ip lt_public_reply_v2 >/dev/null 2>&1
}
check_v1(){
    running "$U1" &&
    ip -4 rule show | grep -Eq '^10000:.*from 192\.168\.100\.11(/32)? .*ipproto tcp sport 443 lookup 100' &&
    ip -4 route show table 100 2>/dev/null | grep -qF 'default via 192.168.100.1 dev eth0'
}
state_line(){
    local label=$1 path=$2 unit=$3 run='未运行' boot='关' inst='未安装'
    if have "$path" "$unit"; then
        inst='已安装'
        running "$unit" && run='运行中'
        enabled "$unit" && boot='开'
    elif [[ -e $path || -e $UNITDIR/$unit ]]; then
        inst='安装不完整'
    fi
    printf ' %s  %s · %s · 开机自启%s\n' "$label" "$inst" "$run" "$boot"
}
header(){
    [[ -t 1 && -n $TERM ]] && clear 2>/dev/null || true
    printf '%b\n' "\033[1;36m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"
    printf '%b\n' "   \033[1;36mDC · Docker 公网连接回程路由管理\033[0m  v$VERSION"
    printf '%b\n' "\033[1;36m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"
    printf 'DC 管理脚本：%s\n' "$SELF"
    state_line 'V2 通用回程' "$V2" "$U2"
    printf '   脚本位置：%s\n' "$V2"
    state_line 'V1 端口回程' "$V1" "$U1"
    printf '   脚本位置：%s\n' "$V1"
    printf '默认网关：%s\n' "$(ip -4 route show default | awk 'NR==1{print $3}')"
    if running "$TIMER"; then echo 'V2 限时试运行：自动回滚待执行'; fi
    printf '%b\n' "\033[90m────────────────────────────────────────────────\033[0m"
}
start_v2(){
    have "$V2" "$U2" || { err 'V2 尚未安装或安装不完整'; return 1; }
    systemctl start "$U2" || return 1
    if ! check_v2; then err 'V2 规则检查失败，请查看详细状态'; return 1; fi
    if running "$TIMER"; then
        echo '当前仍为限时试运行；需要保留请确认试运行或开启自启。'
    fi
    echo 'V2 已启动；V1 及原有自启设置未修改。'
}
stop_v2(){
    have "$V2" "$U2" || { err 'V2 未安装'; return 1; }
    if ! check_v1; then
        echo '警告：V1 未验证为运行状态，停止 V2 后公网服务可能无法访问。'
    fi
    confirm '确认停止 V2（保留原有开机自启设置）？' || return 0
    systemctl stop "$TIMER" 2>/dev/null || true
    systemctl stop "$U2" || return 1
    echo 'V2 已停止。'
    enabled "$U2" && echo '注意：V2 开机自启仍开启，重启后会重新运行。'
    return 0
}
autostart_v2(){
    local choice
    have "$V2" "$U2" || { err 'V2 未安装'; return 1; }
    echo '1. 开启 V2 开机自启（同时启动并确认 V2）'
    echo '2. 关闭 V2 开机自启（不停止当前运行）'
    echo '0. 返回'
    read -r -p '请选择：' choice || return 1
    case "$choice" in
        1) start_v2 && "$V2" commit && echo 'V2 开机自启已开启。';;
        2) systemctl disable "$U2" && echo 'V2 开机自启已关闭，当前运行状态不变。';;
        0) return 0;;
        *) err '无效选项';;
    esac
}
trial_v2(){
    have "$V2" "$U2" || { err 'V2 未安装'; return 1; }
    if ! check_v1; then
        echo '注意：V1 未运行，试运行自动回滚后可能没有公网回程保护。'
        confirm '是否继续？' || return 0
    fi
    "$V2" trial
}
commit_v2(){
    check_v2 || { err 'V2 未运行或规则不完整'; return 1; }
    confirm '确认公网、内网及 Docker 服务均正常并取消自动回滚？' || return 0
    "$V2" commit
}
takeover(){
    have "$V2" "$U2" || { err 'V2 未安装'; return 1; }
    start_v2 || return 1
    echo '请实际验证 V2 公网服务、内网、Docker 网络均正常。'
    echo 'V1 同时运行时，单凭 NPM 443 正常不能证明 V2 已接管。'
    confirm '确认由 V2 接管并停用 V1（保留 V1 文件）？' || return 0
    "$V2" commit || return 1
    check_v2 || { err 'V2 检查失败，保留 V1'; return 1; }
    if have "$V1" "$U1"; then
        systemctl disable --now "$U1" || return 1
        "$V1" stop || return 1
    elif [[ -e $V1 || -e $UNITDIR/$U1 ]]; then
        err 'V1 安装不完整，无法安全停用'; return 1
    fi
    check_v2 || { err '接管后检查失败，请执行恢复 V1'; return 1; }
    echo 'V2 已接管；V1 已停用或未安装。请再次实际验证服务。'
}
restore_files_v1(){
    have "$V1" "$U1" && return 0
    [[ ! -e $V1 && ! -e $UNITDIR/$U1 ]] ||
        { err 'V1 安装不完整，请先清除旧文件'; return 1; }
    local tmp
    tmp=$(mktemp -d) || return 1
    cat > "$tmp/npm-reply-route" <<'V1_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
LOCAL_IP=192.168.100.11
LAN=192.168.100.0/24
GW=192.168.100.1
DEFAULT=192.168.100.21
DEV=eth0
TABLE=100
NETS=(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 198.18.0.0/15)
TEST_IP=144.34.237.186
stop_route(){
    ip -4 rule del priority 10000 from "$LOCAL_IP/32" ipproto tcp sport 443 lookup "$TABLE" 2>/dev/null || true
    local i
    for i in 4 3 2 1 0; do
        ip -4 rule del priority "$((9988+i))" to "${NETS[i]}" lookup main 2>/dev/null || true
    done
    ip -4 route del default via "$GW" dev "$DEV" table "$TABLE" 2>/dev/null || true
    ip -4 route del "$LAN" dev "$DEV" scope link src "$LOCAL_IP" table "$TABLE" 2>/dev/null || true
}
start_route(){
    local i rules routes
    ip -4 -o addr show dev "$DEV" | grep -Fq "inet $LOCAL_IP/" || { echo '本机 IP 不符'; return 1; }
    ip -4 route show default | grep -Fq "via $DEFAULT dev $DEV" || { echo '默认网关不符'; return 1; }
    rules=$(ip -4 rule show)
    routes=$(ip -4 route show table "$TABLE" 2>/dev/null || true)
    if grep -Eq '^(9988|9989|9990|9991|9992|10000):' <<< "$rules" || [[ -n $routes ]]; then
        if [[ $(grep -Ec '^(9988|9989|9990|9991|9992|10000):' <<< "$rules") == 6 ]] &&
           grep -Eq '^10000:.*from 192\.168\.100\.11(/32)? .*ipproto tcp sport 443 lookup 100$' <<< "$rules" &&
           grep -Fxq "default via $GW dev $DEV" <<< "$routes" &&
           grep -Fxq "$LAN dev $DEV scope link src $LOCAL_IP" <<< "$routes"; then
            for i in 0 1 2 3 4; do
                grep -Fq "$((9988+i)):" <<< "$rules" &&
                grep -Fq "to ${NETS[i]} lookup main" <<< "$rules" || return 1
            done
            echo 'V1 已运行'; return 0
        fi
        echo 'V1 路由表或优先级存在冲突，未修改'; return 1
    fi
    trap 'stop_route' ERR
    ip -4 route add "$LAN" dev "$DEV" scope link src "$LOCAL_IP" table "$TABLE"
    ip -4 route add default via "$GW" dev "$DEV" table "$TABLE"
    for i in 0 1 2 3 4; do
        ip -4 rule add priority "$((9988+i))" to "${NETS[i]}" lookup main
    done
    ip -4 rule add priority 10000 from "$LOCAL_IP/32" ipproto tcp sport 443 lookup "$TABLE"
    if ! ip -4 route get "$TEST_IP" from "$LOCAL_IP" ipproto tcp sport 443 | grep -Fq "via $GW dev $DEV table $TABLE" ||
       ! ip -4 route get "$TEST_IP" from "$LOCAL_IP" | grep -Fq "via $DEFAULT dev $DEV"; then
        stop_route; trap - ERR; echo 'V1 路由验证失败，已回滚'; return 1
    fi
    trap - ERR
    echo 'V1 已启动'
}
case "${1:-}" in
    start) start_route;;
    stop) stop_route;;
    status) ip -4 rule show; ip -4 route show table "$TABLE";;
    remove)
        systemctl disable --now npm-reply-route.service 2>/dev/null || true
        stop_route
        rm -f /etc/systemd/system/npm-reply-route.service /usr/local/sbin/npm-reply-route
        systemctl daemon-reload
        ;;
    *) echo '用法：npm-reply-route {start|stop|status|remove}'; exit 1;;
esac
V1_SCRIPT
    cat > "$tmp/$U1" <<'V1_UNIT'
[Unit]
Description=NPM Precise Return Route
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/npm-reply-route start
ExecStop=/usr/local/sbin/npm-reply-route stop

[Install]
WantedBy=multi-user.target
V1_UNIT
    if ! bash -n "$tmp/npm-reply-route" ||
       ! install -m 0755 "$tmp/npm-reply-route" "$V1"; then
        rm -rf -- "$tmp"; return 1
    fi
    if ! install -m 0644 "$tmp/$U1" "$UNITDIR/$U1"; then
        rm -f "$V1"; rm -rf -- "$tmp"; return 1
    fi
    rm -rf -- "$tmp"
    systemctl daemon-reload
}
restore_v1(){
    confirm '确认安装/恢复 V1、开启自启并停用 V2？（V1 仅保护 NPM 443）' || return 0
    restore_files_v1 || return 1
    # V1 must be working before V2 is stopped.
    systemctl start "$U1" || return 1
    # V1 may have been manually stopped while its oneshot unit stayed active.
    if ! check_v1; then "$V1" start || return 1; fi
    check_v1 || { err 'V1 路由检查失败，保留 V2'; return 1; }
    systemctl enable "$U1" || return 1
    if have "$V2" "$U2"; then
        "$V2" stop || return 1
    elif [[ -e $V2 || -e $UNITDIR/$U2 ]]; then
        err 'V2 安装不完整，未自动停用'; return 1
    fi
    check_v1 || { err '恢复后 V1 检查失败'; return 1; }
    echo '已恢复 V1，V2 已停用或未安装。V2 文件保留。'
}
clear_v1(){
    check_v2 || { err 'V2 未通过运行检查，禁止清除 V1'; return 1; }
    enabled "$U2" || { err '请先开启 V2 自启'; return 1; }
    if running "$TIMER"; then err '请先确认 V2 试运行'; return 1; fi
    confirm '彻底清除 V1 程序、规则、服务及旧备份？（以后可直接重装）' || return 0
    if have "$V1" "$U1"; then
        systemctl disable --now "$U1" || return 1
        "$V1" remove || return 1
    elif [[ -e $V1 || -e $UNITDIR/$U1 ]]; then
        err 'V1 安装不完整，请先检查残留文件'; return 1
    fi
    if ip -4 rule show | grep -Eq '^(9988|9989|9990|9991|9992|10000):' ||
       [[ -n $(ip -4 route show table 100 2>/dev/null || true) ]]; then
        err '发现旧规则或路由残留，未自动删除未知配置'; return 1
    fi
    [[ ! -e $V1 && ! -e $UNITDIR/$U1 ]] || { err 'V1 文件仍存在'; return 1; }
    rm -f -- "$OLD_BACKUP/npm-reply-route" "$OLD_BACKUP/$U1" || return 1
    rmdir "$OLD_BACKUP" /var/backups/dc 2>/dev/null || true
    echo 'V1 已彻底清除，可通过菜单重新安装。'
}
clear_v2(){
    have "$V2" "$U2" || { err 'V2 未安装或安装不完整，请先检查状态'; return 1; }
    if ! check_v1; then
        echo '警告：V1 未运行，清除 V2 后公网映射服务可能无法访问。'
        echo '如需保留 NPM 公网访问，可先使用菜单 07 恢复 V1。'
    else
        echo 'V1 已运行，但仅保护 NPM HTTPS 端口，其他公网服务仍可能受影响。'
    fi
    echo '将删除 V2 程序、服务、自启、回滚定时器及其专用路由规则。'
    echo '保留 DC、V1、Docker 网络和当前默认网关。'
    confirm '确认彻底清除 V2（不备份）？' || return 0
    systemctl stop "$TIMER" 2>/dev/null || true
    systemctl stop public-reply-v2-rollback.service 2>/dev/null || true
    "$V2" remove || { err 'V2 卸载失败，请检查状态'; return 1; }
    systemctl reset-failed "$U2" 2>/dev/null || true
    if [[ -e $V2 || -e $UNITDIR/$U2 || -e /run/public-reply-v2 ]] ||
       running "$U2" || enabled "$U2" || running "$TIMER" ||
       ip -4 rule show | grep -Eq '^(9996|9997):' ||
       [[ -n $(ip -4 route show table 101 2>/dev/null || true) ]]; then
        err '检测到 V2 文件或路由残留，请查看详细状态；不自动清除未知配置'
        return 1
    fi
    if ! command -v nft >/dev/null || ! nft list tables >/dev/null 2>&1; then
        err '无法验证 nftables 清理结果，请手动检查'; return 1
    fi
    if nft list table ip lt_public_reply_v2 >/dev/null 2>&1; then
        err 'V2 专用 nftables 表仍存在，请检查；不自动清除未知配置'; return 1
    fi
    echo 'V2 已彻底清除，DC 和 V1 保留，默认网关不变。'
    echo '如需再次使用 V2，请使用原 V2 安装脚本重新安装。'
}

detail(){
    echo '========== 程序与服务文件位置 =========='
    printf 'DC 管理脚本：%s\nV2 管理脚本：%s\nV2 服务文件：%s/%s\nV1 管理脚本：%s\nV1 服务文件：%s/%s\n' "$SELF" "$V2" "$UNITDIR" "$U2" "$V1" "$UNITDIR" "$U1"
    echo '========== IPv4 策略路由 =========='
    ip -4 rule show
    echo '========== V1 路由表 100 =========='
    ip -4 route show table 100 2>/dev/null || true
    echo '========== V2 路由表 101 =========='
    ip -4 route show table 101 2>/dev/null || true
    if have "$V2" "$U2"; then
        echo '========== V2 连接标记 / 定时器 =========='
        "$V2" status || true
    fi
    if check_v2; then echo 'V2 路由及 nftables 对象：检查通过'; else echo 'V2 路由及 nftables 对象：未通过运行检查'; fi
    if check_v1; then echo 'V1 路由对象：检查通过'; else echo 'V1 路由对象：未通过运行检查'; fi
}
logs(){
    journalctl -u "$U2" -u "$U1" -n 50 --no-pager
}
menu(){
    local choice
    while true; do
        header
        printf '%b\n' '\033[1;36m V2 · 通用公网连接回程路由\033[0m'
        echo '  01. 启动 V2 公网回程路由'
        echo '  02. 停止 V2 公网回程路由（保留自启设置）'
        echo '  03. 设置 V2 开机自动启动'
        echo '  04. V2 限时试运行（5 分钟自动回滚）'
        echo '  05. 确认 V2 试运行并开启自启'
        echo '  06. V2 完全接管公网回程（停用 V1）'
        echo '  12. 一键彻底清除 V2 程序及路由规则（不备份）'
        printf '%b\n' '\033[1;36m V1 · NPM HTTPS 端口回程路由（备用方案）\033[0m'
        echo '  07. 一键安装或恢复 V1（停用 V2）'
        echo '  08. 彻底清除 V1 程序及路由规则（不备份）'
        printf '%b\n' '\033[1;36m 系统维护与诊断\033[0m'
        echo '  09. 查看策略路由及连接标记状态'
        echo '  10. 查看 V1 / V2 最近运行日志'
        echo '  11. 卸载 DC 管理工具（保留路由服务）'
        echo '  00. 退出管理菜单'
        printf '%b\n' '\033[90m────────────────────────────────────────────────\033[0m'
        read -r -p '请输入选项：' choice || break
        case "$choice" in
            1|01) start_v2;;
            2|02) stop_v2;;
            3|03) autostart_v2;;
            4|04) trial_v2;;
            5|05) commit_v2;;
            6|06) takeover;;
            7|07) restore_v1;;
            8|08) clear_v1;;
            9|09) detail;;
            10) logs;;
            12) clear_v2;;
            11) if confirm '确认仅卸载 dc 菜单？'; then
                    rm -f "$SELF" && echo 'dc 菜单已卸载，V1/V2 不受影响。'
                    return
                fi;;
            0|00) return;;
            *) echo '无效选项';;
        esac
        pause
    done
}
case "$#:$*" in
    0:) install_menu || die '安装失败'; menu;;
    1:install|1:--install) install_menu || die '安装失败';;
    1:status|1:--status) detail;;
    *) echo '用法：dc [install|status]'; exit 1;;
esac
