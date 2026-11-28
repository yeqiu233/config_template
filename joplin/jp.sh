#!/usr/bin/env bash
# Joplin Manager v1.0.13 - Debian/Ubuntu, single-node disaster recovery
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
UNIT_DIR=$STATE/systemd
UNIT_LINK_DIR=/etc/systemd/system
TMP=
TEST_CONTAINER=
RESTORE_STAGE=
VERSION=1.0.13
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
dc(){ env -u APP_IMAGE -u PG_IMAGE -u APP_BASE_URL -u BIND_IP -u HOST_PORT -u POSTGRES_PASSWORD -u DEFAULT_ADMIN_PASSWORD docker compose --project-name joplin-managed --project-directory "$ROOT" --env-file "$ROOT/.env" -f "$ROOT/compose.yaml" "$@"; }
val(){ sed -n "s/^$1=//p" "$ROOT/.env"; }
need(){ [[ -f "$ROOT/.env" && -f "$ROOT/compose.yaml" ]] || die "尚未安装或恢复"; }
prepare_dirs(){
  [[ ! -L "$ROOT" && ! -L "$BACK" && ! -L "$KEYDIR" && ! -L "$STATE" ]] || die "拒绝使用符号链接目录"
  mkdir -p "$BACK" "$KEYDIR" "$STATE"
  chmod 700 "$ROOT" "$BACK" "$KEYDIR" "$STATE"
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
          identity.txt) target=$KEY;;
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
  for pkg in ca-certificates curl openssl age rclone python3 util-linux; do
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
keygen(){
  prepare_dirs
  if [[ ! -f "$KEY" ]]; then
    age-keygen -o "$KEY"
    chmod 600 "$KEY"
    say "必须将 $KEY 私钥另存至独立设备或密码管理器；丢失私钥无法恢复。不要上传 GitHub 或与备份放在一起。"
  fi
}
keyimport(){
  [[ $# == 1 && -f "$1" ]] || die "用法 jp key-import /path/identity.txt"
  age-keygen -y "$1" >/dev/null
  prepare_dirs
  if [[ -f "$KEY" ]]; then
    cmp -s "$1" "$KEY" || die "已有不同私钥；不覆盖。恢复可传入指定私钥，或先安全归档现有私钥"
  else
    install -m 600 "$1" "$KEY"
  fi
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
Description=Joplin 加密数据库备份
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
  if [[ -d "$BACK" && -n $(find "$BACK" -maxdepth 1 -name 'joplin-*.tar.gz.age' -print -quit) ]]; then
    die "发现已有备份；请使用 jp restore 恢复，避免误初始化"
  fi
  keygen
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
  say "请立即配置 HTTPS、异地备份与私钥离线保管。"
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
backup_name(){ [[ "$1" =~ ^joplin-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.tar\.gz\.age$ ]]; }
latest_local(){
  local f name newest=
  [[ -d "$BACK" ]] || return 1
  while IFS= read -r name; do
    backup_name "$name" || continue
    f="$BACK/$name"
    [[ -f "$f" && ! -L "$f" ]] || continue
    newest=$f
  done < <(find "$BACK" -maxdepth 1 -type f -name 'joplin-*.tar.gz.age' -printf '%f\n' | LC_ALL=C sort)
  [[ -n "$newest" ]] || return 1
  printf '%s\n' "$newest"
}
check_local_retention(){
  local keep=$1 name f dir
  name=$(basename "$keep")
  backup_name "$name" || die "非法备份文件名"
  [[ -f "$keep" && ! -L "$keep" && "$keep" == "$BACK/$name" ]] || die "当前备份不存在或不在备份目录"
  local -a dirs=("$BACK")
  for dir in "${dirs[@]}"; do
    for f in "$dir"/joplin-*.tar.gz.age; do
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
    for f in "$dir"/joplin-*.tar.gz.age; do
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
sync_remote(){
  local f r name
  r=$(remote_value)
  if [[ $# -gt 0 ]]; then f=$1; else f=$(latest_local) || { say "尚无本地备份，未执行异地清理"; return 0; }; fi
  check_local_retention "$f"
  [[ -f "$KEY" ]] || die "缺少原始解密私钥，拒绝清理旧备份"
  if [[ $# -eq 0 ]]; then
    unpack "$f" "$KEY"
    rm -rf -- "$TMP"; TMP=
  else
    age -d -i "$KEY" "$f" >/dev/null || die "当前备份解密验证失败，旧备份保留"
  fi
  name=$(basename "$f")
  remote_retention_list "$r" "$name" >/dev/null || die "异地保留检查失败，旧备份保留"
  # Always re-read and hash the retained snapshot, even if uploaded previously.
  ( upload "$f" ) || die "新备份上传或回读校验失败，旧备份保留；下次备份或 jp sync 重试"
  prune_remote_except "$r" "$name"
  prune_local_except "$f"
}
backup(){
  managed
  [[ -f "$KEY" ]] || die "缺少 age 私钥，禁止自动生成不同密钥"
  local recipient name out
  recipient=$(age-keygen -y "$KEY")
  temp
  dc exec -T db pg_dump -U joplin -d joplin -Fc --no-owner --no-acl >"$TMP/database.dump"
  [[ -s "$TMP/database.dump" ]] || die "空数据库备份"
  dc exec -T db pg_restore --list <"$TMP/database.dump" >/dev/null
  cp "$ROOT/.env" "$TMP/.env"
  cp "$ROOT/compose.yaml" "$TMP/compose.yaml"
  printf 'format=1\nmanager=%s\npg_major=16\ncreated_utc=%s\n' "$VERSION" "$(date -u +%FT%TZ)" >"$TMP/manifest"
  (cd "$TMP"; sha256sum .env compose.yaml database.dump manifest >SHA256SUMS)
  name="joplin-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 4).tar.gz.age"
  out="$BACK/$name"
  tar -C "$TMP" -czf - .env compose.yaml database.dump manifest SHA256SUMS | age -r "$recipient" -o "$TMP/encrypted"
  age -d -i "$KEY" "$TMP/encrypted" >/dev/null
  mv "$TMP/encrypted" "$out"
  sync -f "$out"
  rm -rf "$TMP"; TMP=
  say "本地备份成功：$out"
  if [[ -s "$REMOTE" ]]; then
    sync_remote "$out"
  else
    prune_local_except "$out"
    say "警告：未配置异地备份，服务器失联时本地备份可能无法访问"
  fi
}
unpack(){
  [[ $# == 2 && -f "$1" && -f "$2" ]] || die "需要备份文件和 age 私钥"
  temp
  age -d -i "$2" -o "$TMP/archive.tar.gz" "$1"
  python3 - "$TMP" <<'PY'
import sys,tarfile,shutil,os
from pathlib import Path
d=Path(sys.argv[1]); allowed={".env","compose.yaml","database.dump","manifest","SHA256SUMS"}
with tarfile.open(d/"archive.tar.gz","r:gz") as t:
    seen=set()
    for m in t:
        if m.name not in allowed or m.name in seen or not m.isfile(): raise SystemExit("Unsafe archive")
        seen.add(m.name)
        with t.extractfile(m) as src, open(d/m.name,"xb") as dst: shutil.copyfileobj(src,dst)
        os.chmod(d/m.name,0o600)
    if seen!=allowed: raise SystemExit("Incomplete archive")
PY
  # Recompute expected checksums rather than accepting paths supplied by an archive.
  (cd "$TMP"; sha256sum .env compose.yaml database.dump manifest >computed; cmp -s SHA256SUMS computed)
  grep -qx 'format=1' "$TMP/manifest"
  grep -qx 'pg_major=16' "$TMP/manifest"
  validate_env "$TMP/.env"
  known_compose "$TMP/compose.yaml" || die "未知 Compose 模板"
  say "加密认证、归档结构、配置与 SHA256 校验通过"
}
test_restore(){
  unpack "$1" "${2:-$KEY}"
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
  [[ $# -ge 1 ]] || die "用法 jp restore FILE [KEY]"
  setup
  fresh_containers
  unpack "$1" "${2:-$KEY}"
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
  keyimport "${2:-$KEY}"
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
  if [[ ! -f "$KEY" ]]; then
    ask "请输入旧服务器解密私钥的完整路径（回车取消）："
    [[ -n "$REPLY" ]] || return 0
    identity=$REPLY
  fi
  restore "$file" "$identity"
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
  [[ -f "$KEY" ]] || die "缺少解密私钥"
  unpack "$f" "$KEY"
  rm -rf -- "$TMP"; TMP=
  confirm "仅保留最新完整备份；若配置异地备份，校验上传后同时清理异地旧备份"
  if [[ -s "$REMOTE" ]]; then sync_remote "$f"; else prune_local_except "$f"; fi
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
  [[ $# == 1 && "$1" =~ ^joplin-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.tar\.gz\.age$ ]] || die "用法 jp download 备份文件名"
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
  printf '%s\n' '  1  卸载服务，保留本地备份、解密私钥（推荐）' '  2  完全清理本地数据、备份、私钥和管理配置' '  0  取消'
  ask "请选择 [1/2/0]："; mode=$REPLY
  case "$mode" in
    1) confirm "数据库和服务将被永久删除；确认已有可恢复备份，或无需这些数据";;
    2)
      say "完全清理将永久删除本地所有笔记数据库、备份、解密私钥、WebDAV 凭据及旧版备份。"
      say "WebDAV 加密备份如果没有独立保存的私钥，将无法恢复。"
      printf '\n  请确认已独立保存可恢复的备份和私钥，或明确不再需要数据。\n  999  确认彻底删除（不可恢复）\n  0    取消操作（默认）\n'
      ask "请选择 [999/0]："
      [[ "$REPLY" == 999 || "$REPLY" == '彻底删除' || "$REPLY" == 'DELETE JOPLIN' ]] || die "已取消";;
    *) say "已取消"; return 0;;
  esac
  if [[ "$mode" == 1 ]]; then
    copy_legacy
    if [[ -f "$LEGACY_KEY" && ! -f "$KEY" ]]; then
      prepare_dirs
      install -m 600 "$LEGACY_KEY" "$KEY"
    fi
  fi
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
    say "已保留本地备份及解密私钥；恢复时重新配置 WebDAV。"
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
  ls -lt "$BACK"/joplin-*.tar.gz.age 2>/dev/null | head -n 10 || true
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

helptext(){
cat <<'HELP'
jp install                      检查 Docker 环境、安装 PG16 与 Joplin
jp status / start / stop / logs   状态、启动、停止、日志
jp admin-manage                  查看管理员、修改登录账号/密码/昵称
jp backup / sync                 本地加密备份、重试异地上传
jp remote-config / remote-list   配置 rclone 异地存储、列出文件
jp download NAME                 下载指定异地备份
jp verify FILE [KEY]             验证归档与校验和
jp test FILE [KEY]               独立临时 PG 实际导入演练
jp freeze                        可选高级命令：停止应用并备份
jp restore FILE [KEY]            新服务器空目录恢复、自动启动及备份
jp restore-menu                  交互式一键恢复（本地 / WebDAV）
jp activate                      兼容旧版冻结实例及故障恢复（高级命令）
jp update-app / update-db        先备份再升级 Joplin / PG16 小版本
jp upgrade-layout                旧版容器名、网络名、监听地址及端口迁移（保留数据库与账号）
jp prune                         校验最新备份后，仅保留一份（本地及已配置异地）
jp timer hourly|daily / timer-off  自动备份管理
jp key-import KEY                导入原始 age 私钥（不覆盖）
jp setup                         检查 Docker/Compose，补齐备份工具依赖
jp migrate-layout                自动迁移旧配置并恢复定时任务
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
  local app=missing db=missing rows svc st timer_state=unknown cycle= remote_state key_state latest= last= uploaded=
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
  if [[ -f "$KEY" || -f "$LEGACY_KEY" ]]; then key_state="${UI_GREEN}已存在$UI_RESET"; else key_state="${UI_YELLOW}未找到$UI_RESET"; fi
  printf '  自动备份   %s\n' "$timer_state"
  printf '  备份保留   最新一份（验证成功后清理）\n'
  printf '  异地备份   %s    解密私钥  %s\n' "$remote_state" "$key_state"
  shopt -s nullglob
  files=("$BACK"/joplin-*.tar.gz.age)
  if (( ${#files[@]} == 0 )); then files=("$LEGACY_BACK"/joplin-*.tar.gz.age); fi
  shopt -u nullglob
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
  ui_option 12 解密私钥管理
  ui_section '系统维护'
  ui_pair 13 '更新 Joplin' 14 '更新 PostgreSQL 16'
  ui_pair 15 管理员账号管理 16 更新部署参数
  ui_option 17 卸载程序
  printf '\n'
  ui_rule
  ui_option 00 退出管理
  printf '\n'
}
ui_local_files(){
  local f i=0
  local -a files=()
  shopt -s nullglob
  files=("$BACK"/joplin-*.tar.gz.age)
  shopt -u nullglob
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
    printf '  %s请选择操作 [00-17]：%s' "$UI_BOLD$UI_CYAN" "$UI_RESET"
    read -r REPLY || return 0
    cmd= arg= rc=0
    case "$REPLY" in
      01|1) cmd=install;; 02|2) cmd=status;; 03|3) cmd=start;; 04|4) cmd=stop;; 05|5) cmd=logs;;
      06|6) cmd=backup;; 07|7) cmd=restore-menu;; 08|8) cmd=timer-menu;; 09|9) cmd=remote-config;;
      10) cmd=remote-list;; 11) cmd=sync;; 12) cmd=key-menu;;
      13) cmd=update-app;; 14) cmd=update-db;; 15) cmd=admin-manage;; 16) cmd=upgrade-layout;; 17) cmd=uninstall;;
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
      key-menu)
        printf '  1  查看私钥保存位置\n  2  导入解密私钥\n  0  返回\n'
        ask "请选择 [1/2/0]："
        case "$REPLY" in
          1)
            if [[ -f "$KEY" ]]; then
              say "私钥路径：$KEY"
              say "请通过安全渠道将私钥另存至独立设备，不要与加密备份一起上传"
            elif [[ -f "$LEGACY_KEY" ]]; then
              say "旧版私钥路径：$LEGACY_KEY；请独立安全保存"
            else
              say "尚无私钥；可选择导入旧服务器私钥"
            fi;;
          2)
            ask "解密私钥完整路径（回车取消）："
            [[ -n "$REPLY" ]] || continue
            "$SELF" key-import "$REPLY" || rc=$?;;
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
  install) install_app;;
  status) status;;
  start) managed; if [[ -e "$FROZEN" ]]; then activate; else dc up -d; health; fi;;
  stop) need; dc stop;;
  logs) need; dc logs --tail=150;;
  admin-manage|admin-password) admin_manage;;
  backup) backup;;
  scheduled) if [[ -e "$FROZEN" ]]; then say "冻结期间跳过定时备份"; else backup; fi;;
  sync) sync_remote;;
  remote-config) if ! command -v rclone >/dev/null 2>&1; then apt-get update; apt-get install -y --no-install-recommends rclone; fi; remote_config;;
  remote-list) rcl lsf "$(remote_value)";;
  download) download "$@";;
  verify) [[ $# -ge 1 ]] || die "缺少文件"; unpack "$1" "${2:-$KEY}";;
  test) [[ $# -ge 1 ]] || die "缺少文件"; test_restore "$@";;
  freeze) freeze;;
  restore) restore "$@";;
  restore-menu) restore_menu;;
  activate) activate;;
  update-app) update_app;;
  update-db) update_db;;
  upgrade-layout) upgrade_layout;;
  uninstall) uninstall_app;;
  prune) prune_local "$@";;
  timer) need; timer "${1:-hourly}";;
  timer-off) timer_off;;
  key-import) if ! command -v age-keygen >/dev/null 2>&1; then apt-get update; apt-get install -y --no-install-recommends age; fi; keyimport "$@";;
  help|-h|--help) helptext;;
  *) helptext; die "未知命令";;
esac
