#!/usr/bin/env bash
# WebDAV 备份管理。安装命令见 Linux/README.md。
set -o pipefail
umask 077
BIN=/usr/local/bin/wdb
STATE=/etc/webdav-backup
CONFIG=$STATE/config
LOG_FILE=/var/log/webdav_backup.log
CHECK_INTERVAL=30
MAX_CHECK_COUNT=3
CONNECT_TIMEOUT=10
REQUEST_TIMEOUT=60

die() { echo "$*" >&2; exit 1; }

install_tool() {
    local tmp
    mkdir -p /usr/local/bin || exit 1
    if [[ -e $BIN ]] && ! grep -qxF '# WebDAV 备份管理。安装命令见 Linux/README.md。' "$BIN"; then
        die "$BIN 已被其他程序占用"
    fi
    tmp=$(mktemp "$BIN.XXXXXX") || exit 1
    if ! cat -- "${BASH_SOURCE[0]}" > "$tmp" || ! bash -n "$tmp" ||
       ! chmod 755 "$tmp" || ! mv -fT "$tmp" "$BIN"; then
        rm -f "$tmp"
        die "安装失败"
    fi
    echo "已安装 $BIN，输入 wdb 打开菜单"
    if [[ -f $CONFIG ]]; then
        echo "已保留原配置"
    else
        configure
    fi
}

valid_url() {
    local url=$1
    [[ $url =~ ^https?://[^/@[:space:]]+/[^/]+(/[^/]+)*$ &&
       $url != *'?'* && $url != *'#'* && $url != *'\'* &&
       $url != *[[:cntrl:]]* && $url != *%* &&
       ! $url =~ /\.\.?(/|$) ]]
}

configure() {
    local dir choice tmp
    echo "请输入完整目标地址，中文和空格请直接输入，父目录需已存在。"
    IFS= read -r -p 'WebDAV 地址：' WEBDAV_URL || exit 1
    WEBDAV_URL=${WEBDAV_URL%/}
    valid_url "$WEBDAV_URL" || die "地址无效，请填写专用子目录，不要使用 URL 编码"
    [[ $WEBDAV_URL != http://* ]] || echo '注意，HTTP 明文传输账号和文件，请仅在可信网络使用。'
    IFS= read -r -p '账号：' USERNAME || exit 1
    IFS= read -rs -p '密码（不回显）：' PASSWORD || exit 1
    echo
    [[ -n $USERNAME && $USERNAME != *:* && -n $PASSWORD ]] || die '账号或密码无效'
    read -r -p '模式 1. 压缩上传  2. 直接上传 [1]：' choice || exit 1
    case ${choice:-1} in
        1) BACKUP_MODE=compressed ;;
        2) BACKUP_MODE=direct ;;
        *) die '模式无效' ;;
    esac
    BACKUP_DIRS=()
    echo '逐行输入本地目录，空行结束。直接上传时多个源目录的内容会合并，同名文件可能覆盖。'
    while true; do
        IFS= read -r -p '绝对路径：' dir || exit 1
        [[ -n $dir ]] || break
        [[ $dir == /* && -d $dir ]] || die '目录不存在或不是绝对路径'
        dir=$(realpath -e -- "$dir") || exit 1
        [[ $dir != / && $STATE != "$dir" && $STATE != "$dir/"* ]] || die '不能备份根目录或包含备份密码的目录'
        BACKUP_DIRS+=("$dir")
    done
    (( ${#BACKUP_DIRS[@]} )) || die '至少需要一个目录'
    POLICY=keep
    echo "默认每次新建时间目录，保留旧备份。若选择清空，每次都会先删除 $WEBDAV_URL 下的全部内容，上传失败也无法恢复。"
    read -r -p '输入 DELETE 启用每次清空，回车保留旧备份：' choice || exit 1
    if [[ $choice == DELETE ]]; then
        [[ $WEBDAV_URL =~ ^https?://[^/]+/[^/]+/.+ ]] || die '禁止清空顶层目录'
        POLICY=replace
    fi
    tmp=$(mktemp "$STATE/config.XXXXXX") || exit 1
    printf '%s\n' "$WEBDAV_URL" "$USERNAME" "$PASSWORD" "$BACKUP_MODE" "$POLICY" "${BACKUP_DIRS[@]}" > "$tmp" &&
        mv -fT "$tmp" "$CONFIG" || die '保存配置失败'
    echo "配置已保存。输入 wdb check 检查连接，wdb run 执行备份。"
}

load_config() {
    local -a rows
    mapfile -t rows < "$CONFIG" || die '请先执行 wdb config'
    WEBDAV_URL=${rows[0]}
    USERNAME=${rows[1]}
    PASSWORD=${rows[2]}
    BACKUP_MODE=${rows[3]}
    POLICY=${rows[4]}
    BACKUP_DIRS=("${rows[@]:5}")
    valid_url "$WEBDAV_URL" || die '目标地址无效'
    case $POLICY in
        keep) ;;
        replace) [[ $WEBDAV_URL =~ ^https?://[^/]+/[^/]+/.+ ]] || die '禁止清空顶层目录' ;;
        *) die '配置无效' ;;
    esac
    TARGET_MISSING=no
    WEBDAV_URL=${WEBDAV_URL// /%20}
}

# 通过标准输入传递凭据，避免密码出现在进程参数中。
dav_curl() {
    local auth="$USERNAME:$PASSWORD"
    auth=${auth//\\/\\\\}
    auth=${auth//\"/\\\"}
    curl -q --config - "$@" <<< "user = \"$auth\""
}


# ============================================================
# 日志函数
# ============================================================

log() {
    local message

    message="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$message" | tee -a "$LOG_FILE"
}


# ============================================================
# 初始化日志
# ============================================================

init_log() {
    if ! touch "$LOG_FILE" 2>/dev/null; then
        echo "无法创建日志文件：$LOG_FILE"
        echo "请检查脚本所在目录是否具有写入权限"
        exit 1
    fi
}


# ============================================================
# curl 退出码中文解释
# ============================================================

get_curl_error_message() {
    local curl_code="$1"

    case "$curl_code" in
        1)
            echo "请求使用了当前 curl 不支持的协议"
            ;;
        3)
            echo "WebDAV 地址格式错误，请检查 URL 或文件名"
            ;;
        5)
            echo "无法解析代理服务器地址"
            ;;
        6)
            echo "无法解析服务器域名，请检查 DNS 或服务器地址"
            ;;
        7)
            echo "无法连接到 WebDAV 服务器，请检查服务器是否启动、IP、端口和防火墙"
            ;;
        18)
            echo "服务器返回的数据不完整，连接可能被中途断开"
            ;;
        23)
            echo "本地文件写入失败，请检查磁盘空间和目录权限"
            ;;
        26)
            echo "无法读取本地上传文件，请检查文件是否存在以及读取权限"
            ;;
        28)
            echo "连接或请求超时，服务器或网络在规定时间内没有响应"
            ;;
        35)
            echo "SSL/TLS 加密连接失败，请检查 HTTPS 配置和协议版本"
            ;;
        47)
            echo "服务器重定向次数过多，请检查 WebDAV 地址"
            ;;
        52)
            echo "服务器已建立连接，但没有返回任何数据"
            ;;
        55)
            echo "向服务器发送数据失败，网络连接可能已中断"
            ;;
        56)
            echo "从服务器接收数据失败，网络连接可能已中断"
            ;;
        60)
            echo "HTTPS 证书验证失败，请检查服务器证书"
            ;;
        *)
            echo "curl 请求执行失败，未知通信错误"
            ;;
    esac
}


# ============================================================
# HTTP 状态码中文解释
# ============================================================

get_http_status_message() {
    local http_code="$1"

    case "$http_code" in
        200)
            echo "请求处理成功"
            ;;
        201)
            echo "目录或文件创建成功"
            ;;
        202)
            echo "服务器已接受请求，正在处理"
            ;;
        204)
            echo "请求处理成功，服务器没有返回正文"
            ;;
        207)
            echo "WebDAV 目录访问正常"
            ;;
        301|302|307|308)
            echo "WebDAV 地址发生跳转，请检查最终访问地址"
            ;;
        400)
            echo "请求格式错误，可能是 WebDAV 地址或请求参数有误"
            ;;
        401)
            echo "账号或密码错误，WebDAV 身份认证失败"
            ;;
        403)
            echo "服务器拒绝访问，账号可能没有目录访问、删除或上传权限"
            ;;
        404)
            echo "WebDAV 服务器可以连接，但目标目录或文件不存在"
            ;;
        405)
            echo "服务器不支持当前 WebDAV 操作，或者目标目录已经存在"
            ;;
        408)
            echo "服务器等待请求超时，当前网络或服务器响应过慢"
            ;;
        409)
            echo "目标目录的上级目录不存在，无法创建或上传"
            ;;
        413)
            echo "上传文件过大，超过服务器允许的文件大小限制"
            ;;
        423)
            echo "目标目录或文件已被锁定，当前无法修改"
            ;;
        429)
            echo "请求过于频繁，服务器或云盘账号触发了访问限流"
            ;;
        500)
            echo "WebDAV 服务器内部发生错误"
            ;;
        501)
            echo "服务器不支持当前 WebDAV 功能"
            ;;
        502)
            echo "WebDAV 网关或上游云盘连接异常"
            ;;
        503)
            echo "WebDAV 服务暂时不可用，可能正在维护或负载过高"
            ;;
        504)
            echo "WebDAV 网关等待上游云盘响应超时"
            ;;
        507)
            echo "WebDAV 或云盘存储空间不足，无法继续上传"
            ;;
        000|"")
            echo "没有收到服务器响应，请检查网络、IP、端口和服务器运行状态"
            ;;
        *)
            echo "服务器返回了未识别的异常响应"
            ;;
    esac
}


# ============================================================
# 输出 curl/HTTP 错误
# ============================================================

log_curl_error() {
    local operation="$1"
    local curl_code="$2"
    local reason

    reason=$(get_curl_error_message "$curl_code")
    log "${operation}失败：${reason}（curl退出码：${curl_code}）"
}

log_http_error() {
    local operation="$1"
    local http_code="$2"
    local reason

    reason=$(get_http_status_message "$http_code")
    log "${operation}失败：${reason}（HTTP状态码：${http_code:-000}）"
}


# ============================================================
# URL 路径片段编码
# 只编码文件名或单级目录名，避免空格、中文和特殊符号导致 URL 错误
# ============================================================

urlencode_segment() {
    local input="$1"
    local output=""
    local char
    local hex
    local i

    LC_ALL=C

    for ((i = 0; i < ${#input}; i++)); do
        char="${input:i:1}"

        case "$char" in
            [a-zA-Z0-9.~_-])
                output+="$char"
                ;;
            *)
                printf -v hex '%02X' "'$char"
                output+="%${hex}"
                ;;
        esac
    done

    printf '%s' "$output"
}


# ============================================================
# 配置及本地源目录检查
# ============================================================

validate_configuration() {
    case "$BACKUP_MODE" in
        compressed|direct)
            ;;
        *)
            log "未知备份模式：$BACKUP_MODE"
            log "BACKUP_MODE 只能设置为 compressed 或 direct"
            return 1
            ;;
    esac

    if [ -z "$WEBDAV_URL" ] || [ -z "$USERNAME" ] || [ -z "$PASSWORD" ]; then
        log "WebDAV 地址、账号或密码为空，请先完成配置"
        return 1
    fi

    if [ "${#BACKUP_DIRS[@]}" -eq 0 ]; then
        log "没有配置任何本地备份目录"
        return 1
    fi

    return 0
}

has_valid_source_directory() {
    local dir
    for dir in "${BACKUP_DIRS[@]}"; do
        if [[ ! -d $dir || ! -r $dir || ! -x $dir || $(realpath -e -- "$dir") != "$dir" ]]; then
            log "本地源目录不存在、不可读或路径已变化：$dir"
            return 1
        fi
    done
    return 0
}


# ============================================================
# 依赖检查与安装
# ============================================================

install_package() {
    local package_name="$1"

    if command -v apt-get >/dev/null 2>&1; then
        apt-get update >>"$LOG_FILE" 2>&1 &&
            apt-get install -y "$package_name" >>"$LOG_FILE" 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "$package_name" >>"$LOG_FILE" 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum install -y "$package_name" >>"$LOG_FILE" 2>&1
    else
        return 1
    fi
}

check_dependencies() {
    if ! command -v curl >/dev/null 2>&1; then
        log "系统没有安装 curl，准备自动安装"

        if ! install_package curl || ! command -v curl >/dev/null 2>&1; then
            log "curl 安装失败，请手动安装 curl"
            return 1
        fi

        log "curl 安装成功"
    fi

    if [[ $BACKUP_MODE == compressed ]] && ! command -v gzip >/dev/null; then
        install_package gzip || return 1
    fi
    # direct 模式不需要 tar
    if [ "$BACKUP_MODE" = "compressed" ] && ! command -v tar >/dev/null 2>&1; then
        log "当前为压缩上传模式，系统没有安装 tar，准备自动安装"

        if ! install_package tar || ! command -v tar >/dev/null 2>&1; then
            log "tar 安装失败，请手动安装 tar"
            return 1
        fi

        log "tar 安装成功"
    fi

    return 0
}


# ============================================================
# 单次检查 WebDAV
# ============================================================

check_webdav_once() {
    local http_code
    local curl_status

    http_code=$(
        dav_curl \
            --silent \
            --show-error \
            --globoff \
            --request PROPFIND \
            --header "Depth: 0" \
            --connect-timeout "$CONNECT_TIMEOUT" \
            --max-time "$REQUEST_TIMEOUT" \
            --output /dev/null \
            --write-out "%{http_code}" \
            "$WEBDAV_URL" \
            2>>"$LOG_FILE"
    )

    curl_status=$?

    if [ "$curl_status" -ne 0 ]; then
        log_curl_error "WebDAV连通性检查" "$curl_status"
        return 1
    fi

    case "$http_code" in
        200|201|202|204|207)
            log "WebDAV连接正常，账号认证成功，目标目录可以访问"
            return 0
            ;;
        404)
            TARGET_MISSING=yes
            log "目标返回 404，无法确认权限，备份时将尝试创建目录"
            return 0
            ;;
        *)
            log_http_error "WebDAV连通性检查" "$http_code"
            return 1
            ;;
    esac
}


# ============================================================
# WebDAV 连通性重试
# ============================================================

wait_for_webdav() {
    local check_count=1

    while [ "$check_count" -le "$MAX_CHECK_COUNT" ]; do
        log "正在检查WebDAV连接，第 ${check_count}/${MAX_CHECK_COUNT} 次"

        if check_webdav_once; then
            log "WebDAV运行检查通过，可以开始备份"
            return 0
        fi

        if [ "$check_count" -ge "$MAX_CHECK_COUNT" ]; then
            break
        fi

        log "WebDAV当前不可用，${CHECK_INTERVAL}秒后重新检查"
        sleep "$CHECK_INTERVAL"
        check_count=$((check_count + 1))
    done

    log "WebDAV连续检查${MAX_CHECK_COUNT}次均失败，为避免误删远程文件，本次备份终止"
    return 1
}


# ============================================================
# 创建任意远程 WebDAV 目录
# ============================================================

create_remote_directory() {
    local remote_url="$1"
    local display_name="$2"
    local http_code
    local curl_status

    http_code=$(
        dav_curl \
            --silent \
            --show-error \
            --globoff \
            --request MKCOL \
            --connect-timeout "$CONNECT_TIMEOUT" \
            --max-time "$REQUEST_TIMEOUT" \
            --output /dev/null \
            --write-out "%{http_code}" \
            "$remote_url" \
            2>>"$LOG_FILE"
    )

    curl_status=$?

    if [ "$curl_status" -ne 0 ]; then
        log_curl_error "创建远程目录 ${display_name}" "$curl_status"
        return 1
    fi

    case "$http_code" in
        200|201|204)
            return 0
            ;;
        405)
            # WebDAV 通常用 405 表示集合已经存在
            return 0
            ;;
        *)
            log_http_error "创建远程目录 ${display_name}" "$http_code"
            return 1
            ;;
    esac
}


# ============================================================
# 清空远程 WebDAV 目录
# ============================================================

clean_webdav_directory() {
    local http_code
    local curl_status

    log "准备清空远程备份目录：$WEBDAV_URL"

    http_code=$(
        dav_curl \
            --silent \
            --show-error \
            --globoff \
            --request DELETE \
            --connect-timeout "$CONNECT_TIMEOUT" \
            --max-time "$REQUEST_TIMEOUT" \
            --output /dev/null \
            --write-out "%{http_code}" \
            "$WEBDAV_URL" \
            2>>"$LOG_FILE"
    )

    curl_status=$?

    if [ "$curl_status" -ne 0 ]; then
        log_curl_error "删除远程备份目录" "$curl_status"
        return 1
    fi

    case "$http_code" in
        200|202|204)
            log "远程旧备份目录删除成功"
            ;;
        404)
            log "远程备份目录原本不存在，无需删除"
            ;;
        *)
            log_http_error "删除远程备份目录" "$http_code"
            return 1
            ;;
    esac

    sleep 1

    log "正在重新创建远程备份目录"

    if create_remote_directory "$WEBDAV_URL" "$WEBDAV_URL"; then
        log "远程备份目录创建成功"
        return 0
    fi

    return 1
}


# ============================================================
# 上传单个文件
# ============================================================

upload_file_to_url() {
    local local_file="$1"
    local remote_url="$2"
    local display_name="$3"
    local http_code
    local curl_status

    http_code=$(
        dav_curl \
            --silent \
            --show-error \
            --globoff \
            --upload-file "$local_file" \
            --connect-timeout "$CONNECT_TIMEOUT" \
            --max-time 0 \
            --output /dev/null \
            --write-out "%{http_code}" \
            "$remote_url" \
            2>>"$LOG_FILE"
    )

    curl_status=$?

    if [ "$curl_status" -ne 0 ]; then
        log_curl_error "上传文件 ${display_name}" "$curl_status"
        return 1
    fi

    case "$http_code" in
        200|201|202|204)
            log "上传成功：$display_name"
            return 0
            ;;
        *)
            log_http_error "上传文件 ${display_name}" "$http_code"
            return 1
            ;;
    esac
}


# ============================================================
# direct 模式统计变量
# ============================================================

DIRECT_SUCCESS_COUNT=0
DIRECT_FAILED_COUNT=0
DIRECT_DIR_COUNT=0
DIRECT_SKIPPED_COUNT=0


# ============================================================
# 直接上传目录内容
# 只遍历当前一级；遇到子目录时递归，避免旧版本重复遍历、重复上传
# ============================================================

upload_directory_contents() {
    local local_dir="$1"
    local remote_dir="$2"
    local relative_prefix="$3"
    local entry
    local item_name
    local encoded_name
    local remote_item_url
    local relative_name
    local found_entry=0

    while IFS= read -r -d '' entry; do
        found_entry=1
        item_name=$(basename -- "$entry")
        encoded_name=$(urlencode_segment "$item_name")
        remote_item_url="${remote_dir}/${encoded_name}"

        if [ -n "$relative_prefix" ]; then
            relative_name="${relative_prefix}/${item_name}"
        else
            relative_name="$item_name"
        fi

        if [ -L "$entry" ]; then
            log "跳过符号链接：$entry"
            DIRECT_SKIPPED_COUNT=$((DIRECT_SKIPPED_COUNT + 1))
            continue
        fi

        if [ -d "$entry" ]; then
            log "创建远程目录：$relative_name/"

            if create_remote_directory "$remote_item_url" "$relative_name/"; then
                DIRECT_DIR_COUNT=$((DIRECT_DIR_COUNT + 1))
                upload_directory_contents "$entry" "$remote_item_url" "$relative_name"
            else
                DIRECT_FAILED_COUNT=$((DIRECT_FAILED_COUNT + 1))
            fi

        elif [ -f "$entry" ]; then
            log "正在上传文件：$relative_name"

            if upload_file_to_url "$entry" "$remote_item_url" "$relative_name"; then
                DIRECT_SUCCESS_COUNT=$((DIRECT_SUCCESS_COUNT + 1))
            else
                DIRECT_FAILED_COUNT=$((DIRECT_FAILED_COUNT + 1))
            fi

        else
            log "跳过非普通文件：$entry"
            DIRECT_SKIPPED_COUNT=$((DIRECT_SKIPPED_COUNT + 1))
        fi
    done < <(find "$local_dir" -mindepth 1 -maxdepth 1 -print0 2>>"$LOG_FILE")

    if [ "$found_entry" -eq 0 ]; then
        log "本地目录为空：$local_dir"
    fi
}


# ============================================================
# compressed 模式：压缩一个目录并上传
# ============================================================

backup_directory_compressed() {
    local normalized_dir="$1"
    local timestamp="$2"
    local dir_name
    local parent_dir
    local backup_file
    local encoded_backup_file
    local temp_file
    local file_size

    dir_name=$(basename -- "$normalized_dir")
    parent_dir=$(dirname -- "$normalized_dir")
    backup_file="${dir_name}_${timestamp}.tar.gz"
    encoded_backup_file=$(urlencode_segment "$backup_file")
    temp_file=$(mktemp "$STATE/archive.XXXXXXXX") || return 1

    log "正在压缩本地目录：$normalized_dir"

    if ! tar \
        -czf "$temp_file" \
        -C "$parent_dir" \
        -- "$dir_name" \
        2>>"$LOG_FILE"; then

        log "压缩失败：$normalized_dir，请检查目录读取权限或本地磁盘空间"
        rm -f "$temp_file"
        return 1
    fi

    if [ ! -s "$temp_file" ]; then
        log "压缩失败：生成的压缩文件不存在或为空：$temp_file"
        rm -f "$temp_file"
        return 1
    fi

    file_size=$(du -h "$temp_file" 2>/dev/null | awk '{print $1}')
    log "压缩完成：$backup_file，文件大小：${file_size:-未知}"
    log "正在上传压缩包：$backup_file"

    if upload_file_to_url "$temp_file" "${WEBDAV_URL}/${encoded_backup_file}" "$backup_file"; then
        rm -f "$temp_file"
        return 0
    fi

    rm -f "$temp_file"
    return 1
}


# ============================================================
# 主备份流程
# ============================================================

run_backup() {
    local timestamp
    local dir
    local normalized_dir
    local success_count=0
    local failed_count=0
    local skipped_count=0

    timestamp=$(date +"%Y%m%d_%H%M%S")

    # 必须先检查模式和本地源目录，防止配置错误时清空远程备份
    if ! validate_configuration; then
        return 1
    fi

    if ! has_valid_source_directory; then
        return 1
    fi

    # 开始任何删除操作之前，必须先检查 WebDAV
    if ! wait_for_webdav; then
        return 1
    fi

    # 默认按时间保留历史备份
    if [[ $POLICY == keep ]]; then
        if [[ $TARGET_MISSING == yes ]]; then
            create_remote_directory "$WEBDAV_URL" "$WEBDAV_URL" || return 1
        fi
        WEBDAV_URL="$WEBDAV_URL/$timestamp"
        create_remote_directory "$WEBDAV_URL" "$timestamp" || return 1
        log "本次备份目录：$WEBDAV_URL"
    elif ! clean_webdav_directory; then
        log "远程目录清理或创建失败，为避免备份不完整，本次任务终止"
        return 1
    fi

    case "$BACKUP_MODE" in
        compressed)
            for dir in "${BACKUP_DIRS[@]}"; do
                normalized_dir="${dir%/}"

                if [ ! -d "$normalized_dir" ]; then
                    log "本地目录不存在，已经跳过：$normalized_dir"
                    skipped_count=$((skipped_count + 1))
                    continue
                fi

                if [ ! -r "$normalized_dir" ]; then
                    log "本地目录不可读，已经跳过：$normalized_dir"
                    skipped_count=$((skipped_count + 1))
                    continue
                fi

                if backup_directory_compressed "$normalized_dir" "$timestamp"; then
                    success_count=$((success_count + 1))
                else
                    failed_count=$((failed_count + 1))
                fi
            done

            log "压缩上传统计：成功 ${success_count} 个压缩包，失败 ${failed_count} 个，跳过 ${skipped_count} 个目录"
            ;;

        direct)
            DIRECT_SUCCESS_COUNT=0
            DIRECT_FAILED_COUNT=0
            DIRECT_DIR_COUNT=0
            DIRECT_SKIPPED_COUNT=0

            for dir in "${BACKUP_DIRS[@]}"; do
                normalized_dir="${dir%/}"

                if [ ! -d "$normalized_dir" ]; then
                    log "本地目录不存在，已经跳过：$normalized_dir"
                    DIRECT_SKIPPED_COUNT=$((DIRECT_SKIPPED_COUNT + 1))
                    continue
                fi

                if [ ! -r "$normalized_dir" ]; then
                    log "本地目录不可读，已经跳过：$normalized_dir"
                    DIRECT_SKIPPED_COUNT=$((DIRECT_SKIPPED_COUNT + 1))
                    continue
                fi

                # 与旧版行为一致：上传目录中的内容，不额外创建最外层目录
                log "开始直接上传目录内容：$normalized_dir"
                upload_directory_contents "$normalized_dir" "$WEBDAV_URL" ""
                log "目录内容处理完成：$normalized_dir"
            done

            success_count=$DIRECT_SUCCESS_COUNT
            failed_count=$DIRECT_FAILED_COUNT
            skipped_count=$DIRECT_SKIPPED_COUNT

            log "直接上传统计：成功 ${DIRECT_SUCCESS_COUNT} 个文件，失败 ${DIRECT_FAILED_COUNT} 个，创建/确认 ${DIRECT_DIR_COUNT} 个子目录，跳过 ${DIRECT_SKIPPED_COUNT} 项"
            ;;
    esac

    if [ "$failed_count" -gt 0 ]; then
        log "备份任务已结束，但存在上传失败项目"
        return 1
    fi

    if [ "$success_count" -eq 0 ]; then
        log "没有任何文件备份成功，本次任务按失败处理"
        return 1
    fi

    log "所有有效备份项目均已上传成功"
    return 0
}


# ============================================================
# 脚本执行入口
# ============================================================

(( EUID == 0 )) || die '请使用 root 运行'
install -d -m 700 "$STATE" || exit 1
action=${1:-menu}
if [[ $action == menu ]]; then
    echo 'WebDAV 备份管理'
    echo '1. 配置备份   2. 检查连接   3. 立即备份   4. 查看日志   0. 退出'
    read -r -p '请选择：' choice || exit 1
    case $choice in
        1) action=config ;;
        2) action=check ;;
        3) action=run ;;
        4) action=log ;;
        0) exit 0 ;;
        *) die '选项无效' ;;
    esac
fi
case $action in
    install) install_tool; exit ;;
    config) configure; exit ;;
    log) tail -n 100 "$LOG_FILE"; exit ;;
    run|check) load_config ;;
    *) die '用法：wdb [config|check|run|log]' ;;
esac
exec 9>"$STATE/lock" || exit 1
flock -n 9 || die '已有备份任务运行或缺少 flock'
init_log
chmod 600 "$LOG_FILE" || exit 1
if [[ $action == check ]]; then
    validate_configuration && check_dependencies && check_webdav_once && [[ $TARGET_MISSING != yes ]]
    exit $?
fi

log "============================================================"
log "备份脚本位置：$0"
log "日志文件位置：${LOG_FILE}"
log "WebDAV备份地址：${WEBDAV_URL}"
log "备份模式：${BACKUP_MODE}"
log "===== 备份开始 ====="

if ! validate_configuration; then
    log "配置检查失败，本次备份终止"
    log "===== 备份异常结束 ====="
    log "============================================================"
    exit 1
fi

if ! check_dependencies; then
    log "依赖检查失败，本次备份终止"
    log "===== 备份异常结束 ====="
    log "============================================================"
    exit 1
fi

if run_backup; then
    log "===== 备份成功结束 ====="
    log "============================================================"
    exit 0
else
    log "===== 备份失败结束 ====="
    log "============================================================"
    exit 1
fi
