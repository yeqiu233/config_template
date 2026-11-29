#!/usr/bin/env bash
# Joplin Manager v1.1.0 - Debian/Ubuntu, single-node disaster recovery
set -Eeuo pipefail
umask 077
ROOT=/opt/joplin
STATE=$ROOT/config
LEGACY_STATE=/etc/joplin-manager
BACK=$ROOT/backup
KEYDIR=$ROOT/key
LEGACY_BACK=/var/backups/joplin
LEGACY_KEY=$LEGACY_STATE/identity.txt
SELF=/usr/local/bin/jp
KEY=$KEYDIR/identity.txt
REMOTE=$STATE/remote
RC=$STATE/rclone.conf
FROZEN=$STATE/frozen
TIMER_STATE=$STATE/timer.conf
HA=$STATE/ha
HA_ROLE=$HA/role
HA_OVERRIDE=$HA/compose.yaml
PGDATA=$ROOT/data/postgres
UNIT_DIR=$STATE/systemd
UNIT_LINK_DIR=/etc/systemd/system
TMP=
TEST_CONTAINER=
RESTORE_STAGE=
VERSION=1.1.0
die(){ echo "[错误] $*" >&2; exit 1; }
say(){ echo "[提示] $*"; }
cleanup(){
  if [[ -n "$TEST_CONTAINER" ]]; then docker rm -f -v "$TEST_CONTAINER" >/dev/null 2>&1 || true; fi
  if [[ -n "$TMP" ]]; then rm -rf -- "$TMP"; fi
  if [[ -n "$RESTORE_STAGE" ]]; then rm -rf -- "$RESTORE_STAGE"; fi
}
trap cleanup EXIT
trap 'echo "[错误] 操作失败（行 $LINENO），请检查日志；不会自动删除已有数据库。" >&2' ERR
[[ $EUID -eq 0 ]] || die "请使用 root 或 sudo"
[[ ! -L "$ROOT" && ! -L "$STATE" ]] || die "拒绝使用符号链接配置目录"
mkdir -p "$STATE"
chmod 700 "$ROOT" "$STATE"
ask(){ read -r -p "$1" REPLY; }
confirm(){
  printf '\n  %s\n  1  确认继续\n  0  取消操作（默认）\n' "$1"
  ask "请选择 [1/0]："
  [[ "$REPLY" == 1 || "$REPLY" == YES || "$REPLY" == 确认 ]] || die "已取消"
}
dc(){
  local -a files=(-f "$ROOT/compose.yaml")
  if [[ -e "$HA_OVERRIDE" ]]; then
    [[ -f "$HA_OVERRIDE" && ! -L "$HA_OVERRIDE" ]] || die "双机配置异常"
    files+=(-f "$HA_OVERRIDE")
  fi
  env -u APP_IMAGE -u PG_IMAGE -u APP_BASE_URL -u BIND_IP -u HOST_PORT -u POSTGRES_PASSWORD -u DEFAULT_ADMIN_PASSWORD docker compose --project-name joplin-managed --project-directory "$ROOT" --env-file "$ROOT/.env" "${files[@]}" "$@"
}
val(){ sed -n "s/^$1=//p" "$ROOT/.env"; }
need(){ [[ -f "$ROOT/.env" && -f "$ROOT/compose.yaml" ]] || die "尚未安装或恢复"; }
prepare_dirs(){
  [[ ! -L "$ROOT" && ! -L "$BACK" && ! -L "$KEYDIR" && ! -L "$STATE" ]] || die "拒绝使用符号链接目录"
  mkdir -p "$BACK" "$STATE"
  chmod 700 "$ROOT" "$BACK" "$STATE"
  if [[ -d "$KEYDIR" ]]; then chmod 700 "$KEYDIR"; fi
}
fresh_target(){
  [[ ! -e "$FROZEN" && ! -L "$ROOT" ]] || die "已有冻结标记或非标准目录；拒绝覆盖"
  if [[ -e "$ROOT" ]]; then
    [[ -d "$ROOT" ]] || die "部署路径不是目录"
    [[ -z $(find "$ROOT" -mindepth 1 -maxdepth 1 ! -name key ! -name backup ! -name config -print -quit) ]] || die "已有部署数据；只允许预先存在 key、backup、config 目录"
    for d in "$BACK" "$KEYDIR" "$STATE"; do
      [[ ! -L "$d" && ( ! -e "$d" || -d "$d" ) ]] || die "非法目录：$d"
    done
  fi
}
fresh_containers(){
  local ids n
  if docker network inspect joplin-network >/dev/null 2>&1; then die "网络名称已占用：joplin-network；请确认旧环境，不自动删除网络"; fi
  ids=$(docker ps -aq --filter label=com.docker.compose.project=joplin-managed)
  [[ -z "$ids" ]] || die "存在旧 Joplin Compose 容器；拒绝复用"
  for n in joplin-server PostgreSQL16; do
    if docker container inspect "$n" >/dev/null 2>&1; then die "容器名称已占用：$n"; fi
  done
}
# Migrate legacy persistent files without overwriting conflicting destinations.
# All callers hold the new operation lock, and the old lock while migrating.
migrate_file(){
  local src=$1 dst=$2 tmp
  [[ ! -L "$src" && -f "$src" && ! -L "$dst" ]] || die "迁移文件异常：$src"
  if [[ -e "$dst" ]]; then
    [[ -f "$dst" ]] && cmp -s -- "$src" "$dst" || die "新旧文件内容不同，拒绝覆盖：$dst"
  else
    tmp=$(mktemp "$(dirname "$dst")/.migration.XXXXXXXX")
    if ! cp -- "$src" "$tmp" || ! cmp -s -- "$src" "$tmp"; then
      rm -f -- "$tmp"; die "迁移复制校验失败：$src"
    fi
    chmod 600 "$tmp"
    mv -- "$tmp" "$dst"
  fi
  chmod 600 "$dst"
  rm -- "$src"
}
copy_legacy(){
  local f target
  [[ ! -L "$LEGACY_STATE" && ! -L "$LEGACY_BACK" ]] || die "旧目录是符号链接，拒绝自动迁移"
  [[ ! -e "$LEGACY_STATE" || -d "$LEGACY_STATE" ]] || die "旧配置路径异常"
  [[ ! -e "$LEGACY_BACK" || -d "$LEGACY_BACK" ]] || die "旧备份路径异常"
  if [[ -d "$LEGACY_STATE" || -d "$LEGACY_BACK" ]]; then
    prepare_dirs
    # Check conflicts and reject unexpected non-regular entries before any move.
    local -a srcs=() dsts=()
    local i
    if [[ -d "$LEGACY_STATE" ]]; then
      while IFS= read -r -d '' f; do
        case "$(basename "$f")" in
          operation.lock) continue;;
          identity.txt) target=$KEY; mkdir -p "$KEYDIR"; chmod 700 "$KEYDIR";;
          *) target="$STATE/$(basename "$f")";;
        esac
        [[ ! -L "$f" && -f "$f" && ! -L "$target" ]] || die "旧配置含非普通文件，请先核查：$f"
        if [[ -e "$target" ]]; then
          [[ -f "$target" ]] && cmp -s -- "$f" "$target" || die "新旧配置冲突，未覆盖：$target"
        fi
        srcs+=("$f"); dsts+=("$target")
      done < <(find "$LEGACY_STATE" -mindepth 1 -maxdepth 1 -print0)
    fi
    if [[ -d "$LEGACY_BACK" ]]; then
      while IFS= read -r -d '' f; do
        target="$BACK/$(basename "$f")"
        [[ ! -L "$f" && -f "$f" && ! -L "$target" ]] || die "旧备份目录含非普通文件，请先核查：$f"
        if [[ -e "$target" ]]; then
          [[ -f "$target" ]] && cmp -s -- "$f" "$target" || die "新旧备份冲突，未覆盖：$target"
        fi
        srcs+=("$f"); dsts+=("$target")
      done < <(find "$LEGACY_BACK" -mindepth 1 -maxdepth 1 -print0)
    fi
    for ((i=0;i<${#srcs[@]};i++)); do
      migrate_file "${srcs[i]}" "${dsts[i]}"
    done
    if [[ -d "$LEGACY_BACK" ]]; then rmdir -- "$LEGACY_BACK" || die "旧备份目录未清空，已保留"; fi
    if [[ -d "$LEGACY_STATE" ]]; then
      # No old script or backup process holds the old lock at this point.
      rm -f -- "$LEGACY_STATE/operation.lock"
      rmdir -- "$LEGACY_STATE" || die "旧配置目录未清空，已保留"
    fi
    say "旧配置、私钥及备份已迁入 $ROOT"
  fi
}
temp(){ prepare_dirs; TMP=$(mktemp -d "$BACK/.work.XXXXXXXX"); }
setup(){
  . /etc/os-release
  [[ "$ID" == debian || "$ID" == ubuntu ]] || die "仅支持 Debian/Ubuntu"
  command -v docker >/dev/null 2>&1 || die "未安装 Docker，请自行安装后重试"
  docker compose version >/dev/null 2>&1 || die "未安装 Docker Compose V2，请自行安装后重试"
  docker info >/dev/null 2>&1 || die "Docker 服务不可用，请自行启动并检查权限或连接"
  say "Docker 和 Compose V2 检查通过，不安装、不升级、不重启 Docker"
  local -a missing=()
  local pkg
  for pkg in ca-certificates curl openssl rclone python3 util-linux; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -qx 'install ok installed'; then
      missing+=("$pkg")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
  fi
  docker compose version
}
compose_text(){
cat <<'YAML'
services:
  db:
    container_name: PostgreSQL16
    image: ${PG_IMAGE}
    restart: unless-stopped
    environment:
      POSTGRES_DB: joplin
      POSTGRES_USER: joplin
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      TZ: Asia/Shanghai
    volumes:
      - ./data/postgres:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h 127.0.0.1 -U joplin -d joplin"]
      interval: 5s
      timeout: 5s
      retries: 60
  app:
    container_name: joplin-server
    image: ${APP_IMAGE}
    restart: unless-stopped
    depends_on:
      db:
        condition: service_healthy
    ports:
      - "${BIND_IP}:${HOST_PORT}:22300"
    environment:
      APP_PORT: 22300
      APP_BASE_URL: ${APP_BASE_URL}
      DB_CLIENT: pg
      POSTGRES_HOST: db
      POSTGRES_PORT: 5432
      POSTGRES_DATABASE: joplin
      POSTGRES_USER: joplin
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      DEFAULT_ADMIN_PASSWORD: ${DEFAULT_ADMIN_PASSWORD}
      TRANSCRIBE_ENABLED: "0"
      TZ: Asia/Shanghai
networks:
  default:
    name: joplin-network
    driver: bridge
YAML
}
normalize_base_url(){
  local raw=$1
  # Accept a bare domain or domain:port, default to HTTPS for NPM.
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  raw="${raw%/}"
  [[ -n "$raw" ]] || die "域名不能为空"
  case "$raw" in
    http://*|https://*) ;;
    *://*) die "仅支持 HTTP 或 HTTPS";;
    *) raw="https://$raw";;
  esac
  if [[ ! "$raw" =~ ^https?://[A-Za-z0-9.-]+(:([0-9]{1,5}))?$ ]]; then
    die "请输入域名或域名:端口，不要包含路径、查询参数或空格"
  fi
  local port=${BASH_REMATCH[2]:-}
  if [[ -n "$port" ]] && (( 10#$port < 1 || 10#$port > 65535 )); then die "域名端口无效"; fi
  printf '%s\n' "$raw"
}
validate_env(){
python3 - "$1" <<'PY'
import sys,re,ipaddress,urllib.parse
from pathlib import Path
p=Path(sys.argv[1]); data={}
for line in p.read_text().splitlines():
    k,sep,v=line.partition("=")
    if not sep or k in data: raise SystemExit("Invalid env")
    data[k]=v
keys={"APP_IMAGE","PG_IMAGE","APP_BASE_URL","BIND_IP","HOST_PORT","POSTGRES_PASSWORD","DEFAULT_ADMIN_PASSWORD"}
if set(data)!=keys: raise SystemExit("Unexpected environment keys")
patterns={"APP_IMAGE":r"(?:docker\.io/)?joplin/server@sha256:[0-9a-f]{64}","PG_IMAGE":r"(?:(?:docker\.io/)?library/)?postgres@sha256:[0-9a-f]{64}","POSTGRES_PASSWORD":r"[0-9a-f]{48}","DEFAULT_ADMIN_PASSWORD":r"(?:admin|[0-9a-f]{48})","HOST_PORT":r"[0-9]{1,5}","APP_BASE_URL":r"https?://[A-Za-z0-9.-]+(?::[0-9]{1,5})?"}
for k,p in patterns.items():
    if not re.fullmatch(p,data[k]): raise SystemExit("Invalid "+k)
ipaddress.IPv4Address(data["BIND_IP"])
if not 1<=int(data["HOST_PORT"])<=65535: raise SystemExit("Invalid port")
u=urllib.parse.urlsplit(data["APP_BASE_URL"])
if not u.hostname or (u.port is not None and not 1<=u.port<=65535): raise SystemExit("Invalid URL")
PY
}
compose_v103(){ compose_text | sed '/^networks:$/,$d'; }
compose_legacy(){ compose_v103 | sed '/^    container_name: PostgreSQL16$/d; /^    container_name: joplin-server$/d'; }
known_compose(){ cmp -s "$1" <(compose_text) || cmp -s "$1" <(compose_v103) || cmp -s "$1" <(compose_legacy); }
managed(){
  need
  validate_env "$ROOT/.env"
  known_compose "$ROOT/compose.yaml" || die "Compose 已被手工修改；本脚本不支持自定义存储或拓扑，请先自行完整备份"
}
pin(){
  docker pull "$1" >&2
  docker image inspect --format '{{index .RepoDigests 0}}' "$1"
}
waitdb(){
  local i
  for ((i=0;i<120;i++)); do
    if dc exec -T db pg_isready -h 127.0.0.1 -U joplin -d joplin >/dev/null 2>&1; then return; fi
    sleep 2
  done
  dc logs --tail=50 db >&2
  die "数据库启动超时"
}
health(){
  local base host scheme ip port i
  base=$(val APP_BASE_URL); host=${base#*://}; scheme=${base%%://*}
  ip=$(val BIND_IP); port=$(val HOST_PORT)
  [[ "$ip" != 0.0.0.0 ]] || ip=127.0.0.1
  for ((i=0;i<90;i++)); do
    if curl -fsS --max-time 4 -H "Host: $host" -H "X-Forwarded-Proto: $scheme" "http://$ip:$port/api/ping" >/dev/null 2>&1; then return; fi
    sleep 2
  done
  dc logs --tail=50 app >&2
  die "本地 Joplin /api/ping 未通过；检查 APP_BASE_URL 和日志"
}
# The real unit files and the desired schedule are portable under /opt/joplin.
# Only the systemd registration links are outside the deployment directory.
timer_write_state(){
  local schedule=$1 tmp
  tmp=$(mktemp "$STATE/.timer.XXXXXXXX")
  printf '%s\n' "$schedule" >"$tmp"
  chmod 600 "$tmp"
  mv -f -- "$tmp" "$TIMER_STATE"
}
timer_read_state(){
  [[ ! -L "$TIMER_STATE" && -f "$TIMER_STATE" ]] || die "自动备份配置文件异常"
  local value
  value=$(cat "$TIMER_STATE")
  case "$value" in hourly|daily|off) printf '%s\n' "$value";; *) die "自动备份配置无效";; esac
}
timer_check_units(){
  local f
  f="$UNIT_LINK_DIR/joplin-backup.service"
  if [[ -e "$f" || -L "$f" ]]; then
    if [[ -L "$f" ]]; then
      [[ "$(readlink -- "$f")" == "$UNIT_DIR/joplin-backup.service" ]] || die "定时服务链接指向未知位置，拒绝覆盖"
    else
      grep -Fxq "ExecStart=$SELF scheduled" "$f" || die "发现自定义定时服务，拒绝覆盖"
    fi
  fi
  f="$UNIT_LINK_DIR/joplin-backup.timer"
  if [[ -e "$f" || -L "$f" ]]; then
    if [[ -L "$f" ]]; then
      [[ "$(readlink -- "$f")" == "$UNIT_DIR/joplin-backup.timer" ]] || die "定时任务链接指向未知位置，拒绝覆盖"
    else
      grep -Eq '^OnCalendar=(hourly|daily)$' "$f" || die "发现自定义定时任务，拒绝覆盖"
    fi
  fi
}
timer_capture_legacy(){
  local f="$UNIT_LINK_DIR/joplin-backup.timer" schedule enabled
  [[ ! -e "$TIMER_STATE" && ! -L "$TIMER_STATE" ]] || return 0
  [[ -f "$f" ]] || return 0
  timer_check_units
  schedule=$(sed -n 's/^OnCalendar=//p' "$f")
  [[ "$schedule" == hourly || "$schedule" == daily ]] || die "旧定时周期不受支持"
  enabled=$(systemctl is-enabled joplin-backup.timer 2>/dev/null) || true
  if [[ "$enabled" == enabled || "$enabled" == enabled-runtime ]] || systemctl is-active --quiet joplin-backup.timer; then
    timer_write_state "$schedule"
  else
    timer_write_state off
  fi
}
timer_register(){
  local schedule=$1
  [[ "$schedule" == hourly || "$schedule" == daily ]] || die "定时周期无效"
  timer_check_units
  [[ ! -L "$UNIT_DIR" ]] || die "定时配置目录异常"
  mkdir -p "$UNIT_DIR"
  chmod 700 "$UNIT_DIR"
  [[ ! -L "$UNIT_DIR/joplin-backup.service" && ! -L "$UNIT_DIR/joplin-backup.timer" ]] || die "定时配置文件异常"
  if [[ -e "$UNIT_LINK_DIR/joplin-backup.timer" || -L "$UNIT_LINK_DIR/joplin-backup.timer" ]]; then
    systemctl disable --now joplin-backup.timer
  fi
  cat >"$UNIT_DIR/joplin-backup.service" <<'UNIT'
[Unit]
Description=Joplin 数据库备份
After=docker.service network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/jp scheduled
UNIT
  cat >"$UNIT_DIR/joplin-backup.timer" <<UNIT
[Unit]
Description=Joplin 自动备份
[Timer]
OnCalendar=$schedule
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  chmod 600 "$UNIT_DIR/joplin-backup.service" "$UNIT_DIR/joplin-backup.timer"
  ln -sfn -- "$UNIT_DIR/joplin-backup.service" "$UNIT_LINK_DIR/joplin-backup.service"
  ln -sfn -- "$UNIT_DIR/joplin-backup.timer" "$UNIT_LINK_DIR/joplin-backup.timer"
  systemctl daemon-reload
  systemctl enable --now joplin-backup.timer
}
timer(){
  local schedule=${1:-hourly}
  [[ "$schedule" == hourly || "$schedule" == daily ]] || die "仅支持每小时或每天（命令参数：hourly / daily）"
  timer_register "$schedule"
  timer_write_state "$schedule"
  say "自动备份配置已保存到 $TIMER_STATE"
}
timer_off(){
  timer_check_units
  if [[ -e "$UNIT_LINK_DIR/joplin-backup.timer" || -L "$UNIT_LINK_DIR/joplin-backup.timer" ]]; then
    systemctl disable --now joplin-backup.timer
  fi
  timer_write_state off
  say "自动备份已关闭"
}
timer_reconcile(){
  local desired f="$UNIT_LINK_DIR/joplin-backup.timer" svc="$UNIT_LINK_DIR/joplin-backup.service" actual schedule
  [[ -e "$TIMER_STATE" || -L "$TIMER_STATE" ]] || return 0
  desired=$(timer_read_state)
  [[ -f "$ROOT/.env" && -f "$ROOT/compose.yaml" ]] || return 0
  timer_check_units
  if [[ "$desired" == off ]]; then
    # Disabled legacy timers must also have their original files relocated.
    if [[ -f "$f" && ! -L "$f" ]]; then
      schedule=$(sed -n 's/^OnCalendar=//p' "$f")
      [[ "$schedule" == hourly || "$schedule" == daily ]] || die "旧定时周期不受支持"
      [[ ! -L "$UNIT_DIR" ]] || die "定时配置目录异常"
      mkdir -p "$UNIT_DIR"; chmod 700 "$UNIT_DIR"
      [[ ! -L "$UNIT_DIR/joplin-backup.timer" && ! -L "$UNIT_DIR/joplin-backup.service" ]] || die "定时配置文件异常"
      systemctl disable --now joplin-backup.timer
      install -m 600 "$f" "$UNIT_DIR/joplin-backup.timer"
      if [[ -f "$svc" && ! -L "$svc" ]]; then install -m 600 "$svc" "$UNIT_DIR/joplin-backup.service"; fi
      ln -sfn -- "$UNIT_DIR/joplin-backup.timer" "$f"
      if [[ -f "$UNIT_DIR/joplin-backup.service" ]]; then ln -sfn -- "$UNIT_DIR/joplin-backup.service" "$svc"; fi
      systemctl daemon-reload
      say "已迁移关闭状态的自动备份配置"
    elif systemctl is-active --quiet joplin-backup.timer; then
      systemctl disable --now joplin-backup.timer
    fi
    return 0
  fi
  [[ ! -e "$FROZEN" ]] || return 0
  actual=$(systemctl is-enabled joplin-backup.timer 2>/dev/null) || true
  if [[ ! -L "$f" || ! -L "$svc" || ! -f "$f" || ! -f "$svc" || "$(sed -n 's/^OnCalendar=//p' "$f" 2>/dev/null)" != "$desired" || "$actual" != enabled ]] || ! systemctl is-active --quiet joplin-backup.timer; then
    timer_register "$desired"
    say "已恢复自动备份计划（无需重启 Joplin 或数据库）"
  fi
}
install_app(){
  fresh_target
  setup
  fresh_containers
  if [[ -d "$BACK" && -n $(find "$BACK" -maxdepth 1 -type f \( -name 'joplin-*.tar.gz' -o -name 'joplin-*.tar.gz.age' \) -print -quit) ]]; then
    die "发现已有备份；请使用 jp restore 恢复，避免误初始化"
  fi
  local base ip port tag app pg
  ask "请输入访问域名（如 joplin.example.com，自动使用 HTTPS）: "
  base=$(normalize_base_url "$REPLY")
  say "外部访问地址：$base"
  ask "监听 IPv4 [0.0.0.0]（适配 NPM；也可填写宿主机内网IP）: "; ip=${REPLY:-0.0.0.0}
  [[ "$ip" != 0.0.0.0 ]] || confirm "全网卡监听可能直接暴露服务，请先配置防火墙"
  ask "宿主端口 [30001]: "; port=${REPLY:-30001}
  ask "Joplin 官方镜像标签 [latest]（仅首次拉取，之后锁定 digest）: "; tag=${REPLY:-latest}
  [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "无效标签"
  app=$(pin "joplin/server:$tag"); pg=$(pin postgres:16)
  temp
  cat >"$TMP/.env" <<ENV
APP_IMAGE=$app
PG_IMAGE=$pg
APP_BASE_URL=$base
BIND_IP=$ip
HOST_PORT=$port
POSTGRES_PASSWORD=$(openssl rand -hex 24)
DEFAULT_ADMIN_PASSWORD=admin
ENV
  validate_env "$TMP/.env"
  prepare_dirs
  install -m 600 "$TMP/.env" "$ROOT/.env"
  compose_text >"$ROOT/compose.yaml"
  dc config -q
  dc up -d db
  waitdb
  dc up -d app
  health
  say "安装完成。管理员 admin@localhost；初始密码 admin（仅首次；登录后立即修改并创建普通同步用户）"
  say "请立即配置 HTTPS、异地备份；普通备份包含敏感数据，请妥善保管。"
  rm -rf "$TMP"; TMP=
  backup
  timer hourly
}
rcl(){ rclone --config "$RC" "$@"; }
remote_value(){
  [[ -s "$REMOTE" ]] || die "尚未配置异地备份"
  local r
  r=$(cat "$REMOTE")
  [[ "$r" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*:.+ && "$r" != *$'\n'* ]] || die "无效远端路径"
  printf '%s' "${r%/}"
}
remote_config(){
  local action=1 url user pass repeat vendor folder
  if [[ "${1:-}" != --restore && -s "$REMOTE" ]]; then
    printf '\n  WebDAV 异地备份配置\n'
    printf '  当前备份位置：%s\n' "$(remote_value)"
    printf '  1  重新设置 WebDAV\n  2  测试现有连接\n  0  返回\n'
    ask '请选择 [1/2/0]：'
    action=$REPLY
    case "$action" in
      1) ;;
      2)
        if rcl lsf "$(remote_value)" >/dev/null 2>&1; then
          say "WebDAV 连接与目录读取正常"
        else
          die "WebDAV 连接测试失败，请检查服务地址、账号、密码及目录权限"
        fi
        return 0;;
      0|'') return 0;;
      *) die "无效选项";;
    esac
  fi
  printf '\n  WebDAV 异地备份配置\n'
  ask '请输入 WebDAV 完整访问地址（例如 https://dav.example.com/dav/，回车取消）：'
  url=$REPLY
  if [[ -z "$url" ]]; then
    [[ "${1:-}" != --restore ]] || die "已取消配置，未执行恢复"
    return 0
  fi
  [[ "$url" =~ ^https?://[^[:space:]]+$ && "${url#*://}" != *@* && "$url" != *\#* && "$url" != *\?* ]] || die "请输入完整 WebDAV 地址，不要在地址中包含账号、密码、查询参数或片段"
  [[ "$url" == https://* ]] || confirm "当前地址使用未加密的 HTTP，账号密码可能被窃听"
  ask '请输入 WebDAV 登录账号：'
  user=$REPLY
  [[ -n "$user" && "$user" != *[[:cntrl:]]* ]] || die "登录账号不能为空或包含控制字符"
  read -r -s -p '请输入 WebDAV 登录密码：' pass; printf '\n'
  read -r -s -p '请再次输入 WebDAV 登录密码：' repeat; printf '\n'
  [[ -n "$pass" && "$pass" == "$repeat" ]] || die "密码不能为空且两次输入必须一致"
  unset repeat
  printf '\n  WebDAV 服务类型\n  1  通用 WebDAV（默认，适用大多数服务）\n  2  Nextcloud\n  3  ownCloud\n  4  SharePoint\n'
  ask '请选择 [1/2/3/4，默认 1]：'
  case "$REPLY" in
    1|'') vendor=other;; 2) vendor=nextcloud;; 3) vendor=owncloud;; 4) vendor=sharepoint;;
    *) die "无效服务类型";;
  esac
  ask '请输入备份目录 [joplin-backups]（相对于 WebDAV 地址）：'
  folder=${REPLY:-joplin-backups}
  folder=${folder#/}; folder=${folder%/}
  [[ -n "$folder" && "$folder" != *[[:cntrl:]]* && "$folder" != *:* && "$folder" != /* && "$folder" != */ && "$folder" != *//* && "/$folder/" != */../* && "/$folder/" != */./* ]] || die "备份目录无效；不能使用根目录或上级目录"
  say "备份目录：$folder"
  confirm "确认该目录由当前 Joplin 实例独占；新备份验证成功后仅保留最近一份"
  # Stage config in a private directory. Existing configuration remains intact
  # until connectivity checks pass. A fresh remote name preserves old mappings.
  (
    local stage remote_name obscured target
    stage=$(mktemp -d "$STATE/.webdav.XXXXXXXX") || die "无法创建临时配置目录"
    trap 'rm -rf -- "$stage"' EXIT
    if [[ -f "$RC" ]]; then cp -- "$RC" "$stage/rclone.conf" || die "无法复制原配置"; else : >"$stage/rclone.conf" || die "无法创建临时配置"; fi
    chmod 600 "$stage/rclone.conf" || die "无法设置配置文件权限"
    remote_name=$(openssl rand -hex 6) || die "无法生成配置编号"
    remote_name="joplin-webdav-$remote_name"
    target="$remote_name:$folder"
    obscured=$(printf '%s' "$pass" | rclone obscure - 2>/dev/null) || die "密码保护处理失败，原配置未修改"
    unset pass
    [[ -n "$obscured" ]] || die "密码保护处理失败，原配置未修改"
    if ! rclone --config "$stage/rclone.conf" --ask-password=false config create "$remote_name" webdav "url=$url" "vendor=$vendor" "user=$user" "pass=$obscured" --non-interactive --no-obscure >/dev/null 2>&1; then
      die "生成 WebDAV 配置失败，请检查 rclone 版本；原配置未修改"
    fi
    unset obscured
    say "正在测试 WebDAV 连接..."
    if [[ "${1:-}" != --restore ]]; then
      rclone --config "$stage/rclone.conf" --ask-password=false mkdir "$target" >/dev/null 2>&1 || die "无法访问或创建备份目录，请检查地址、账号密码及写入权限；原配置未修改"
    fi
    rclone --config "$stage/rclone.conf" --ask-password=false lsf "$target" >/dev/null 2>&1 || die "无法读取备份目录，请检查地址、账号密码及目录权限；原配置未修改"
    printf '%s\n' "$target" >"$stage/remote" || die "无法保存备份位置"
    chmod 600 "$stage/rclone.conf" "$stage/remote" || die "无法保护配置文件权限"
    mv -f -- "$stage/rclone.conf" "$RC" || die "无法更新配置文件"
    mv -f -- "$stage/remote" "$REMOTE" || die "无法切换备份位置；原备份位置仍保留"
    say "WebDAV 配置保存成功，目录读取测试通过"
  ) || die "WebDAV 配置未完成"
  unset pass
  if [[ "${1:-}" != --restore ]]; then sync_remote; fi
}
upload(){
  local f=$1 r name localhash remotehash
  r=$(remote_value) || return 1; name=$(basename "$f")
  localhash=$(sha256sum "$f") || return 1; localhash=${localhash%% *}
  rcl copyto --immutable --retries 3 "$f" "$r/$name" || return 1
  remotehash=$(rcl cat "$r/$name" | sha256sum) || return 1; remotehash=${remotehash%% *}
  [[ "$localhash" == "$remotehash" ]] || die "异地文件 SHA256 校验失败：$name"
  printf '%s %s\n' "$localhash" "$r" >"$f.uploaded" || return 1
  say "异地上传及回读验证成功：$name"
}
# Retention: keep one complete, verified snapshot per dedicated backup location.
# Never delete unrelated files, keys, database files, or other remote directories.
backup_name(){ [[ "$1" =~ ^joplin-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.tar\.gz(\.age)?$ ]]; }
plain_backup_name(){ backup_name "$1" && [[ "$1" == *.tar.gz ]]; }
backup_files(){
  local dir=$1 f
  [[ -d "$dir" ]] || return 0
  while IFS= read -r f; do
    [[ -f "$f" && ! -L "$f" ]] && backup_name "$(basename "$f")" && printf '%s\n' "$f"
  done < <(find "$dir" -maxdepth 1 -type f \( -name 'joplin-*.tar.gz' -o -name 'joplin-*.tar.gz.age' \) -print | LC_ALL=C sort)
  return 0
}
latest_local(){
  local f name newest=
  [[ -d "$BACK" ]] || return 1
  while IFS= read -r name; do
    backup_name "$name" || continue
    f="$BACK/$name"
    [[ -f "$f" && ! -L "$f" ]] || continue
    newest=$f
  done < <(backup_files "$BACK" | sed 's|.*/||')
  [[ -n "$newest" ]] || return 1
  printf '%s\n' "$newest"
}
check_local_retention(){
  local keep=$1 name f dir
  name=$(basename "$keep")
  plain_backup_name "$name" || die "请先生成新版普通备份；旧加密备份不会用于清理"
  [[ -f "$keep" && ! -L "$keep" && "$keep" == "$BACK/$name" ]] || die "当前备份不存在或不在备份目录"
  local -a dirs=("$BACK")
  for dir in "${dirs[@]}"; do
    for f in "$dir"/joplin-*.tar.gz "$dir"/joplin-*.tar.gz.age; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      local old
      old=$(basename "$f")
      backup_name "$old" || continue
      # Detect clock rollback or an attempt to replace a newer snapshot with an older one.
      [[ "${old:7:16}" > "${name:7:16}" ]] && die "发现时间更新的本地备份：$old；拒绝清理，请检查系统时间或恢复来源"
    done
  done
  return 0
}
prune_local_except(){
  local keep=$1 dir f name count=0
  local -a dirs=("$BACK")
  check_local_retention "$keep"
  for dir in "${dirs[@]}"; do
    for f in "$dir"/joplin-*.tar.gz "$dir"/joplin-*.tar.gz.age; do
      [[ "$f" != "$keep" && -f "$f" && ! -L "$f" ]] || continue
      name=$(basename "$f")
      backup_name "$name" || continue
      rm -- "$f"
      rm -f -- "$f.uploaded"
      count=$((count+1))
      say "已清理旧本地备份：$f"
    done
  done
  say "本地仅保留最新备份：$(basename "$keep")（已清理 $count 份）"
}
remote_retention_list(){
  local r=$1 current=$2 listing name
  listing=$(rcl lsf --files-only --max-depth 1 "$r") || die "读取异地备份列表失败；不清理旧备份"
  while IFS= read -r name; do
    backup_name "$name" || continue
    [[ "$name" != "$current" ]] || continue
    if [[ "${name:7:16}" > "${current:7:16}" ]]; then die "异地存在时间更新的备份：$name；拒绝覆盖或清理，请检查时钟、旧服务器和远端目录"; fi
  done <<< "$listing"
  # Before upload the current file may not exist. The caller checks after upload.
  printf '%s\n' "$listing"
}
prune_remote_except(){
  local r=$1 current=$2 listing name seen=0 count=0
  listing=$(remote_retention_list "$r" "$current") || die "异地保留检查失败；本地旧备份保留"
  while IFS= read -r name; do
    [[ "$name" == "$current" ]] && seen=1
  done <<< "$listing"
  [[ $seen == 1 ]] || die "异地列表未找到已上传的新备份；不删除旧备份"
  while IFS= read -r name; do
    backup_name "$name" || continue
    [[ "$name" != "$current" ]] || continue
    rcl deletefile "$r/$name" || die "旧异地备份删除失败：$name；本地旧备份保留，可执行 jp sync 重试"
    count=$((count+1))
    say "已清理旧异地备份：$name"
  done <<< "$listing"
  listing=$(remote_retention_list "$r" "$current") || die "异地清理后复查失败"
  seen=0
  while IFS= read -r name; do
    backup_name "$name" || continue
    [[ "$name" == "$current" ]] || die "异地仍存在旧备份：$name；请执行 jp sync 重试"
    seen=1
  done <<< "$listing"
  [[ $seen == 1 ]] || die "异地清理后未发现最新备份；保留本地备份"
  say "异地仅保留最新备份：$current（已清理 $count 份）"
}
# A legacy key is retired only after a fresh verified ordinary backup and
# successful retention of the configured remote (if any).
retire_legacy_key(){
  local f
  [[ -f "$KEY" && ! -L "$KEY" ]] || return 0
  for f in "$BACK"/joplin-*.tar.gz.age; do
    [[ ! -e "$f" && ! -L "$f" ]] || return 0
  done
  rm -- "$KEY"
  rmdir -- "$KEYDIR" 2>/dev/null || true
  say "已清理旧版备份私钥；此前另存的旧加密备份将无法使用此私钥恢复"
}
verify_archive(){
  (
    TMP=
    trap '[[ -z "$TMP" ]] || rm -rf -- "$TMP"' EXIT
    unpack "$@"
  )
}
sync_remote(){
  local f r name
  r=$(remote_value)
  if [[ $# -gt 0 ]]; then f=$1; else f=$(latest_local) || { say "尚无本地备份，未执行异地清理"; return 0; }; fi
  check_local_retention "$f"
  verify_archive "$f"
  name=$(basename "$f")
  remote_retention_list "$r" "$name" >/dev/null || die "异地保留检查失败，旧备份保留"
  ( upload "$f" ) || die "新备份上传或回读校验失败，旧备份保留；下次备份或 jp sync 重试"
  prune_remote_except "$r" "$name"
  prune_local_except "$f"
  retire_legacy_key
}
backup(){
  managed
  local name out
  temp
  dc exec -T db pg_dump -U joplin -d joplin -Fc --no-owner --no-acl >"$TMP/database.dump"
  [[ -s "$TMP/database.dump" ]] || die "空数据库备份"
  dc exec -T db pg_restore --list <"$TMP/database.dump" >/dev/null
  cp "$ROOT/.env" "$TMP/.env"
  cp "$ROOT/compose.yaml" "$TMP/compose.yaml"
  printf 'format=1\nmanager=%s\npg_major=16\ncreated_utc=%s\n' "$VERSION" "$(date -u +%FT%TZ)" >"$TMP/manifest"
  (cd "$TMP"; sha256sum .env compose.yaml database.dump manifest >SHA256SUMS)
  name="joplin-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 4).tar.gz"
  out="$BACK/$name"
  tar -C "$TMP" -czf "$TMP/$name" .env compose.yaml database.dump manifest SHA256SUMS
  chmod 600 "$TMP/$name"
  verify_archive "$TMP/$name"
  mv "$TMP/$name" "$out"
  sync -f "$out"
  rm -rf "$TMP"; TMP=
  say "本地普通压缩备份成功：$out"
  if [[ -s "$REMOTE" ]]; then
    sync_remote "$out"
  else
    prune_local_except "$out"
    say "警告：未配置异地备份，服务器失联时本地备份可能无法访问"
  fi
  retire_legacy_key
}
unpack(){
  [[ $# -ge 1 && $# -le 2 && -f "$1" && ! -L "$1" ]] || die "请提供有效备份文件"
  local archive=$1 legacy_key=${2:-$KEY}
  temp
  case "$archive" in
    *.tar.gz.age)
      [[ -f "$legacy_key" ]] || die "这是旧版加密备份，必须使用当时的私钥；新版普通备份无需私钥"
      command -v age >/dev/null 2>&1 || die "恢复旧版加密备份需要 age，请先执行 apt-get install -y age"
      age -d -i "$legacy_key" -o "$TMP/archive.tar.gz" "$archive"
      archive="$TMP/archive.tar.gz";;
    *.tar.gz) ;;
    *) die "不支持的备份文件格式";;
  esac
  gzip -t -- "$archive" || die "压缩文件完整性校验失败"
  python3 - "$TMP" "$archive" <<'PY'
import sys,tarfile,shutil,os
from pathlib import Path
d=Path(sys.argv[1]); allowed={".env","compose.yaml","database.dump","manifest","SHA256SUMS"}
with tarfile.open(sys.argv[2],"r:gz") as t:
    seen=set()
    for m in t:
        if m.name not in allowed or m.name in seen or not m.isfile(): raise SystemExit("备份归档包含非法文件")
        seen.add(m.name)
        with t.extractfile(m) as src, open(d/m.name,"xb") as dst: shutil.copyfileobj(src,dst)
        os.chmod(d/m.name,0o600)
    if seen!=allowed: raise SystemExit("备份归档不完整")
PY
  # Recompute expected checksums rather than accepting paths supplied by an archive.
  (cd "$TMP"; sha256sum .env compose.yaml database.dump manifest >computed; cmp -s SHA256SUMS computed) || die "备份内容 SHA256 校验失败"
  grep -qx 'format=1' "$TMP/manifest" || die "备份格式版本不受支持"
  grep -qx 'pg_major=16' "$TMP/manifest" || die "备份数据库主版本不受支持"
  validate_env "$TMP/.env" || die "备份环境配置无效"
  known_compose "$TMP/compose.yaml" || die "未知 Compose 模板"
  say "归档结构、配置与 SHA256 校验通过"
}
test_restore(){
  unpack "$@"
  local img i ready=0
  img=$(sed -n 's/^PG_IMAGE=//p' "$TMP/.env")
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img"
  TEST_CONTAINER="joplin-restore-test-$(openssl rand -hex 5)"
  docker run -d --name "$TEST_CONTAINER" --network none -e POSTGRES_DB=joplin -e POSTGRES_USER=joplin -e "POSTGRES_PASSWORD=$(openssl rand -hex 24)" "$img" >/dev/null
  for ((i=0;i<120;i++)); do
    if docker exec "$TEST_CONTAINER" pg_isready -h 127.0.0.1 -U joplin -d joplin >/dev/null 2>&1; then ready=1; break; fi
    sleep 2
  done
  [[ $ready == 1 ]] || die "演练数据库启动失败"
  docker exec -i "$TEST_CONTAINER" pg_restore -U joplin -d joplin --single-transaction --exit-on-error --no-owner --no-acl <"$TMP/database.dump"
  docker exec "$TEST_CONTAINER" psql -X -v ON_ERROR_STOP=1 -U joplin -d joplin -c 'SELECT count(*) AS items FROM public.items;'
  say "独立临时数据库完整恢复成功；未启动 Joplin 应用，未接触正式数据"
}
restore(){
  fresh_target
  [[ $# -ge 1 ]] || die "用法 jp restore 备份文件"
  setup
  fresh_containers
  unpack "$@"
  local base ip port
  ask "恢复后访问域名 [回车保留原地址，输入新域名自动使用 HTTPS]: "
  base=$(normalize_base_url "${REPLY:-$(sed -n 's/^APP_BASE_URL=//p' "$TMP/.env")}")
  say "恢复后外部访问地址：$base"
  ask "新服务器监听IPv4 [0.0.0.0]（适配 NPM）: "; ip=${REPLY:-0.0.0.0}
  [[ "$ip" != 0.0.0.0 ]] || confirm "确认防火墙限制直连"
  ask "新服务器宿主端口 [30001]: "; port=${REPLY:-30001}
  python3 - "$TMP/.env" "$base" "$ip" "$port" <<'PY'
import sys
from pathlib import Path
p=Path(sys.argv[1]); d=dict(line.split("=",1) for line in p.read_text().splitlines())
d.update(zip(("APP_BASE_URL","BIND_IP","HOST_PORT"),sys.argv[2:]))
p.write_text("".join(k+"="+v+"\n" for k,v in d.items()))
PY
  validate_env "$TMP/.env"
  confirm "确认恢复此备份到空服务器；客户端已暂停同步，旧服务器不再接收写入"
  prepare_dirs
  touch "$FROZEN"
  touch "$STATE/restore-in-progress"
  install -m 600 "$TMP/.env" "$ROOT/.env"
  compose_text >"$ROOT/compose.yaml"
  dc config -q
  dc pull db app
  dc up -d db
  waitdb
  dc exec -T db pg_restore -U joplin -d joplin --single-transaction --exit-on-error --no-owner --no-acl <"$TMP/database.dump"
  dc exec -T db psql -X -v ON_ERROR_STOP=1 -U joplin -d joplin -c 'SELECT count(*) AS items FROM public.items;'
  rm -f "$STATE/restore-in-progress"
  touch "$STATE/restore-complete"
  say "数据库恢复成功，正在启动 Joplin..."
  if ! dc up -d app || ! ( health ); then dc stop app || true; die "数据库已恢复，但应用启动失败；修复后使用启动服务重试"; fi
  rm -f "$FROZEN"
  rm -rf -- "$TMP"; TMP=
  timer hourly
  say "Joplin 已启动且本地健康检查通过；请检查外部 HTTPS、账户与笔记后恢复客户端同步"
  say "正在生成恢复后的完整备份，验证成功后清理旧备份..."
  backup
  say "恢复完成；已配置的异地备份同步完成（未配置时仅保留本地）"
}
restore_menu(){
  fresh_target
  setup
  prepare_dirs
  ui_init
  local source file latest= listing name r identity="$KEY"
  printf '  1  本地备份\n  2  WebDAV / 异地备份\n  0  返回\n'
  ask "请选择备份来源 [1/2/0]："
  source=$REPLY
  case "$source" in
    1)
      latest=$(latest_local) || latest=
      ui_local_files
      if [[ -n "$latest" ]]; then
        ask "备份完整路径或文件名 [$(basename "$latest")]："
        file=${REPLY:-$latest}
      else
        ask "备份完整路径或文件名（回车取消）："
        file=$REPLY
      fi
      [[ -n "$file" ]] || return 0
      if [[ "$file" != */* ]]; then file="$BACK/$file"; fi
      [[ -f "$file" ]] || die "备份文件不存在：$file"
      ;;
    2)
      if [[ ! -s "$REMOTE" ]]; then
        say "尚未配置异地存储，请先配置 WebDAV"
        remote_config --restore
      fi
      r=$(remote_value)
      listing=$(rcl lsf --files-only --max-depth 1 "$r") || die "异地备份列表读取失败"
      listing=$(while IFS= read -r name; do
        if backup_name "$name"; then printf '%s\n' "$name"; fi
      done <<< "$listing" | LC_ALL=C sort)
      [[ -n "$listing" ]] || die "未找到可恢复的异地备份"
      latest=$(printf '%s\n' "$listing" | tail -n 1)
      printf '  可用备份：\n%s\n' "$listing"
      ask "备份文件名 [$latest]："
      name=${REPLY:-$latest}
      backup_name "$name" || die "非法备份文件名"
      grep -Fxq -- "$name" <<< "$listing" || die "备份不在异地列表中"
      RESTORE_STAGE=$(mktemp -d "$BACK/.restore.XXXXXXXX")
      file="$RESTORE_STAGE/$name"
      rcl copyto "$r/$name" "$file"
      [[ -s "$file" ]] || die "下载的备份为空"
      ;;
    0|'') return 0;;
    *) die "无效选项";;
  esac
  if [[ "$file" == *.tar.gz.age && ! -f "$KEY" ]]; then
    ask "仅旧版加密备份需要原私钥，请输入路径（回车取消）："
    [[ -n "$REPLY" ]] || return 0
    identity=$REPLY
  fi
  if [[ "$file" == *.tar.gz.age ]]; then restore "$file" "$identity"; else restore "$file"; fi
}
freeze(){
  managed
  touch "$FROZEN"
  dc stop app
  backup
  say "源端已冻结。确认最后一次异地备份可下载后再迁移；不要同时激活两台服务器。"
}
activate(){
  managed
  [[ -f "$FROZEN" ]] || die "没有冻结标记，正常启动用 jp start"
  [[ ! -e "$STATE/restore-in-progress" && ! -e "$STATE/update-in-progress" ]] || die "上次恢复或升级未完成，禁止激活"
  confirm "确认数据库恢复成功或为原冻结主机，且另一台服务器已经停止写入"
  dc up -d db
  waitdb
  if ! dc up -d app || ! ( health ); then dc stop app || true; die "激活失败，保持冻结"; fi
  rm -f "$FROZEN"
  timer hourly
  say "服务已激活；先检查 HTTPS、账户、笔记与客户端备份，再逐台恢复同步"
}
update_app(){
  managed
  [[ ! -e "$FROZEN" ]] || die "当前冻结，禁止升级"
  local tag image
  ask "官方 Joplin 标签 [latest]: "; tag=${REPLY:-latest}
  [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "无效标签"
  image=$(pin "joplin/server:$tag")
  [[ "$image" != "$(val APP_IMAGE)" ]] || { say "已是该镜像"; return; }
  confirm "升级会停止应用、备份数据库并可能执行不可逆数据库迁移；失败需从升级前备份恢复"
  touch "$FROZEN"
  dc stop app
  backup
  cp "$ROOT/.env" "$ROOT/.env.previous"
  touch "$STATE/update-in-progress"
  sed -i "s|^APP_IMAGE=.*|APP_IMAGE=$image|" "$ROOT/.env"
  validate_env "$ROOT/.env"
  if ! dc up -d app || ! ( health ); then dc stop app || true; die "升级失败，保持冻结；请用升级前备份在空目标恢复，不能只降级镜像"; fi
  rm -f "$STATE/update-in-progress" "$FROZEN"
  say "升级成功；PostgreSQL 镜像未改动"
}
update_db(){
  managed
  [[ ! -e "$FROZEN" ]] || die "当前冻结，禁止升级"
  local image ver
  image=$(pin postgres:16)
  [[ "$image" != "$(val PG_IMAGE)" ]] || { say "已是当前 PG16 镜像"; return; }
  ver=$(docker run --rm --entrypoint postgres "$image" --version)
  [[ "$ver" =~ PostgreSQL\)\ 16\. ]] || die "目标不是 PostgreSQL 16，拒绝跨主版本升级"
  confirm "仅更新 PostgreSQL 16 小版本，先停止应用并完成备份"
  touch "$FROZEN"
  dc stop app
  backup
  cp "$ROOT/.env" "$ROOT/.env.previous"
  touch "$STATE/update-in-progress"
  dc stop db
  sed -i "s|^PG_IMAGE=.*|PG_IMAGE=$image|" "$ROOT/.env"
  validate_env "$ROOT/.env"
  dc up -d db
  waitdb
  if ! dc up -d app || ! ( health ); then dc stop app || true; die "数据库更新后的应用检查失败；保持冻结，禁止盲目降级"; fi
  rm -f "$STATE/update-in-progress" "$FROZEN"
  say "PostgreSQL 16 小版本更新完成"
}
prune_local(){
  local f
  f=$(latest_local) || die "没有可保留的本地备份"
  check_local_retention "$f"
  unpack "$f"
  rm -rf -- "$TMP"; TMP=
  confirm "仅保留最新完整备份；若配置异地备份，校验上传后同时清理异地旧备份"
  if [[ -s "$REMOTE" ]]; then sync_remote "$f"; else prune_local_except "$f"; retire_legacy_key; fi
}
upgrade_layout(){
  managed
  [[ ! -e "$FROZEN" ]] || die "冻结状态不可更新部署参数"
  local n id project port
  if id=$(docker network inspect --format '{{index .Labels "com.docker.compose.project"}}' joplin-network 2>/dev/null); then
    [[ "$id" == joplin-managed ]] || die "网络名称被其他项目占用：joplin-network"
  fi
  for n in joplin-server PostgreSQL16; do
    if id=$(docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$n" 2>/dev/null); then
      [[ "$id" == joplin-managed ]] || die "容器名称被其他项目占用：$n"
    fi
  done
  ask "宿主端口 [30001]: "; port=${REPLY:-30001}
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || die "无效端口"
  confirm "将监听改为 0.0.0.0:$port 并使用固定容器名及 joplin-network 网络。请确认防火墙、NPM 上游端口及短暂停机；现有账号密码不变"
  dc up -d db
  waitdb
  touch "$FROZEN"
  dc stop app
  backup
  cp "$ROOT/.env" "$ROOT/.env.before-layout"
  cp "$ROOT/compose.yaml" "$ROOT/compose.yaml.before-layout"
  touch "$STATE/update-in-progress"
  dc stop db
  sed -i "s/^BIND_IP=.*/BIND_IP=0.0.0.0/;s/^HOST_PORT=.*/HOST_PORT=$port/" "$ROOT/.env"
  validate_env "$ROOT/.env"
  compose_text >"$ROOT/compose.yaml"
  dc config -q
  dc up -d db
  waitdb
  if ! dc up -d app || ! ( health ); then dc stop app || true; die "更新失败，保持冻结；原数据库与备份保留"; fi
  rm -f "$STATE/update-in-progress" "$FROZEN"
  say "部署参数更新完成：joplin-server / PostgreSQL16 / joplin-network / 0.0.0.0:$port；请更新 NPM 上游端口"
}
download(){
  [[ $# == 1 ]] && backup_name "$1" || die "用法 jp download 备份文件名"
  local r f
  prepare_dirs
  r=$(remote_value); f="$BACK/$1"
  [[ ! -e "$f" ]] || die "本地同名文件已存在，拒绝覆盖"
  temp
  rcl copyto "$r/$1" "$TMP/$1"
  [[ -s "$TMP/$1" ]] || die "下载为空"
  mv "$TMP/$1" "$f"
  say "已下载 $f；一键恢复时会自动验证"
}
# Uninstall only this manager's deployment. Keep the executable and remote backups.
uninstall_app(){
  local mode n id svc dir ids net owner count
  local -a owned=() networks=()
  [[ "$ROOT" == /opt/joplin && "$STATE" == /opt/joplin/config && "$LEGACY_STATE" == /etc/joplin-manager && "$LEGACY_BACK" == /var/backups/joplin ]] || die "非标准路径，拒绝卸载"
  for dir in "$ROOT" "$STATE" "$LEGACY_BACK" "$BACK" "$KEYDIR"; do
    [[ ! -L "$dir" && ( ! -e "$dir" || -d "$dir" ) ]] || die "目录异常，拒绝卸载：$dir"
  done
  command -v docker >/dev/null 2>&1 || die "Docker 不可用，无法确认容器状态"
  docker info >/dev/null 2>&1 || die "Docker 服务不可用，拒绝删除数据"
  if [[ -e "$ROOT/compose.yaml" ]]; then
    known_compose "$ROOT/compose.yaml" || die "检测到自定义 Compose，拒绝自动卸载"
  elif [[ -d "$ROOT" ]]; then
    [[ -z $(find "$ROOT" -mindepth 1 -maxdepth 1 ! -name key ! -name backup ! -name config -print -quit) ]] || die "缺少可识别的 Compose 且存在部署数据；请先手工核实，拒绝删除"
  fi
  ids=$(docker ps -aq --filter label=com.docker.compose.project=joplin-managed)
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    svc=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id")
    dir=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id")
    [[ "$dir" == "$ROOT" && ( "$svc" == app || "$svc" == db ) ]] || die "存在非本工具容器：$id；拒绝卸载"
    owned+=("$id")
  done <<< "$ids"
  # Refuse name collisions even if no matching project container was found.
  for n in joplin-server PostgreSQL16; do
    if id=$(docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$n" 2>/dev/null); then
      [[ "$id" == joplin-managed ]] || die "同名容器属于其他项目：$n"
    fi
  done
  for net in joplin-network joplin-managed_default; do
    if owner=$(docker network inspect --format '{{index .Labels "com.docker.compose.project"}}' "$net" 2>/dev/null); then
      [[ "$owner" == joplin-managed ]] || die "网络属于其他项目：$net"
      networks+=("$net")
    fi
  done
  # Reject mount points inside deletion roots, including bind mounts on the root itself.
  python3 - "$ROOT" "$STATE" "$LEGACY_BACK" <<'PY'
import os, re, sys
roots=[os.path.realpath(x) for x in sys.argv[1:]]
with open("/proc/self/mountinfo") as f:
    for line in f:
        target=re.sub(r"\\([0-7]{3})",lambda m:chr(int(m.group(1),8)),line.split()[4])
        if any(target==r or target.startswith(r+"/") for r in roots):
            raise SystemExit("检测到独立挂载点，拒绝自动卸载："+target)
PY
  # Do not delete host data mounted by any other Docker container.
  ids=$(docker ps -aq)
  if [[ -n "$ids" ]]; then
    local -a all=()
    mapfile -t all <<< "$ids"
    docker inspect "${all[@]}" | python3 -c '
import json, os, sys
roots=[os.path.realpath(p) for p in sys.argv[1:]]
for c in json.load(sys.stdin):
    labels=c.get("Config",{}).get("Labels") or {}
    if labels.get("com.docker.compose.project")=="joplin-managed" and labels.get("com.docker.compose.project.working_dir")==roots[0] and labels.get("com.docker.compose.service") in ("db","app"):
        continue
    for m in c.get("Mounts",[]):
        if m.get("Type")!="bind" or not m.get("Source"): continue
        src=os.path.realpath(m["Source"])
        if any(src==r or src.startswith(r+"/") or r.startswith(src.rstrip("/")+"/") for r in roots):
            raise SystemExit("其他容器正在使用相关宿主机路径："+c.get("Name","?")+" "+src)
' "$ROOT" "$STATE" "$LEGACY_BACK"
  fi
  printf '\n%s\n' '========== Joplin 卸载 =========='
  printf '%s\n' '将删除：Joplin 与 PostgreSQL 容器、数据库数据、部署配置、定时备份任务和专用网络。'
  printf '%s\n' '保留：/usr/local/bin/jp、Docker / Compose、其他容器、WebDAV 远端备份及 NPM 配置。'
  printf '%s\n' '  1  卸载服务，保留本地备份（推荐）' '  2  完全清理本地数据、备份和管理配置' '  0  取消'
  ask "请选择 [1/2/0]："; mode=$REPLY
  case "$mode" in
    1) confirm "数据库和服务将被永久删除；确认已有可恢复备份，或无需这些数据";;
    2)
      say "完全清理将永久删除本地所有笔记数据库、备份、解密私钥、WebDAV 凭据及旧版备份。"
      say "新版普通备份无需私钥；旧版加密备份仍须原私钥。"
      printf '\n  请确认已独立保存可恢复的备份，或明确不再需要数据。\n  999  确认彻底删除（不可恢复）\n  0    取消操作（默认）\n'
      ask "请选择 [999/0]："
      [[ "$REPLY" == 999 || "$REPLY" == '彻底删除' || "$REPLY" == 'DELETE JOPLIN' ]] || die "已取消";;
    *) say "已取消"; return 0;;
  esac
  # Freeze first; operation.lock remains held throughout. Stop scheduled starts.
  touch "$FROZEN"
  if [[ -e /etc/systemd/system/joplin-backup.timer ]] || systemctl is-active --quiet joplin-backup.timer; then
    systemctl disable --now joplin-backup.timer
  fi
  # A backup unit may be waiting on our lock; stop it before removing files.
  if [[ -e /etc/systemd/system/joplin-backup.service ]] || systemctl is-active --quiet joplin-backup.service; then
    systemctl stop joplin-backup.service
  fi
  # Stop application before database, and remove only validated project containers.
  for svc in app db; do
    for id in "${owned[@]}"; do
      [[ $(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id") == "$svc" ]] || continue
      docker stop -t 60 "$id" >/dev/null
    done
  done
  for id in "${owned[@]}"; do docker rm -v "$id" >/dev/null; done
  [[ -z $(docker ps -aq --filter label=com.docker.compose.project=joplin-managed) ]] || die "仍存在 Joplin 容器；保留数据"
  for net in "${networks[@]}"; do
    count=$(docker network inspect --format '{{len .Containers}}' "$net")
    if [[ "$count" == 0 ]]; then docker network rm "$net" >/dev/null
    else say "网络仍有其他容器连接，保留：$net"; fi
  done
  rm -f -- /etc/systemd/system/joplin-backup.timer /etc/systemd/system/joplin-backup.service
  systemctl daemon-reload
  if [[ "$mode" == 1 ]]; then
    # Keep only key and backup at the install root, plus legacy backup/key if present.
    if [[ -d "$ROOT" ]]; then
      find "$ROOT" -mindepth 1 -maxdepth 1 ! -name backup ! -name key ! -name config -exec rm -rf --one-file-system -- {} +
    fi
    # Keep the legacy key if it differs; do not destroy access to old backup files.
    find "$STATE" -mindepth 1 -maxdepth 1 ! -name operation.lock -exec rm -rf --one-file-system -- {} +
    say "已保留本地备份及尚未转换的旧版私钥；恢复时重新配置 WebDAV。"
    if [[ -d "$LEGACY_BACK" ]]; then say "旧版备份目录保留：$LEGACY_BACK"; fi
  else
    find "$ROOT" -mindepth 1 -maxdepth 1 ! -name config -exec rm -rf --one-file-system -- {} +
    find "$STATE" -mindepth 1 -maxdepth 1 ! -name operation.lock -exec rm -rf --one-file-system -- {} +
    say "本地部署、备份、私钥和管理配置已清理。远端备份未删除。"
  fi
  # Images are cache, not data. Never force-remove or prune shared images.
  say "卸载完成；Docker 镜像缓存、Docker/Compose 和其他项目未修改。"
  say "管理脚本 $SELF 保留；配置目录仅保留运行锁。执行 jp install 重新安装，或 jp restore 恢复。"
}
status(){
  say "管理器 $VERSION | 数据目录 $ROOT | 备份目录 $BACK"
  if [[ -e "$FROZEN" ]]; then say "冻结：启动前需确认恢复或升级完整"; fi
  if [[ -f "$ROOT/.env" ]]; then dc ps; say "PG=$(val PG_IMAGE)"; say "Joplin=$(val APP_IMAGE)"; fi
  systemctl list-timers joplin-backup.timer --all --no-pager || true
  df -h "$ROOT" 2>/dev/null || df -h "$STATE"
  if [[ -s "$REMOTE" ]]; then say "异地：$(remote_value)"; else say "异地：未配置"; fi
  backup_files "$BACK" | tail -n 10
}
# Recover existing administrator credentials; never create or replace a user ID.
admin_manage(){
  managed
  [[ ! -e "$FROZEN" ]] || die "当前处于冻结状态，请先完成恢复或升级"
  local rows id candidate email='' name='' mode='' pw='' repeat='' hash='' result bytes
  local -a ids=()
  local -a db=(dc exec -T db psql -X -v ON_ERROR_STOP=1 -U joplin -d joplin)
  rows=$("${db[@]}" -At -c 'SELECT id FROM public.users WHERE is_admin=1 ORDER BY id;') || die "无法读取管理员账号，请先启动数据库"
  [[ -n "$rows" ]] || die "数据库中没有管理员账号"
  mapfile -t ids <<< "$rows"
  printf '\n  当前管理员（实时读取数据库）\n'
  "${db[@]}" -c 'SELECT id AS "用户编号", email AS "登录账号", full_name AS "管理员昵称" FROM public.users WHERE is_admin=1 ORDER BY id;'
  printf '\n  1  仅修改登录账号（邮箱）\n  2  仅重置密码\n  3  同时修改账号和密码\n  4  修改管理员昵称\n  0  返回\n'
  ask '请选择 [1/2/3/4/0]：'
  case "$REPLY" in
    1) mode=email;; 2) mode=password;; 3) mode=both;; 4) mode=name;;
    0|'') return 0;; *) die "无效选项";;
  esac
  if (( ${#ids[@]} == 1 )); then
    id=${ids[0]}
  else
    ask '请输入上方需要修改的管理员 ID：'
    id=''
    for candidate in "${ids[@]}"; do
      if [[ "$candidate" == "$REPLY" ]]; then id=$candidate; break; fi
    done
    [[ -n "$id" ]] || die "未选择有效管理员"
  fi
  if [[ "$mode" == email || "$mode" == both ]]; then
    ask '请输入新的登录账号（邮箱，例如 admin@localhost）：'
    email=${REPLY,,}
    [[ ${#email} -le 254 && "$email" =~ ^[a-z0-9._%+-]+@[a-z0-9.-]+$ ]] || die "请输入有效的邮箱格式账号"
  fi
  if [[ "$mode" == name ]]; then
    ask '请输入新的管理员昵称：'
    name=$REPLY
    [[ -n "$name" && ${#name} -le 256 ]] || die "昵称不能为空或超过 256 字符"
  fi
  if [[ "$mode" == password || "$mode" == both ]]; then
    read -r -s -p '请输入新密码（建议强密码，至少 8 字节）：' pw; printf '\n'
    read -r -s -p '请再次输入新密码：' repeat; printf '\n'
    [[ "$pw" == "$repeat" ]] || die "两次输入的密码不一致"
    bytes=$(printf '%s' "$pw" | wc -c)
    (( bytes >= 8 && bytes <= 72 )) || die "密码须为 8–72 字节（bcrypt 限制）"
    unset repeat
  fi
  say "目标管理员 ID：$id"
  [[ -z "$email" ]] || say "新登录账号：$email"
  [[ -z "$name" ]] || say "新昵称：$name"
  say "仅修改该管理员，不修改数据库连接密码、笔记或部署配置。修改登录凭据会注销该管理员已有会话。"
  confirm '确认修改该管理员'
  if [[ "$mode" == password || "$mode" == both ]]; then
    # Use the installed Joplin image's own auth module. Password travels via
    # stdin, not Docker arguments or environment variables.
    hash=$(printf '%s' "$pw" | dc exec -T app node -e '
      const fs = require("fs");
      const path = require("path");
      const paths = [
        path.resolve("dist/utils/auth.js"),
        path.resolve("packages/server/dist/utils/auth.js"),
        "/home/joplin/packages/server/dist/utils/auth.js"
      ];
      const auth = require(paths.find(p => fs.existsSync(p)) || paths[0]);
      (async () => {
        const password = fs.readFileSync(0, "utf8");
        const hash = await auth.hashPassword(password);
        if (!await auth.checkPassword(password, hash)) throw Error("hash verification failed");
        process.stdout.write(hash);
      })().catch(() => { process.stderr.write("Joplin 密码加密失败\n"); process.exit(1); });
    ') || die "无法生成密码哈希，请确认 Joplin 容器正在运行且版本兼容；数据库未修改"
    unset pw
    [[ "$hash" =~ ^\$2[aby]\$10\$[./A-Za-z0-9]{53}$ ]] || die "密码哈希格式异常；数据库未修改"
  fi
  # psql variable interpolation quotes values as SQL literals. Send the hash
  # via stdin; do not include it in process arguments.
  result=$(
    {
      printf "\\\\set pw '%s'\n" "$hash"
      cat <<'SQL'
BEGIN;
SET LOCAL lock_timeout = '10s';
LOCK TABLE public.users IN SHARE ROW EXCLUSIVE MODE;
UPDATE public.users AS u
SET email = CASE WHEN :'mode' IN ('email','both') THEN :'email' ELSE u.email END,
    full_name = CASE WHEN :'mode' = 'name' THEN :'name' ELSE u.full_name END,
    password = CASE WHEN :'mode' IN ('password','both') THEN :'pw' ELSE u.password END,
    email_confirmed = CASE WHEN :'mode' IN ('email','both') THEN 1 ELSE u.email_confirmed END,
    must_set_password = CASE WHEN :'mode' IN ('password','both') THEN 0 ELSE u.must_set_password END,
    updated_time = (extract(epoch FROM clock_timestamp()) * 1000)::bigint
WHERE u.id = :'uid' AND u.is_admin = 1
  AND (:'mode' NOT IN ('email','both') OR NOT EXISTS (
    SELECT 1 FROM public.users AS other
    WHERE lower(other.email) = lower(:'email') AND other.id <> u.id
  ))
RETURNING u.id AS changed_id
\gset
DELETE FROM public.sessions WHERE user_id = :'changed_id' AND :'mode' <> 'name';
DELETE FROM public.key_values WHERE key = 'newEmail::' || :'changed_id' AND :'mode' <> 'name';
DELETE FROM public.tokens AS t WHERE t.user_id = :'changed_id' AND :'mode' <> 'name'
  AND (to_jsonb(t)->>'purpose' IS NULL OR to_jsonb(t)->>'purpose' IN ('email_change','password_reset','account_confirmation'));
COMMIT;
SELECT email FROM public.users WHERE id = :'changed_id';
SQL
    } | "${db[@]}" -qAt -v "uid=$id" -v "mode=$mode" -v "email=$email" -v "name=$name"
  ) || die "管理员修改失败（账号可能已被占用或数据库版本不兼容）；请检查上方错误"
  unset hash
  [[ -n "$result" ]] || die "未能读取修改结果，请重新查看管理员列表"
  say "管理员修改成功，当前登录账号：$result"
  say "无需重启容器；如修改了登录凭据，请使用新账号或密码重新登录。"
}

# PostgreSQL 16 physical streaming replication. Manual fencing is mandatory:
# two nodes alone cannot safely distinguish a partition from a dead primary.
ha_role(){
  if [[ ! -e "$HA_ROLE" && ! -L "$HA_ROLE" ]]; then printf '%s\n' single; return; fi
  [[ -f "$HA_ROLE" && ! -L "$HA_ROLE" ]] || die "双机角色文件异常"
  local role
  role=$(cat "$HA_ROLE")
  case "$role" in primary|standby|fenced|joining|promoting) printf '%s\n' "$role";; *) die "未知双机角色";; esac
}
ha_dir(){
  [[ ! -L "$HA" ]] || die "双机配置目录异常"
  mkdir -p "$HA"; chmod 700 "$HA"
}
ha_save(){
  local file=$1 value=$2 tmp
  ha_dir
  tmp=$(mktemp "$HA/.new.XXXXXXXX")
  printf '%s\n' "$value" >"$tmp"
  chmod 600 "$tmp"
  mv -f -- "$tmp" "$HA/$file"
}
ha_set_role(){ ha_save role "$1"; }
ha_private_ip(){
  python3 - "$1" <<'PY'
import ipaddress,sys
try:
    a=ipaddress.IPv4Address(sys.argv[1])
except ValueError:
    raise SystemExit(1)
nets=("100.64.0.0/10","10.0.0.0/8","172.16.0.0/12","192.168.0.0/16")
raise SystemExit(0 if any(a in ipaddress.ip_network(n) for n in nets) else 1)
PY
}
ha_port(){
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1024 && 10#$1 <= 65535 ))
}
ha_psql(){ dc exec -T db psql -X -v ON_ERROR_STOP=1 -U joplin -d joplin "$@"; }
ha_recovery(){ ha_psql -At -c 'SELECT pg_is_in_recovery();'; }
ha_writer(){
  local role
  role=$(ha_role)
  [[ "$role" == single || "$role" == primary ]] || die "当前为备用或隔离节点，禁止执行写入操作"
  if [[ "$role" == primary ]]; then
    [[ "$(ha_recovery)" == f ]] || die "当前数据库不是可写主库"
  fi
}
ha_single(){
  [[ "$(ha_role)" == single ]] || die "双机模式下禁止此操作；请先完成主备切换或安全解除双机配置"
}
ha_inputs(){
  local default_local='' default_peer='' default_port=15432
  [[ ! -f "$HA/local-ip" ]] || default_local=$(cat "$HA/local-ip")
  [[ ! -f "$HA/peer-ip" ]] || default_peer=$(cat "$HA/peer-ip")
  [[ ! -f "$HA/port" ]] || default_port=$(cat "$HA/port")
  ask "本机 Tailscale 或专用内网 IPv4 [${default_local:-必填}]："
  HA_LOCAL=${REPLY:-$default_local}
  ha_private_ip "$HA_LOCAL" || die "只允许 Tailscale 或私有 IPv4 地址"
  ip -4 -o addr show | awk '{split($4,a,"/");print a[1]}' | grep -Fxq "$HA_LOCAL" || die "本机没有此 IP，请先连接 Tailscale 或内网"
  ask "对端服务器内网 IPv4 [${default_peer:-必填}]："
  HA_PEER=${REPLY:-$default_peer}
  ha_private_ip "$HA_PEER" && [[ "$HA_LOCAL" != "$HA_PEER" ]] || die "对端 IP 无效"
  ask "两台服务器统一复制端口 [$default_port]："
  HA_PORT=${REPLY:-$default_port}
  ha_port "$HA_PORT" || die "端口无效"
  HA_PORT=$((10#$HA_PORT))
  [[ "$HA_PORT" != "$(val HOST_PORT)" ]] || die "复制端口不能与 Joplin 端口相同"
}
ha_save_inputs(){
  ha_save local-ip "$HA_LOCAL"
  ha_save peer-ip "$HA_PEER"
  ha_save port "$HA_PORT"
}
ha_load_inputs(){
  [[ -f "$HA/local-ip" && -f "$HA/peer-ip" && -f "$HA/port" ]] || die "缺少双机连接配置"
  HA_LOCAL=$(cat "$HA/local-ip"); HA_PEER=$(cat "$HA/peer-ip"); HA_PORT=$(cat "$HA/port")
  ha_private_ip "$HA_LOCAL" && ha_private_ip "$HA_PEER" && [[ "$HA_LOCAL" != "$HA_PEER" ]] && ha_port "$HA_PORT" || die "双机连接配置无效"
}
ha_override(){
  local role=$1 tmp restart=no
  ha_load_inputs
  [[ "$role" != standby ]] || restart=unless-stopped
  tmp=$(mktemp "$HA/.compose.XXXXXXXX")
  cat >"$tmp" <<YAML
services:
  db:
    restart: "$restart"
    ports:
      - "$HA_LOCAL:$HA_PORT:5432"
  app:
    restart: "no"
YAML
  chmod 600 "$tmp"
  mv -f -- "$tmp" "$HA_OVERRIDE"
}
ha_container_no_restart(){
  local id svc
  for svc in app db; do
    id=$(dc ps -a -q "$svc")
    [[ -z "$id" ]] || docker update --restart=no "$id" >/dev/null
  done
}
ha_stop_app(){
  dc stop -t 120 app
  local id
  id=$(dc ps -a -q app)
  [[ -z "$id" ]] || docker update --restart=no "$id" >/dev/null
  dc rm -f app >/dev/null
}
ha_app_start(){
  [[ "$(ha_role)" == primary && "$(ha_recovery)" == f ]] || die "只有可写主库允许启动应用"
  dc up -d app
  health
  # Never automatically resurrect a former primary after a host restart.
  # Without a quorum or fencing agent, its old role is not proof of ownership.
  say "双机主机重启后需确认角色，再通过 jp 启动服务"
}
ha_hba(){
  # Restrict replication to the configured peer. Docker application traffic
  # is on the directly attached bridge; external peers cannot log into SQL.
  local peer=$1
  ha_private_ip "$peer" || die "对端 IP 无效"
  cat <<EOF
local all all trust
host all all 127.0.0.1/32 scram-sha-256
host all all ::1/128 scram-sha-256
host replication jp_replica $peer/32 scram-sha-256
host replication all 0.0.0.0/0 reject
host replication all ::/0 reject
host all all $peer/32 reject
host all all samenet scram-sha-256
host all all 0.0.0.0/0 reject
host all all ::/0 reject
EOF
}
ha_install_hba(){
  ha_hba "$1" | dc exec -T -u postgres db sh -ec '
    umask 077
    if [ ! -e "$PGDATA/pg_hba.conf.jp-original" ]; then cp "$PGDATA/pg_hba.conf" "$PGDATA/pg_hba.conf.jp-original"; fi
    cat >"$PGDATA/pg_hba.conf.jp-new"
    mv "$PGDATA/pg_hba.conf.jp-new" "$PGDATA/pg_hba.conf"
  '
  ha_psql -At -c 'SELECT pg_reload_conf();' >/dev/null
  [[ "$(ha_psql -At -c 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL;')" == 0 ]] || die "数据库访问规则异常"
}
ha_status(){
  local role
  role=$(ha_role)
  case "$role" in
    single) say "当前角色：单机"; return;;
    primary) say "当前角色：主服务器";;
    standby) say "当前角色：备用服务器";;
    fenced) say "当前角色：已隔离，禁止启动";;
    joining|promoting) say "当前角色：切换或初始化未完成，禁止普通启动";;
  esac
  if [[ -f "$HA/local-ip" && -f "$HA/peer-ip" && -f "$HA/port" ]]; then
    ha_load_inputs
    say "本机：$HA_LOCAL；对端：$HA_PEER；复制端口：$HA_PORT"
  fi
  local rec
  if ! rec=$(timeout 8 docker compose --project-name joplin-managed --project-directory "$ROOT" --env-file "$ROOT/.env" -f "$ROOT/compose.yaml" exec -T db psql -X -U joplin -d joplin -At -c 'SELECT pg_is_in_recovery();' 2>/dev/null); then
    say "数据库未运行或暂时不可访问"; return
  fi
  if [[ "$rec" == f ]]; then
    ha_psql -c 'SELECT application_name AS "备用节点",client_addr AS "来源地址",state AS "复制状态",sync_state AS "同步方式",pg_wal_lsn_diff(pg_current_wal_lsn(),replay_lsn) AS "待回放字节",replay_lsn AS "回放位置" FROM pg_stat_replication;'
    ha_psql -c 'SELECT pg_current_wal_flush_lsn() AS "主库已落盘位置";'
  else
    ha_psql -c 'SELECT status AS "接收状态",sender_host AS "主库地址",written_lsn AS "接收位置",flushed_lsn AS "落盘位置",latest_end_lsn AS "主库报告位置" FROM pg_stat_wal_receiver;'
    ha_psql -c 'SELECT pg_last_wal_replay_lsn() AS "回放位置",pg_wal_lsn_diff(pg_last_wal_receive_lsn(),pg_last_wal_replay_lsn()) AS "本地待回放字节",pg_last_xact_replay_timestamp() AS "最近回放事务时间";'
  fi
}
ha_primary(){
  managed
  local role pass
  role=$(ha_role)
  [[ "$role" == single || "$role" == primary ]] || die "隔离或备用节点不能直接配置成主库"
  [[ ! -e "$FROZEN" && "$(ha_recovery)" == f ]] || die "请先恢复正常可写数据库"
  cmp -s "$ROOT/compose.yaml" <(compose_text) || die "请先执行更新部署参数，使用标准 Compose"
  ha_inputs
  say "配置将短暂停止应用并重建数据库容器，不删除数据；重新配置会更换复制密码，备用机需重新加入"
  confirm "确认本机是唯一可写主库，且另一台服务器未被提升；数据库复制端口仅绑定本机内网地址"
  ha_dir
  pass=$(openssl rand -hex 24)
  ha_stop_app
  ha_install_hba "$HA_PEER"
  # Only the replication login can stream WAL from the peer.
  {
    printf "\\\\set pw '%s'\n" "$pass"
    cat <<'SQL'
SELECT 'CREATE ROLE jp_replica WITH LOGIN REPLICATION' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='jp_replica') \gexec
SET password_encryption='scram-sha-256';
ALTER ROLE jp_replica WITH LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'pw';
ALTER SYSTEM SET wal_level='replica';
ALTER SYSTEM SET max_wal_senders='10';
ALTER SYSTEM SET wal_keep_size='1024MB';
ALTER SYSTEM SET synchronous_standby_names='';
SQL
  } | ha_psql -q >/dev/null
  ha_save_inputs
  ha_save replication-password "$pass"
  ha_set_role primary
  ha_override primary
  dc up -d db
  waitdb
  [[ "$(ha_recovery)" == f ]] || die "数据库角色异常，未启动应用"
  ha_app_start
  say "主服务器配置完成。备用服务器初始化时使用相同镜像、数据库密码和复制密码。请在 Tailscale ACL 或内网防火墙限制复制端口仅允许对端访问。"
  say "应用镜像：$(val APP_IMAGE)"
  say "数据库镜像：$(val PG_IMAGE)"
  say "复制账号：jp_replica"
  say "复制密码保存于 $HA/replication-password"
  say "数据库连接密码位于 $ROOT/.env 的 POSTGRES_PASSWORD；请通过安全渠道传递。"
}
ha_join(){
  managed
  local role pass dbpass source_app source_pg image stage archive uid gid line
  role=$(ha_role)
  [[ "$role" == single || "$role" == standby || "$role" == fenced || "$role" == joining ]] || die "运行中的主库必须先隔离，再重新加入"
  [[ ! -e "$FROZEN" ]] || die "存在恢复或升级冻结标记，先排查"
  cmp -s "$ROOT/compose.yaml" <(compose_text) || die "请使用标准部署配置"
  [[ -d "$PGDATA" && ! -L "$PGDATA" && -f "$PGDATA/PG_VERSION" ]] || die "本机数据库目录不存在；请先按单机部署完成"
  [[ "$(cat "$PGDATA/PG_VERSION")" == 16 ]] || die "只支持 PostgreSQL 16"
  ha_inputs
  ask "请输入主服务器显示的应用镜像（含 sha256 摘要）："; source_app=$REPLY
  ask "请输入主服务器显示的数据库镜像（含 sha256 摘要）："; source_pg=$REPLY
  [[ "$source_app" == "$(val APP_IMAGE)" && "$source_pg" == "$(val PG_IMAGE)" ]] || die "主备镜像不一致，请先统一版本"
  read -r -s -p '请输入主服务器复制密码：' pass; printf '\n'
  [[ "$pass" =~ ^[0-9a-f]{48}$ ]] || die "复制密码格式无效"
  read -r -s -p '请输入主服务器数据库连接密码（不是网页密码）：' dbpass; printf '\n'
  [[ "$dbpass" =~ ^[0-9a-f]{48}$ ]] || die "数据库连接密码格式无效"
  say "备用机将使用主库数据重新初始化；原数据库会另存至 $ROOT/data/previous-*，不会自动删除"
  confirm "确认本机允许停止写入并替换为主库副本；请确认原数据库无需要合并的独立笔记"
  ha_save_inputs
  ha_set_role joining
  ha_container_no_restart
  ha_stop_app
  dc stop -t 120 db
  ha_override joining
  image=$(val PG_IMAGE)
  uid=$(stat -c %u "$PGDATA"); gid=$(stat -c %g "$PGDATA")
  [[ "$uid" != 0 ]] || die "数据库目录所有者异常"
  stage=$(mktemp -d "$ROOT/data/.ha-seed.XXXXXXXX")
  chown "$uid:$gid" "$stage"; chmod 700 "$stage"
  say "正在从主服务器获取一致的数据库基线，失败时保留原数据库"
  # Use a temporary private pgpass file inside the helper container, never put
  # the password in the process command line or a Docker environment setting.
  if ! printf '%s\n' "$pass" | docker run --rm -i --network host --user "$uid:$gid" --entrypoint sh -v "$stage:/seed" "$image" -ec '
    umask 077
    IFS= read -r pw
    printf "%s:%s:replication:jp_replica:%s\n" "$1" "$2" "$pw" > /tmp/jp-pgpass
    PGPASSFILE=/tmp/jp-pgpass PGCONNECT_TIMEOUT=10 pg_basebackup -h "$1" -p "$2" -U jp_replica -D /seed -X stream -w --checkpoint=fast
    pg_verifybackup /seed
  ' sh "$HA_PEER" "$HA_PORT"; then
    say "初始化失败；原数据库仍在 $PGDATA，临时副本保留在 $stage，本机保持隔离"
    exit 1
  fi
  [[ "$(cat "$stage/PG_VERSION")" == 16 && ! -L "$stage/postgresql.auto.conf" ]] || die "复制基线不符合预期"
  # Replication configuration is appended only after verifying the manifest.
  printf "\nprimary_conninfo = 'host=%s port=%s user=jp_replica password=%s application_name=jp_standby connect_timeout=10'\nprimary_slot_name = ''\n" "$HA_PEER" "$HA_PORT" "$pass" >>"$stage/postgresql.auto.conf"
  touch "$stage/standby.signal"
  ha_hba "$HA_PEER" >"$stage/pg_hba.conf"
  chown "$uid:$gid" "$stage/standby.signal" "$stage/postgresql.auto.conf" "$stage/pg_hba.conf"
  chmod 600 "$stage/standby.signal" "$stage/postgresql.auto.conf" "$stage/pg_hba.conf"
  archive="$ROOT/data/previous-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 4)"
  cp -p "$ROOT/.env" "$HA/env.before-join"
  # The cluster contains the source server's database role password.
  { while IFS= read -r line; do
      case "$line" in POSTGRES_PASSWORD=*) printf 'POSTGRES_PASSWORD=%s\n' "$dbpass";; *) printf '%s\n' "$line";; esac
    done <"$ROOT/.env"; } >"$HA/env.new"
  validate_env "$HA/env.new"
  mv -- "$PGDATA" "$archive"
  if ! mv -- "$stage" "$PGDATA"; then mv -- "$archive" "$PGDATA"; die "切换数据库目录失败，已还原原目录"; fi
  mv -- "$HA/env.new" "$ROOT/.env"
  chmod 600 "$ROOT/.env"
  ha_save replication-password "$pass"
  unset pass dbpass
  ha_override standby
  dc up -d db
  waitdb
  [[ "$(ha_recovery)" == t ]] || { dc stop db; die "数据库不是备用状态，已停止"; }
  local i connected=0
  for ((i=0;i<30;i++)); do
    if [[ "$(ha_psql -At -c "SELECT count(*) FROM pg_stat_wal_receiver WHERE status='streaming';")" == 1 ]]; then connected=1; break; fi
    sleep 2
  done
  [[ "$connected" == 1 ]] || die "备用数据库尚未成功连接主库；应用保持停止，检查网络及日志"
  # Validate the copied application database credential over TCP.
  dc exec -T db sh -ec 'PGPASSWORD="$POSTGRES_PASSWORD" psql -h 127.0.0.1 -U joplin -d joplin -At -c "SELECT 1" >/dev/null'
  ha_set_role standby
  say "备用服务器已进入实时复制，Joplin 应用保持停止"
  say "原数据库保留于 $archive；确认复制和切换正常后再自行清理"
  ha_status
}
ha_fence(){
  managed
  local role id
  role=$(ha_role)
  [[ "$role" == primary || "$role" == fenced ]] || die "只有主服务器需要执行隔离"
  confirm "停止本机 Joplin 和 PostgreSQL，禁止自动启动；用于计划切换或安全隔离"
  ha_set_role fenced
  ha_container_no_restart
  ha_stop_app
  local lsn='' i remaining
  if [[ "$(ha_recovery 2>/dev/null || true)" == f ]]; then
    ha_psql -c 'CHECKPOINT;' >/dev/null
    lsn=$(ha_psql -At -c 'SELECT pg_current_wal_flush_lsn();')
    ha_save fence-lsn "$lsn"
    for ((i=0;i<30;i++)); do
      remaining=$(ha_psql -At -v "target=$lsn" <<'SQL'
SELECT count(*) FROM pg_stat_replication WHERE state='streaming' AND replay_lsn >= :'target'::pg_lsn;
SQL
)
      [[ "$remaining" != 0 ]] && break
      sleep 2
    done
    say "切换参考位置：$lsn；备用机提升前请核对回放位置"
    [[ "${remaining:-0}" != 0 ]] || say "警告：未确认备用机已追平，可能丢失尚未复制的数据"
  fi
  dc stop -t 120 db
  ha_override fenced
  say "本机已隔离；应用与数据库停止且禁止自动重启"
}
ha_promote(){
  managed
  local role rec mode target
  role=$(ha_role)
  [[ "$role" == standby || "$role" == promoting ]] || die "仅备用节点可以提升"
  [[ ! -e "$FROZEN" ]] || die "存在冻结标记"
  rec=$(ha_recovery)
  [[ "$rec" == t || ( "$role" == promoting && "$rec" == f ) ]] || die "数据库角色异常"
  ha_status
  say "必须先关闭旧主服务器的应用和数据库，或在宿主机/网络层可靠隔离旧主机。仅域名不可访问不能证明旧主已停。"
  if [[ "$rec" == t ]]; then
    [[ "$(ha_psql -At -c 'SELECT count(*) FROM pg_stat_wal_receiver;')" == 0 ]] || die "仍连接旧主数据库，请先隔离旧主并等待复制连接断开"
    printf '\n  1  计划切换（核对旧主输出的切换参考位置）\n  2  故障切换（旧主不可访问，可能丢失未复制事务）\n  0  返回\n'
    ask '请选择 [1/2/0]：'
    mode=$REPLY
    case "$mode" in
      1)
        ask '输入旧主隔离时显示的切换参考位置（例如 0/1234ABCD）：'
        target=$REPLY
        [[ "$target" =~ ^[0-9A-Fa-f]{1,8}/[0-9A-Fa-f]{1,8}$ ]] || die "位置格式不正确"
        [[ "$(ha_psql -At -v "target=$target" <<'SQL'
SELECT COALESCE(pg_last_wal_replay_lsn() >= :'target'::pg_lsn,false);
SQL
)" == t ]] || die "备用库尚未回放到目标位置，禁止计划切换";;
      2) say "异步复制无法保证零数据丢失，请核实旧主已在宿主机或网络层隔离";;
      0|'') return 0;;
      *) die "无效选项";;
    esac
  fi
  confirm "确认旧主已隔离，且已接受异步复制可能存在的少量数据丢失"
  ha_set_role promoting
  ha_container_no_restart
  ha_stop_app
  if [[ "$rec" == t ]]; then
    ha_psql -At -c 'SELECT pg_promote(true,60);' | grep -Fxq t || die "提升未确认成功，请重新检查数据库状态"
  fi
  [[ "$(ha_recovery)" == f ]] || die "数据库仍处于恢复模式"
  ha_load_inputs
  ha_install_hba "$HA_PEER"
  ha_set_role primary
  ha_override primary
  dc up -d db
  waitdb
  ha_app_start
  say "备用机已提升为主机，请将原域名/NPM 上游切换到本机"
  say "旧主机恢复后只能隔离并重新加入，不允许直接启动为主机；保留外部隔离直至重新加入完成"
}
ha_detach(){
  managed
  local role
  role=$(ha_role)
  [[ "$role" == primary ]] || die "仅当前可写主机可解除双机配置；备用机先保持隔离"
  [[ "$(ha_recovery)" == f ]] || die "数据库不是主库"
  [[ "$(ha_psql -At -c 'SELECT count(*) FROM pg_stat_replication;')" == 0 ]] || die "仍有备用机连接，请先停止备用机复制"
  confirm "确认另一台服务器已停止并隔离；解除本机双机配置会短暂停止服务"
  ha_stop_app
  ha_psql -c 'ALTER ROLE jp_replica NOLOGIN;' >/dev/null
  dc exec -T -u postgres db sh -ec '
    test -f "$PGDATA/pg_hba.conf.jp-original"
    cp "$PGDATA/pg_hba.conf.jp-original" "$PGDATA/pg_hba.conf"
  '
  ha_psql -c 'SELECT pg_reload_conf();' >/dev/null
  dc stop -t 120 db
  rm -f -- "$HA_OVERRIDE"
  dc up -d db
  waitdb
  [[ "$(ha_recovery)" == f ]] || die "解除后数据库角色异常"
  rm -f -- "$HA_ROLE" "$HA/replication-password" "$HA/local-ip" "$HA/peer-ip" "$HA/port" "$HA/fence-lsn"
  dc up -d app
  health
  say "已解除双机模式，本机恢复单机运行"
}
ha_start(){
  managed
  local role
  role=$(ha_role)
  case "$role" in
    single) [[ ! -e "$HA_OVERRIDE" ]] || die "存在未完成的双机配置，请先排查"; if [[ -e "$FROZEN" ]]; then activate; else dc up -d; health; fi;;
    primary) [[ ! -e "$FROZEN" ]] || die "存在冻结标记"; confirm "确认另一台服务器没有被提升为主库，且本机仍是唯一可写主库"; dc up -d db; waitdb; ha_app_start;;
    standby) ha_stop_app; dc up -d db; waitdb; [[ "$(ha_recovery)" == t ]] || { dc stop db; die "备用库角色异常，已停止"; }; say "备用数据库已启动，应用保持停止";;
    *) die "当前节点已隔离或切换未完成，禁止直接启动";;
  esac
}
ha_menu(){
  ha_status
  printf '\n  1  配置主服务器\n  2  配置备用服务器 / 旧主重新加入\n  3  查看复制状态及延迟\n  4  隔离当前主服务器（计划切换第一步）\n  5  提升备用服务器（计划或故障切换）\n  6  停止备用服务器复制\n  7  解除当前主服务器的双机配置\n  0  返回\n'
  ask '请选择 [1-7/0]：'
  case "$REPLY" in
    1) ha_primary;; 2) ha_join;; 3) ha_status;; 4) ha_fence;; 5) ha_promote;;
    6) [[ "$(ha_role)" == standby ]] || die "仅备用服务器支持此操作"; confirm "停止备用数据库，主库不受影响"; ha_stop_app; dc stop -t 120 db; say "已停止备用复制，选择主菜单启动服务即可继续";;
    7) ha_detach;; 0|'') return 0;; *) die "无效选项";;
  esac
}

helptext(){
cat <<'HELP'
jp install                      检查 Docker 环境、安装 PG16 与 Joplin
jp status / start / stop / logs   状态、启动、停止、日志
jp admin-manage                  查看管理员、修改登录账号/密码/昵称
jp backup / sync                 本地普通备份、重试异地上传
jp remote-config / remote-list   配置 rclone 异地存储、列出文件
jp download NAME                 下载指定异地备份
jp verify FILE             验证归档与校验和
jp test FILE               独立临时 PG 实际导入演练
jp freeze                        可选高级命令：停止应用并备份
jp restore FILE            新服务器空目录恢复、自动启动及备份
jp restore-menu                  交互式一键恢复（本地 / WebDAV）
jp activate                      兼容旧版冻结实例及故障恢复（高级命令）
jp update-app / update-db        先备份再升级 Joplin / PG16 小版本
jp upgrade-layout                旧版容器名、网络名、监听地址及端口迁移（保留数据库与账号）
jp prune                         校验最新备份后，仅保留一份（本地及已配置异地）
jp timer hourly|daily / timer-off  自动备份管理
jp verify/test/restore FILE OLD_KEY  仅兼容旧版加密备份
jp setup                         检查 Docker/Compose，补齐备份工具依赖
jp migrate-layout                自动迁移旧配置并恢复定时任务
jp ha                            双机同步管理
jp ha-status                     查看双机角色和复制状态
jp uninstall                     卸载 Joplin/PG16，可选彻底清理本地数据，保留 jp
jp help                          显示命令
HELP
}
# Interactive UI only: no remote version checks, no network requests at menu refresh.
ui_init(){
  UI_RESET= UI_BOLD= UI_CYAN= UI_GREEN= UI_YELLOW= UI_RED= UI_DIM=
  UI_WIDTH=80
  if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
    local rows cols
    if read -r rows cols < <(stty size 2>/dev/null) && [[ "$cols" =~ ^[0-9]+$ ]] && (( cols > 0 )); then UI_WIDTH=$cols; fi
    if [[ -z ${NO_COLOR+x} ]]; then
      UI_RESET=$'\033[0m'; UI_BOLD=$'\033[1m'; UI_CYAN=$'\033[36m'
      UI_GREEN=$'\033[32m'; UI_YELLOW=$'\033[33m'; UI_RED=$'\033[31m'; UI_DIM=$'\033[2m'
    fi
  fi
}
ui_rule(){
  local n=54
  (( UI_WIDTH < n )) && n=$UI_WIDTH
  printf '%s' "$UI_DIM"
  printf '%*s' "$n" '' | tr ' ' '-'
  printf '%s\n' "$UI_RESET"
}
ui_state(){
  case "$1" in
    running) printf '%s运行中%s' "$UI_GREEN" "$UI_RESET";;
    restarting) printf '%s重启中%s' "$UI_YELLOW" "$UI_RESET";;
    exited|dead|created|paused|removing) printf '%s未运行%s' "$UI_YELLOW" "$UI_RESET";;
    missing) printf '%s未创建%s' "$UI_DIM" "$UI_RESET";;
    *) printf '%s未知%s' "$UI_YELLOW" "$UI_RESET";;
  esac
}
ui_overview(){
  local app=missing db=missing rows svc st timer_state=unknown cycle= remote_state latest= last= uploaded=
  local -a files=()
  if command -v docker >/dev/null 2>&1 && rows=$(timeout 3 docker ps -a --filter label=com.docker.compose.project=joplin-managed --format '{{.Label "com.docker.compose.service"}}|{{.State}}' 2>/dev/null); then
    while IFS='|' read -r svc st; do
      case "$svc" in app) app=$st;; db) db=$st;; esac
    done <<< "$rows"
  else
    app=unknown; db=unknown
  fi
  printf '  Joplin     %s\n' "$(ui_state "$app")"
  printf '  PostgreSQL %s  %s16%s\n' "$(ui_state "$db")" "$UI_DIM" "$UI_RESET"
  if [[ -e "$FROZEN" ]]; then
    printf '  %s注意：服务处于冻结状态，启动前需检查恢复或升级是否完整%s\n' "$UI_RED" "$UI_RESET"
  fi
  if [[ -f "$ROOT/.env" ]]; then
    printf '  访问地址   %s\n' "$(val APP_BASE_URL)"
    printf '  监听地址   %s:%s\n' "$(val BIND_IP)" "$(val HOST_PORT)"
  else
    printf '  访问地址   %s尚未部署%s\n' "$UI_DIM" "$UI_RESET"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    timer_state=$(timeout 2 systemctl is-active joplin-backup.timer 2>/dev/null) || true
  fi
  case "$timer_state" in
    active)
      cycle=$(sed -n 's/^OnCalendar=//p' /etc/systemd/system/joplin-backup.timer 2>/dev/null | head -n 1) || true
      case "$cycle" in hourly) cycle=每小时;; daily) cycle=每天;; *) cycle=${cycle:-未知周期};; esac
      timer_state="${UI_GREEN}已启用$UI_RESET · $cycle";;
    inactive|failed|unknown|activating|deactivating) timer_state="${UI_YELLOW}未运行$UI_RESET";;
    *) timer_state="${UI_DIM}状态未知$UI_RESET";;
  esac
  if [[ -s "$REMOTE" ]]; then remote_state="${UI_GREEN}已配置$UI_RESET"; else remote_state="${UI_YELLOW}未配置$UI_RESET"; fi
  printf '  自动备份   %s\n' "$timer_state"
  printf '  备份保留   最新一份（验证成功后清理）\n'
  printf '  异地备份   %s\n' "$remote_state"
  printf '  备份格式   普通压缩包（无需私钥）\n'
  case "$(ha_role)" in single) printf '  双机角色   单机\n';; primary) printf '  双机角色   主服务器\n';; standby) printf '  双机角色   备用服务器\n';; *) printf '  双机角色   已隔离 / 切换未完成\n';; esac
  mapfile -t files < <(backup_files "$BACK")
  if (( ${#files[@]} > 0 )); then
    latest=${files[${#files[@]}-1]}
    last=$(stat -c '%y' "$latest" 2>/dev/null) || last=未知
    last=${last:0:19}
    if [[ -f "$latest.uploaded" ]]; then uploaded=' · 有上传记录'; else uploaded=' · 未记录上传'; fi
    printf '  最近备份   %s%s\n' "$last" "$uploaded"
  else
    printf '  最近备份   %s暂无%s\n' "$UI_DIM" "$UI_RESET"
  fi
}
ui_section(){ printf '\n  %s%s%s\n' "$UI_BOLD$UI_CYAN" "$1" "$UI_RESET"; }
ui_option(){ printf '  %s%s%s  %s\n' "$UI_CYAN" "$1" "$UI_RESET" "$2"; }
ui_pair(){
  if (( $# < 4 || UI_WIDTH < 72 )); then
    ui_option "$1" "$2"
    if (( $# >= 4 )); then ui_option "$3" "$4"; fi
  else
    # The labels below contain ASCII and CJK characters; account for display width.
    local LC_ALL=C.UTF-8 chars bytes pad
    chars=${#2}
    LC_ALL=C
    bytes=${#2}
    pad=$(( 36 - 6 - (chars + bytes)/2 ))
    (( pad > 0 )) || pad=2
    printf '  %s%s%s  %s%*s%s%s%s  %s\n' "$UI_CYAN" "$1" "$UI_RESET" "$2" "$pad" '' "$UI_CYAN" "$3" "$UI_RESET" "$4"
  fi
}
ui_render(){
  if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then printf '\033[2J\033[H'; fi
  printf '\n  %sJoplin Server 管理面板%s  %sv%s%s\n' "$UI_BOLD$UI_CYAN" "$UI_RESET" "$UI_DIM" "$VERSION" "$UI_RESET"
  ui_rule
  ui_overview
  ui_rule
  ui_section '服务管理'
  ui_pair 01 安装部署 02 查看详细状态
  ui_pair 03 启动服务 04 停止服务
  ui_option 05 查看运行日志
  ui_section '备份与恢复'
  ui_pair 06 立即备份 07 一键恢复备份
  ui_pair 08 自动备份管理 09 WebDAV配置
  ui_pair 10 查看异地备份 11 重试异地上传
  ui_option 12 查看本地备份
  ui_section '系统维护'
  ui_pair 13 '更新 Joplin' 14 '更新 PostgreSQL 16'
  ui_pair 15 管理员账号管理 16 更新部署参数
  ui_pair 17 卸载程序 18 双机同步管理
  printf '\n'
  ui_rule
  ui_option 00 退出管理
  printf '\n'
}
ui_local_files(){
  local f i=0
  local -a files=()
  mapfile -t files < <(backup_files "$BACK")
  if (( ${#files[@]} == 0 )); then return 0; fi
  printf '\n  %s最近本地备份（最多显示 6 份）%s\n' "$UI_CYAN" "$UI_RESET"
  for ((i=${#files[@]}-1;i>=0 && i>=${#files[@]}-6;i--)); do
    f=${files[i]}
    printf '  %s\n' "$(basename "$f")"
  done
  printf '\n'
}
menu(){
  local cmd arg rc
  while true; do
    ui_init
    ui_render
    printf '  %s请选择操作 [00-18]：%s' "$UI_BOLD$UI_CYAN" "$UI_RESET"
    read -r REPLY || return 0
    cmd= arg= rc=0
    case "$REPLY" in
      01|1) cmd=install;; 02|2) cmd=status;; 03|3) cmd=start;; 04|4) cmd=stop;; 05|5) cmd=logs;;
      06|6) cmd=backup;; 07|7) cmd=restore-menu;; 08|8) cmd=timer-menu;; 09|9) cmd=remote-config;;
      10) cmd=remote-list;; 11) cmd=sync;; 12) cmd=local-list;;
      13) cmd=update-app;; 14) cmd=update-db;; 15) cmd=admin-manage;; 16) cmd=upgrade-layout;; 17) cmd=uninstall;; 18) cmd=ha;;
      00|0|q|Q) return 0;;
      *) printf '  %s无效选项，请重新输入。%s\n' "$UI_YELLOW" "$UI_RESET"; read -r -p '  按回车返回菜单…' REPLY || return 0; continue;;
    esac
    printf '\n'
    case "$cmd" in
      timer-menu)
        printf '  1  每小时备份\n  2  每天备份\n  3  关闭自动备份\n  0  返回\n'
        ask "请选择 [1/2/3/0]："
        case "$REPLY" in
          1) "$SELF" timer hourly || rc=$?;;
          2) "$SELF" timer daily || rc=$?;;
          3) "$SELF" timer-off || rc=$?;;
          *) continue;;
        esac;;
      *) "$SELF" "$cmd" || rc=$?;;
    esac
    printf '\n'
    if (( rc == 0 )); then printf '  %s操作结束%s\n' "$UI_GREEN" "$UI_RESET"; else printf '  %s操作未完成（退出码 %s），请查看上方提示。%s\n' "$UI_YELLOW" "$rc" "$UI_RESET"; fi
    read -r -p '  按回车返回菜单…' REPLY || return 0
  done
}
cmd=${1:-menu}
shift || true
# Serialize all commands; the menu migrates first, then releases the lock.
[[ ! -L "$STATE/operation.lock" ]] || die "运行锁路径异常"
exec 9>"$STATE/operation.lock"
flock -w 60 9 || die "另一项操作进行中，请稍后重试"
if [[ -d "$LEGACY_STATE" ]]; then
  [[ ! -L "$LEGACY_STATE" && ! -L "$LEGACY_STATE/operation.lock" ]] || die "旧运行锁路径异常"
  exec 8>"$LEGACY_STATE/operation.lock"
  flock -w 60 8 || die "旧版本操作尚未结束，请稍后重试"
fi
copy_legacy
timer_capture_legacy
case "$cmd" in
  uninstall|timer|timer-off|scheduled) ;;
  *) timer_reconcile;;
esac
if [[ "$cmd" == menu ]]; then
  exec 8>&- 9>&-
  menu
  exit
fi
case "$cmd" in
  setup) setup;;
  migrate-layout) say "持久化配置和数据目录检查完成：$ROOT";;
  install) ha_single; install_app;;
  status) status;;
  start) ha_start;;
  stop) need; dc stop;;
  logs) need; dc logs --tail=150;;
  admin-manage|admin-password) ha_writer; admin_manage;;
  backup) ha_writer; backup;;
  scheduled) if [[ -e "$FROZEN" || "$(ha_role)" != single && "$(ha_role)" != primary ]]; then say "冻结或备用节点跳过定时备份"; else ha_writer; backup; fi;;
  sync) ha_writer; sync_remote;;
  remote-config) ha_writer; if ! command -v rclone >/dev/null 2>&1; then apt-get update; apt-get install -y --no-install-recommends rclone; fi; remote_config;;
  remote-list) rcl lsf "$(remote_value)";;
  download) download "$@";;
  verify) [[ $# -ge 1 ]] || die "缺少文件"; unpack "$@";;
  test) [[ $# -ge 1 ]] || die "缺少文件"; test_restore "$@";;
  freeze) ha_single; freeze;;
  restore) ha_single; restore "$@";;
  restore-menu) ha_single; restore_menu;;
  activate) ha_single; activate;;
  update-app) ha_single; update_app;;
  update-db) ha_single; update_db;;
  upgrade-layout) ha_single; upgrade_layout;;
  uninstall) ha_single; uninstall_app;;
  prune) ha_writer; prune_local "$@";;
  timer) need; timer "${1:-hourly}";;
  timer-off) timer_off;;
  local-list) ui_init; ui_local_files;;
  ha) ha_menu;;
  ha-status) ha_status;;
  help|-h|--help) helptext;;
  *) helptext; die "未知命令";;
esac
