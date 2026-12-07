#!/bin/bash
# Bot Manager 客户端 · macOS 版
#
# 与 Windows 客户端等价：用 SSH 私钥建四条回环隧道，打开面板，并提供
# 测试连接 / 生成密钥 / 安装公钥 / 重置服务密码 等操作。
#
# 依赖：系统自带 bash 3.2、ssh、ssh-keygen、osascript、security、lsof、curl。
# 配置：~/.config/bot-manager-client/settings.json
# 密钥：面板密码与私钥口令存 macOS 钥匙串（service = bot-manager-client）

set -u

APP_NAME="Bot Manager 客户端"
APP_VERSION="2.2.7"
CFG_DIR="$HOME/.config/bot-manager-client"
CFG_FILE="$CFG_DIR/settings.json"
LOG_DIR="$HOME/Library/Logs/BotManagerClient"
LOG_FILE="$LOG_DIR/client.log"
SSH_LOG="$LOG_DIR/ssh.log"
PID_FILE="$CFG_DIR/tunnel.pid"
KNOWN_HOSTS="$CFG_DIR/known_hosts"

PANEL_PORT=17321
KEYCHAIN_SERVICE="bot-manager-client"

# 密码重置需要 root + 管理员私钥：服务端把客户端私钥限制为只能端口转发。
# 默认沿用服务端管理工具的位置，可在「设置」里改。
ADMIN_USER="root"
ADMIN_KEY_PATH="$HOME/.ssh/bot_manager_admin__"

# 面板里「新窗口打开」的三项固定指向本机 6185/5099/6081（与服务器端口同号），
# 隧道必须同号转发，否则面板链接仍指向 127.0.0.1:6185 这类固定地址。
SERVICE_FORWARDS="6185:6185 5099:5099 6081:6081"

# 允许覆盖：Homebrew 的 ssh 通常比系统自带的新，SSH_ASKPASS_REQUIRE 支持更好
SSH_BIN="${BM_SSH_BIN:-/usr/bin/ssh}"
KEYGEN_BIN="${BM_SSH_KEYGEN:-/usr/bin/ssh-keygen}"
ASKPASS_FILE=""
TUNNEL_PID=0
UI_MODE="${BM_UI_MODE:-text}"
UI_ERROR=""

# ---------------------------------------------------------------- 基础工具

ensure_dirs() {
    [ -d "$CFG_DIR" ] || mkdir -p "$CFG_DIR"
    [ -d "$LOG_DIR" ] || mkdir -p "$LOG_DIR"
    chmod 700 "$CFG_DIR" 2>/dev/null || true
}

log() {
    ensure_dirs
    local stamp
    stamp="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] %s\n' "$stamp" "$*" >> "$LOG_FILE"
}

say() {
    # 终端里跑时打印，双击 .command 时也可见
    printf '%s\n' "$*"
    log "$*"
}

die() {
    say "错误：$*"
    alert "操作失败" "$*" "stop"
    exit 1
}

alert() {
    local title="$1" message="$2" icon="${3:-caution}"
    if [ "$UI_MODE" = "text" ]; then
        printf '\n[%s]\n%s\n\n' "$title" "$message" >&2
        return 0
    fi
    osascript >/dev/null 2>&1 <<APPLESCRIPT
tell application "System Events"
    display dialog "$(escape_applescript "$message")" with title "$(escape_applescript "$title")" buttons {"好"} default button 1 with icon $icon
end tell
APPLESCRIPT
}

escape_applescript() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# 图形菜单不可用时退回终端菜单；只有显式 BM_UI_MODE=gui 才会检查权限。
detect_ui() {
    if ! command -v osascript >/dev/null 2>&1; then
        UI_MODE=text
        UI_ERROR="找不到 osascript"
        return 0
    fi
    local probe
    probe="$(osascript -e 'tell application "System Events" to return name' 2>&1)"
    # 成功时输出恰好是 "System Events"；失败信息里也可能包含这个词，必须精确比较
    if [ "$probe" = "System Events" ]; then
        UI_MODE=gui
    else
        UI_MODE=text
        UI_ERROR="$probe"
    fi
}

# 选择列表：GUI 用 AppleScript，文本模式用编号
choose_list() {
    local title="$1" prompt="$2" item alist="" result i n
    shift 2
    if [ "$UI_MODE" = "text" ]; then
        # 菜单本身走 stderr，stdout 只输出被选中的项（供 $(...) 捕获）
        printf '\n%s\n%s\n' "$title" "$prompt" >&2
        i=1
        for item in "$@"; do
            printf '  %s) %s\n' "$i" "$item" >&2
            i=$((i + 1))
        done
        printf '请输入序号（直接回车取消）: ' >&2
        read -r n || return 1
        [ -z "$n" ] && return 1
        case "$n" in *[!0-9]*) return 1 ;; esac
        [ "$n" -ge 1 ] && [ "$n" -le "$#" ] || return 1
        i=1
        for item in "$@"; do
            if [ "$i" -eq "$n" ]; then
                printf '%s' "$item"
                return 0
            fi
            i=$((i + 1))
        done
        return 1
    fi

    for item in "$@"; do
        alist="$alist\"$(escape_applescript "$item")\", "
    done
    alist="${alist%, }"
    result="$(osascript 2>&1 <<APPLESCRIPT
tell application "System Events"
    set r to choose from list {$alist} with title "$(escape_applescript "$title")" with prompt "$(escape_applescript "$prompt")" default items {"$(escape_applescript "$1")"}
    if r is false then return ""
    return item 1 of r
end tell
APPLESCRIPT
)" || {
        say "图形菜单失败：$(printf '%s' "$result" | tr '\n' ' ')"
        say "已切换到终端菜单。若要恢复图形界面：系统设置 → 隐私与安全性 → 自动化，允许终端控制 System Events。"
        UI_MODE=text
        choose_list "$title" "$prompt" "$@"
        return
    }
    printf '%s' "$result"
}

# 单行输入；取消返回非 0
prompt_text() {
    local title="$1" message="$2" default_value="${3:-}"
    local result
    if [ "$UI_MODE" = "text" ]; then
        printf '%s（%s）[%s]: ' "$title" "$message" "$default_value" >&2
        read -r result || return 1
        [ -z "$result" ] && result="$default_value"
        printf '%s' "$result"
        return 0
    fi
    result="$(osascript 2>/dev/null <<APPLESCRIPT
tell application "System Events"
    set r to display dialog "$(escape_applescript "$message")" with title "$(escape_applescript "$title")" default answer "$(escape_applescript "$default_value")" buttons {"取消", "确定"} default button 2
    return text returned of r
end tell
APPLESCRIPT
)" || return 1
    printf '%s' "$result"
}

# 隐藏输入（密码）；取消返回非 0
prompt_secret() {
    local title="$1" message="$2"
    local result
    if [ "$UI_MODE" = "text" ]; then
        printf '%s（%s）: ' "$title" "$message" >&2
        IFS= read -rs result || { printf '\n' >&2; return 1; }
        printf '\n' >&2
        printf '%s' "$result"
        return 0
    fi
    result="$(osascript 2>/dev/null <<APPLESCRIPT
tell application "System Events"
    set r to display dialog "$(escape_applescript "$message")" with title "$(escape_applescript "$title")" default answer "" with hidden answer buttons {"取消", "确定"} default button 2
    return text returned of r
end tell
APPLESCRIPT
)" || return 1
    printf '%s' "$result"
}

confirm() {
    local title="$1" message="$2" answer
    # GUI 已经在自己的窗口里确认过，避免无终端输入时卡在这里
    [ "${BM_ASSUME_CONFIRM:-0}" = "1" ] && return 0
    if [ "$UI_MODE" = "text" ]; then
        printf '\n%s\n%s [y/N] ' "$title" "$message" >&2
        read -r answer || return 1
        case "$answer" in
            y|Y|yes|YES) return 0 ;;
            *) return 1 ;;
        esac
    fi
    osascript >/dev/null 2>&1 <<APPLESCRIPT
tell application "System Events"
    display dialog "$(escape_applescript "$message")" with title "$(escape_applescript "$title")" buttons {"取消", "继续"} default button 2
end tell
APPLESCRIPT
}

# ---------------------------------------------------------------- 配置读写

json_get() {
    # 极简 JSON 读取：只处理本脚本自己写出的扁平对象
    local key="$1"
    [ -f "$CFG_FILE" ] || return 1
    sed -n 's/.*"'"$key"'":[[:space:]]*"\([^"]*\)".*/\1/p' "$CFG_FILE" | head -1
}

json_get_bool() {
    local key="$1" default="$2" value
    [ -f "$CFG_FILE" ] || { printf '%s' "$default"; return 0; }
    value="$(sed -n 's/.*"'"$key"'":[[:space:]]*\(true\|false\).*/\1/p' "$CFG_FILE" | head -1)"
    [ -z "$value" ] && value="$default"
    printf '%s' "$value"
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

write_settings() {
    local host="$1" port="$2" user="$3" key="$4" local_port="$5" autobrowser="$6" panel_user="$7" admin_key="$8"
    # 登录密钥来源：imported（服务器提供私钥）/ generated（本地生成后上传公钥）。
    # 终端设置菜单不修改它，沿用配置文件里的旧值。
    local key_mode="${9:-$(json_get keyMode)}"
    [ -n "$key_mode" ] || key_mode="imported"
    ensure_dirs
    cat > "$CFG_FILE" <<JSON
{
  "serverHost": "$(json_escape "$host")",
  "serverPort": "$(json_escape "$port")",
  "serverUser": "$(json_escape "$user")",
  "keyPath": "$(json_escape "$key")",
  "keyMode": "$(json_escape "$key_mode")",
  "localPort": "$(json_escape "$local_port")",
  "openBrowser": $autobrowser,
  "panelUser": "$(json_escape "$panel_user")",
  "adminKeyPath": "$(json_escape "$admin_key")"
}
JSON
    chmod 600 "$CFG_FILE"
    log "设置已保存"
}

load_settings() {
    SERVER_HOST="$(json_get serverHost)"
    SERVER_PORT="$(json_get serverPort)"; [ -n "$SERVER_PORT" ] || SERVER_PORT=22
    SERVER_USER="$(json_get serverUser)"; [ -n "$SERVER_USER" ] || SERVER_USER=""
    KEY_PATH="$(json_get keyPath)"
    KEY_MODE="$(json_get keyMode)"; [ -n "$KEY_MODE" ] || KEY_MODE=imported
    LOCAL_PORT="$(json_get localPort)"; [ -n "$LOCAL_PORT" ] || LOCAL_PORT=$PANEL_PORT
    OPEN_BROWSER="$(json_get_bool openBrowser true)"
    PANEL_USER="$(json_get panelUser)"; [ -n "$PANEL_USER" ] || PANEL_USER=admin
    ADMIN_KEY_PATH="$(json_get adminKeyPath)"; [ -n "$ADMIN_KEY_PATH" ] || ADMIN_KEY_PATH="$HOME/.ssh/bot_manager_admin__"
}

settings_complete() {
    [ -n "${SERVER_HOST:-}" ] && [ -n "${KEY_PATH:-}" ] && [ -f "${KEY_PATH:-/nonexistent}" ]
}

# ---------------------------------------------------------------- 钥匙串

keychain_set() {
    local account="$1" value="$2"
    security delete-generic-password -a "$account" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1 || true
    # security 只能从 argv 取密码，参数会在瞬间出现在 ps 里；单人 Mac 可接受
    security add-generic-password -a "$account" -s "$KEYCHAIN_SERVICE" -w "$value" -U >/dev/null 2>&1
}

keychain_get() {
    local account="$1"
    security find-generic-password -a "$account" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null || true
}

keychain_has() {
    local account="$1"
    security find-generic-password -a "$account" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1
}

# ---------------------------------------------------------------- askpass

install_askpass() {
    # 供 ssh 在无 tty 时取私钥口令；密码来自钥匙串，不落盘
    ensure_dirs
    ASKPASS_FILE="$CFG_DIR/askpass-$$.sh"
    cat > "$ASKPASS_FILE" <<'ASKPASS'
#!/bin/sh
security find-generic-password -a "$BM_ASKPASS_ACCOUNT" -s "bot-manager-client" -w 2>/dev/null
ASKPASS
    chmod 700 "$ASKPASS_FILE"
}

cleanup_askpass() {
    [ -n "$ASKPASS_FILE" ] && rm -f "$ASKPASS_FILE"
    ASKPASS_FILE=""
}

ssh_common_args() {
    printf '%s\n' \
        "-p" "$SERVER_PORT" \
        "-o" "ConnectTimeout=10" \
        "-o" "StrictHostKeyChecking=accept-new" \
        "-o" "UserKnownHostsFile=$KNOWN_HOSTS" \
        "-o" "IdentitiesOnly=yes" \
        "-o" "IdentityAgent=none" \
        "-o" "LogLevel=ERROR" \
        "-o" "ServerAliveInterval=30" \
        "-o" "ServerAliveCountMax=3"
}

run_ssh() {
    # 处理口令私钥：有口令就挂 askpass，没有就 BatchMode
    # 默认不把终端输入交给 ssh；重置密码这类需要管道喂 stdin 的调用设 BM_SSH_KEEP_STDIN=1
    local passphrase stdin_src=/dev/null
    local -a base=()
    [ "${BM_SSH_KEEP_STDIN:-0}" = "1" ] && stdin_src=/dev/stdin
    # 连接测试、密码重置也必须使用设置里的端口、私钥和 known_hosts
    while IFS= read -r line; do
        base+=("$line")
    done <<EOF
$(ssh_common_args)
EOF
    base+=(-i "$KEY_PATH")
    passphrase="$(keychain_get "key-passphrase")"
    if [ -n "$passphrase" ]; then
        install_askpass
        SSH_ASKPASS="$ASKPASS_FILE" SSH_ASKPASS_REQUIRE=force BM_ASKPASS_ACCOUNT="key-passphrase" \
            "$SSH_BIN" "${base[@]}" "$@" < "$stdin_src"
        local code=$?
        cleanup_askpass
        return $code
    fi
    "$SSH_BIN" -o BatchMode=yes "${base[@]}" "$@" < "$stdin_src"
}

run_admin_script() {
    # 管理员通道：root + 管理员私钥，stdin 传入远端 bash 脚本。
    # 客户端私钥的 authorized_keys 是 restrict,command="/bin/false"，不能执行命令。
    local -a base=()
    while IFS= read -r line; do
        base+=("$line")
    done <<EOF
$(ssh_common_args)
EOF
    base+=(-i "$ADMIN_KEY_PATH" -o BatchMode=yes)
    "$SSH_BIN" -T "${base[@]}" "$ADMIN_USER@$SERVER_HOST" "bash -s"
}

# ---------------------------------------------------------------- 端口与隧道

port_listening() {
    local port="$1"
    lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
}

port_owner_pid() {
    local port="$1"
    lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null | head -1
}

port_owner_name() {
    local pid="$1"
    [ -z "$pid" ] && return 1
    ps -p "$pid" -o comm= 2>/dev/null | head -1
}

wait_port() {
    local port="$1" seconds="${2:-20}" i=0
    while [ "$i" -lt "$seconds" ]; do
        port_listening "$port" && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

free_probe_port() {
    # 连接测试只临时占用一个本地端口，避开面板和三个服务端口
    local port=17400
    while [ "$port" -lt 17500 ]; do
        if ! port_listening "$port"; then
            printf '%s' "$port"
            return 0
        fi
        port=$((port + 1))
    done
    return 1
}

panel_healthy() {
    local port="$1"
    curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/api/health" 2>/dev/null | grep -q '^200$'
}

tunnel_pid() {
    local pid="" name
    if [ -f "$PID_FILE" ]; then
        pid="$(tr -dc '0-9' < "$PID_FILE")"
    fi
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        # PID 可能已被系统复用，只有确认进程仍是 ssh 才认这个隧道
        name="$(ps -p "$pid" -o comm= 2>/dev/null)"
        case "$name" in
            ssh|*/ssh) printf '%s' "$pid"; return 0 ;;
        esac
        rm -f "$PID_FILE"
    fi
    return 1
}

start_tunnel() {
    ensure_dirs
    local pair local_svc remote_svc skip=""
    local -a forwards=()
    local -a args=()
    forwards+=("127.0.0.1:$LOCAL_PORT:127.0.0.1:$PANEL_PORT")
    for pair in $SERVICE_FORWARDS; do
        local_svc="${pair%%:*}"
        remote_svc="${pair##*:}"
        [ "$local_svc" = "$LOCAL_PORT" ] && continue
        if port_listening "$local_svc"; then
            skip="$skip $local_svc"
            continue
        fi
        forwards+=("127.0.0.1:$local_svc:127.0.0.1:$remote_svc")
    done
    [ -n "$skip" ] && log "本机端口被占用，已跳过转发：$skip"

    # ssh_common_args 输出的是逐行参数，按行读进数组，避免被拆成单个字符串
    while IFS= read -r line; do
        args+=("$line")
    done <<EOF
$(ssh_common_args)
EOF
    args+=(-i "$KEY_PATH" -N)
    local forward
    for forward in "${forwards[@]}"; do
        args+=(-L "$forward")
    done
    args+=(-o ExitOnForwardFailure=yes -E "$SSH_LOG")
    args+=("$SERVER_USER@$SERVER_HOST")

    local passphrase
    passphrase="$(keychain_get "key-passphrase")"
    # bash 3.2（macOS 自带）在 set -u 下展开空数组会报 unbound variable，
    # 所以这里始终用一个非空的命令数组，而不是 conditionally 展开 askenv
    local -a command=()
    if [ -n "$passphrase" ]; then
        install_askpass
        # 有口令时不要加 BatchMode，避免不同 OpenSSH 版本对 askpass 的处理差异
        command=(env "SSH_ASKPASS=$ASKPASS_FILE" "SSH_ASKPASS_REQUIRE=force" "BM_ASKPASS_ACCOUNT=key-passphrase" "$SSH_BIN")
    else
        command=("$SSH_BIN" -o BatchMode=yes)
    fi

    "${command[@]}" "${args[@]}" </dev/null >/dev/null 2>&1 &
    local pid=$!
    printf '%s' "$pid" > "$PID_FILE"
    TUNNEL_PID=$pid
    log "隧道已启动（ssh PID ${pid}，转发 ${#forwards[@]} 个端口）"

    if ! wait_port "$LOCAL_PORT" 20; then
        # 端口没起来时 ssh 可能还在等口令，先结束它再删 askpass，避免留下孤儿进程
        kill "$pid" 2>/dev/null || true
        cleanup_askpass
        return 1
    fi
    # ssh 已完成认证并绑定端口，口令文件可以删了
    cleanup_askpass
    return 0
}

stop_tunnel() {
    local pid
    pid="$(tunnel_pid)" || {
        rm -f "$PID_FILE"
        return 1
    }
    kill "$pid" 2>/dev/null || true
    sleep 1
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    TUNNEL_PID=0
    log "隧道已停止（PID ${pid}）"
    return 0
}

# ---------------------------------------------------------------- 连接

test_connection() {
    # 专用客户端 key 通常被限制为只能转发端口，远端 echo 会被拒绝；
    # 因此用一次临时端口转发来验证认证和转发权限，而不是执行远端命令。
    local probe pid passphrase
    probe="$(free_probe_port)" || {
        say "[连接测试] 失败：本机没有空闲的探测端口"
        return 1
    }
    local -a base=()
    while IFS= read -r line; do
        base+=("$line")
    done <<EOF
$(ssh_common_args)
EOF
    base+=(-i "$KEY_PATH" -N -L "127.0.0.1:$probe:127.0.0.1:$PANEL_PORT"
        -o ExitOnForwardFailure=yes -E "$SSH_LOG")

    local -a command=()
    passphrase="$(keychain_get "key-passphrase")"
    if [ -n "$passphrase" ]; then
        install_askpass
        command=(env "SSH_ASKPASS=$ASKPASS_FILE" "SSH_ASKPASS_REQUIRE=force" "BM_ASKPASS_ACCOUNT=key-passphrase" "$SSH_BIN")
    else
        command=("$SSH_BIN" -o BatchMode=yes)
    fi
    "${command[@]}" "${base[@]}" "$SERVER_USER@$SERVER_HOST" </dev/null >/dev/null 2>&1 &
    pid=$!

    if wait_port "$probe" 10; then
        kill "$pid" 2>/dev/null || true
        cleanup_askpass
        say "[连接测试] 成功：这把私钥可以登录 $SERVER_USER@$SERVER_HOST"
        return 0
    fi
    kill "$pid" 2>/dev/null || true
    cleanup_askpass
    local detail
    detail="$(tail -3 "$SSH_LOG" 2>/dev/null | tr '\n' ' ')"
    say "[连接测试] 失败：$detail"
    case "$detail" in
        *"Permission denied"*)
            say "[连接测试] 排查：登录用户是否是服务器分配的账号（请填写服务器分配的客户端账号，不是 root）；私钥对应的公钥是否已授权；私钥是否选对。"
            ;;
    esac
    return 1
}

open_panel() {
    if [ "$OPEN_BROWSER" = "true" ]; then
        open "http://127.0.0.1:$LOCAL_PORT/"
        log "已在浏览器打开面板"
    fi
}

connect_panel() {
    load_settings
    if ! settings_complete; then
        alert "还没有配置" "请先在「设置」里填服务器地址、用户和私钥路径。"
        run_settings
        return
    fi

    if port_listening "$LOCAL_PORT"; then
        local pid name
        pid="$(port_owner_pid "$LOCAL_PORT")"
        name="$(port_owner_name "$pid")"
        local healthy="不可用"
        panel_healthy "$LOCAL_PORT" && healthy="可用"
        if confirm "已有隧道" "本机端口 $LOCAL_PORT 已被 ${name:-未知进程}(PID ${pid:-?}) 占用。隧道状态：$healthy

点「继续」会结束它并重新建立本客户端的隧道；点「取消」则直接沿用已有隧道。"; then
            # macOS 的 ps -o comm= 返回完整路径（/usr/bin/ssh），取 basename 再比较
            if [ -n "$pid" ] && [ "${name##*/}" = "ssh" ]; then
                kill "$pid" 2>/dev/null || true
                sleep 1
                log "已结束遗留隧道 PID $pid"
            else
                alert "端口被占用" "占用端口的是 ${name:-未知进程}，不是 ssh，未做处理。请手动关闭或换一个本地端口。"
                return
            fi
        else
            if [ "$healthy" = "可用" ]; then
                say "沿用已有隧道（断开时不会关闭它）"
                open_panel
            else
                alert "端口被占用" "端口被非 ssh 进程或坏掉的隧道占用，无法复用。"
            fi
            return
        fi
    fi

    say "正在建立隧道…"
    if ! start_tunnel; then
        local tail_text
        tail_text="$(tail -8 "$SSH_LOG" 2>/dev/null)"
        alert "隧道没建起来" "20 秒内本地端口没有开始监听。

$tail_text"
        return
    fi
    if ! panel_healthy "$LOCAL_PORT"; then
        alert "面板没有响应" "隧道已建立，但面板无响应。请确认服务器上 bot-manager 服务在运行：

systemctl status bot-manager"
        return
    fi
    say "已连接：http://127.0.0.1:$LOCAL_PORT/"
    open_panel
}

disconnect_panel() {
    if stop_tunnel; then
        say "已断开"
    else
        say "本客户端没有正在运行的隧道"
    fi
    if port_listening "$LOCAL_PORT"; then
        local pid name
        pid="$(port_owner_pid "$LOCAL_PORT")"
        name="$(port_owner_name "$pid")"
        say "注意：端口 $LOCAL_PORT 仍由 ${name:-未知}(PID ${pid:-?}) 监听，这不是本客户端启动的隧道"
        alert "仍有隧道在跑" "端口 $LOCAL_PORT 仍被 ${name:-未知}(PID ${pid:-?}) 占用，那不是本客户端启动的。"
    fi
}

# ---------------------------------------------------------------- 密钥

generate_key() {
    local target
    if [ "$UI_MODE" = "text" ]; then
        # 终端模式没有文件选择框，直接输入路径
        target="$(prompt_text "生成密钥" "新私钥保存路径" "$HOME/.ssh/id_ed25519")" || return 1
    else
        target="$(osascript 2>/dev/null <<'APPLESCRIPT'
tell application "System Events"
    set r to choose file name with prompt "新私钥保存为（默认在 ~/.ssh）" default name "id_ed25519" default location (path to home folder)
    return POSIX path of r
end tell
APPLESCRIPT
)" || return 1
    fi
    [ -z "$target" ] && return 1
    if [ -f "$target" ]; then
        alert "文件已存在" "$target 已经存在，换一个名字。"
        return 1
    fi
    mkdir -p "$(dirname "$target")"
    chmod 700 "$(dirname "$target")" 2>/dev/null || true

    local passphrase=""
    # 只弹一次口令输入框；取消等同于不设口令
    passphrase="$(prompt_secret "私钥口令（可留空）" "给私钥设个口令可以防止文件被拷走后直接使用。留空表示不设口令。" || true)"
    "$KEYGEN_BIN" -t ed25519 -f "$target" -N "$passphrase" -C 'bot-manager' >/dev/null 2>&1 || {
        alert "生成失败" "ssh-keygen 执行失败，请检查目录是否可写。"
        return 1
    }
    [ -n "$passphrase" ] && keychain_set "key-passphrase" "$passphrase"
    local pub
    pub="$(cat "$target.pub")"
    printf '%s' "$pub" | pbcopy 2>/dev/null || true
    alert "已生成密钥" "私钥：$target

公钥（已复制到剪贴板）：
$pub"
    KEY_PATH="$target"
    save_from_prompts

    if confirm "安装公钥" "现在就把它装到服务器吗？需要输入一次服务器登录密码（不是私钥口令）。"; then
        install_public_key
    fi
}

# 取公钥文件：优先用同目录的 .pub；只有私钥时用 600 临时副本现场推导，
# 避免原私钥权限过宽（例如下载来的 .pem 是 644）被 ssh-keygen 拒绝。
resolve_public_key() {
    RESOLVED_PUB=""
    RESOLVED_KEY_TMP=""
    RESOLVED_PUB_TMP=""
    if [ -f "$KEY_PATH.pub" ]; then
        RESOLVED_PUB="$KEY_PATH.pub"
        return 0
    fi
    RESOLVED_KEY_TMP="$CFG_DIR/derive-key-$$"
    RESOLVED_PUB_TMP="$CFG_DIR/derive-pub-$$"
    cp "$KEY_PATH" "$RESOLVED_KEY_TMP" 2>/dev/null && chmod 600 "$RESOLVED_KEY_TMP"
    if ! "$KEYGEN_BIN" -y -f "$RESOLVED_KEY_TMP" </dev/null > "$RESOLVED_PUB_TMP" 2>/dev/null || ! [ -s "$RESOLVED_PUB_TMP" ]; then
        cleanup_resolved_key
        return 1
    fi
    RESOLVED_PUB="$RESOLVED_PUB_TMP"
    return 0
}

cleanup_resolved_key() {
    [ -n "${RESOLVED_KEY_TMP:-}" ] && rm -f "$RESOLVED_KEY_TMP"
    [ -n "${RESOLVED_PUB_TMP:-}" ] && rm -f "$RESOLVED_PUB_TMP"
    RESOLVED_KEY_TMP=""
    RESOLVED_PUB_TMP=""
    RESOLVED_PUB=""
}

# 供图形界面显示/复制：把当前登录私钥对应的公钥打印到 stdout
print_public_key() {
    if ! resolve_public_key; then
        say "找不到公钥：$KEY_PATH.pub 不存在，也无法从私钥推导（私钥可能有口令）"
        say "可以手动执行：ssh-keygen -y -f \"$KEY_PATH\" > \"$KEY_PATH.pub\""
        return 1
    fi
    cat "$RESOLVED_PUB"
    cleanup_resolved_key
    return 0
}

# 供图形界面调用：非交互生成 ed25519 密钥对（不设口令，权限 600）
generate_key_pair() {
    local target="${1:-}"
    [ -n "$target" ] || { say "缺少保存路径"; return 2; }
    case "$target" in "~/"*) target="$HOME/${target#\~/}" ;; esac
    if [ -e "$target" ] || [ -e "$target.pub" ]; then
        say "文件已存在：${target}（换一个名字，或先删除旧文件）"
        return 1
    fi
    mkdir -p "$(dirname "$target")" || return 1
    chmod 700 "$(dirname "$target")" 2>/dev/null || true
    "$KEYGEN_BIN" -t ed25519 -N "" -C "bot-manager" -f "$target" </dev/null >/dev/null 2>&1 || {
        say "生成失败：ssh-keygen 无法写入 $target"
        return 1
    }
    chmod 600 "$target" 2>/dev/null || true
    say "[生成密钥] 私钥：$target"
    say "[生成密钥] 公钥：$target.pub"
    cat "$target.pub"
    return 0
}

# 客户端账号的 sshd 配置通常禁用密码登录，
# 标准做法是用 root + 管理员私钥把公钥写进该账号的 authorized_keys。
install_public_key_via_admin() {
    local account="$1" pubfile="$2"
    [ -f "$ADMIN_KEY_PATH" ] || return 2
    case "$account" in ""|*[!A-Za-z0-9._-]*) return 2 ;; esac
    local encoded output
    encoded="$(base64 < "$pubfile" | tr -d '\n')"
    output="$(run_admin_script 2>&1 <<REMOTE
set -eu
account='$account'
encoded='$encoded'
home="\$(getent passwd "\$account" | cut -d: -f6)"
[ -n "\$home" ] || { echo BM_KEY_NO_USER; exit 3; }
install -d -o "\$account" -g "\$account" -m 700 "\$home/.ssh"
touch "\$home/.ssh/authorized_keys"
line="\$(printf '%s' "\$encoded" | base64 -d)"
grep -qxF "\$line" "\$home/.ssh/authorized_keys" 2>/dev/null || printf '%s\n' "\$line" >> "\$home/.ssh/authorized_keys"
chmod 600 "\$home/.ssh/authorized_keys"
chown "\$account:\$account" "\$home/.ssh/authorized_keys"
echo BM_KEY_OK
REMOTE
)"
    printf '%s' "$output" | grep -q BM_KEY_OK && return 0
    say "[安装公钥] 管理员通道失败：$(printf '%s' "$output" | tail -2 | tr '\n' ' ')"
    return 1
}

install_public_key() {
    if ! resolve_public_key; then
        alert "找不到公钥" "同目录下没有 $KEY_PATH.pub，也无法从私钥推导（私钥可能有口令）。
请先在终端执行：
ssh-keygen -y -f \"$KEY_PATH\" > \"$KEY_PATH.pub\""
        return 1
    fi
    local pubfile="$RESOLVED_PUB"
    [ -f "$KEY_PATH.pub" ] || say "[安装公钥] 未找到 .pub，已从私钥临时推导公钥"

    # 优先管理员通道：客户端专用账号通常禁止密码登录
    if [ -f "$ADMIN_KEY_PATH" ]; then
        say "[安装公钥] 通过管理员私钥写入 $SERVER_USER 的 authorized_keys"
        if install_public_key_via_admin "$SERVER_USER" "$pubfile"; then
            cleanup_resolved_key
            say "[安装公钥] 成功"
            alert "已安装" "公钥已写入 $SERVER_USER 的 authorized_keys，现在可以点「测试连接」验证。"
            return 0
        fi
        say "[安装公钥] 改为尝试服务器登录密码（客户端账号通常禁用密码，失败属正常）"
    fi

    local server_password=""
    if [ "${BM_PASSWORD_STDIN:-0}" = "1" ]; then
        # GUI 通过 stdin 管道传密码，避免出现在 argv 或环境变量里
        IFS= read -r server_password || true
    else
        server_password="$(prompt_secret "服务器登录密码" "输入 $SERVER_USER@$SERVER_HOST 的登录密码，用于把公钥追加到 authorized_keys。")" || return 1
    fi
    [ -z "$server_password" ] && {
        cleanup_resolved_key
        say "[安装公钥] 没有可用的管理员私钥，也没有输入服务器登录密码，已取消"
        return 1
    }

    ensure_dirs
    local helper="$CFG_DIR/askpass-server-$$.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "$server_password" > "$helper"
    chmod 700 "$helper"

    local output
    output="$(SSH_ASKPASS="$helper" SSH_ASKPASS_REQUIRE=force \
        "$SSH_BIN" -p "$SERVER_PORT" -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$KNOWN_HOSTS" -o PreferredAuthentications=password \
        -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 \
        "$SERVER_USER@$SERVER_HOST" \
        'mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && echo BM_KEY_OK' \
        < "$pubfile" 2>&1)"
    rm -f "$helper"
    cleanup_resolved_key

    if printf '%s' "$output" | grep -q 'BM_KEY_OK'; then
        say "[安装公钥] 成功"
        alert "已安装" "公钥已追加到服务器 authorized_keys，现在可以点「测试连接」验证。"
    else
        say "[安装公钥] 失败：$(printf '%s' "$output" | tail -3 | tr '\n' ' ')"
        if [ "$SERVER_USER" != "root" ]; then
            say "[安装公钥] 提示：客户端专用账号通常禁用密码登录。请在「设置…」里配置 root 管理员私钥路径，客户端会优先用它安装公钥。"
        fi
        alert "安装失败" "$(printf '%s' "$output" | tail -5)"
        return 1
    fi
}

# ---------------------------------------------------------------- 密码重置
# 复用服务端既有脚本（root + 管理员私钥），不修改服务器。
# 客户端私钥的 authorized_keys 是 restrict,command="/bin/false"，只能端口转发。

reset_remote_panel() {
    run_admin_script <<'REMOTE'
set -eu
python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import tempfile
import time

path = Path("/etc/bot-manager/credentials.json")
if not path.is_file():
    raise SystemExit("现有服务凭据不存在，请先检查服务端安装状态")
backup = str(path) + ".bak." + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "." + secrets.token_hex(3)
shutil.copy2(path, backup)
os.chmod(backup, 0o600)
password = secrets.token_urlsafe(18)
salt = secrets.token_bytes(16)
digest = hashlib.scrypt(password.encode(), salt=salt, n=2**14, r=8, p=1, dklen=32)
fd, temporary = tempfile.mkstemp(prefix=".credentials.", dir=path.parent)
try:
    with os.fdopen(fd, "w") as handle:
        json.dump({"username": "admin", "salt": salt.hex(), "hash": digest.hex()}, handle)
        handle.write("\n")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
print("Username: admin")
print("New password: " + password)
print("Backup: " + backup)
PY
systemctl restart bot-manager.service
systemctl is-active --quiet bot-manager.service
printf 'Panel password reset completed. Save the password shown above.\n'
REMOTE
}

reset_remote_astrbot() {
    run_admin_script <<'REMOTE'
set -eu
config=/var/lib/astrbot/data/cmd_config.json
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
backup="$config.bak.dashboard-password.$stamp"
cp -p "$config" "$backup"
username="$(python3 - "$config" <<'PY'
import json
import sys
payload = json.load(open(sys.argv[1], encoding="utf-8-sig"))
print(str((payload.get("dashboard") or {}).get("username") or "astrbot"))
PY
)"
password="$(python3 - <<'PY'
import secrets
print(secrets.token_urlsafe(18))
PY
)"
helper="$(mktemp)"
trap 'rm -f "$helper"' EXIT
cat >"$helper" <<'PY'
import sys
from astrbot.cli.commands.cmd_conf import (
    _load_config,
    _save_config,
    _set_dashboard_password,
    _validate_dashboard_password,
)

password = sys.stdin.read().rstrip("\n")
validated = _validate_dashboard_password(password)
config = _load_config()
_set_dashboard_password(config, validated)
_save_config(config)
PY
chown astrbot:astrbot "$helper"
chmod 0500 "$helper"
if ! printf '%s\n' "$password" |
  runuser -u astrbot -- sh -c \
    'cd /var/lib/astrbot && HOME=/var/lib/astrbot exec /opt/astrbot/tools/astrbot/bin/python "$1"' \
    sh "$helper"
then
  cp -p "$backup" "$config"
  echo "AstrBot password command failed; configuration was restored." >&2
  exit 1
fi
rm -f "$helper"
trap - EXIT
if ! systemctl restart astrbot.service; then
  cp -p "$backup" "$config"
  systemctl restart astrbot.service || true
  echo "AstrBot restart failed; configuration was restored." >&2
  exit 1
fi
attempt=0
while [ "$attempt" -lt 40 ]; do
  if systemctl is-active --quiet astrbot.service &&
     ss -ltn 2>/dev/null | awk '$4 ~ /:6185$/ {found=1} END {exit !found}'; then
    break
  fi
  attempt=$((attempt + 1))
  sleep 0.5
done
if [ "$attempt" -ge 40 ]; then
  cp -p "$backup" "$config"
  systemctl restart astrbot.service || true
  echo "AstrBot verification failed; configuration was restored." >&2
  exit 1
fi
echo "AstrBot dashboard password reset completed."
echo "  Username: $username"
echo "  New password: $password"
echo "  Backup: $backup"
echo "Save the password now; it cannot be recovered later."
REMOTE
}

reset_remote_snowluma() {
    run_admin_script <<'REMOTE'
set -eu
container="$(docker ps -a --format '{{.Names}} {{.Image}}' | awk 'tolower($0) ~ /snowluma|snow-luma/ {print $1; exit}')"
if [ -z "$container" ]; then
  echo "SnowLuma container not found." >&2
  exit 1
fi
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
docker exec "$container" sh -c '
  set -eu
  file=/app/data/config/webui.json
  if [ -f "$file" ]; then
    cp "$file" "$file.bak.'"$stamp"'"
    rm -f "$file"
  fi
'
docker restart "$container" >/dev/null
attempt=0
password=""
while [ "$attempt" -lt 30 ]; do
  password="$(docker logs --since "$since" "$container" 2>&1 | sed -nE 's/.*(临时密码: |initial credentials: user=admin password=)([^[:space:]]+).*/\2/p' | tail -n 1)"
  [ -n "$password" ] && break
  attempt=$((attempt + 1))
  sleep 1
done
if [ -z "$password" ]; then
  echo "SnowLuma restarted, but the temporary password was not found in new logs." >&2
  echo "Backup: /app/data/config/webui.json.bak.$stamp" >&2
  exit 1
fi
echo "SnowLuma WebUI password reset completed."
echo "  Username: admin"
echo "  Temporary password: $password"
echo "  Backup: /app/data/config/webui.json.bak.$stamp"
echo "Sign in and replace the temporary password immediately."
REMOTE
}

reset_remote_vnc() {
    run_admin_script <<'REMOTE'
set -eu
container="$(docker ps -a --format '{{.Names}} {{.Image}}' | awk 'tolower($0) ~ /snowluma|snow-luma/ {print $1; exit}')"
if [ -z "$container" ]; then
  echo "SnowLuma container not found." >&2
  exit 1
fi
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
password="$(python3 - <<'PY'
import secrets
print(secrets.token_urlsafe(15))
PY
)"
printf '%s\n' "$password" | docker exec -i "$container" sh -c '
  set -eu
  stamp="$1"
  file=/app/data/config/vnc-password
  backup="$file.bak.$stamp"
  [ -f "$file" ] && cp -p "$file" "$backup"
  IFS= read -r password
  umask 077
  printf "%s\n" "$password" >"$file"
  chown root:root "$file"
  chmod 600 "$file"
' sh "$stamp"
if ! docker restart "$container" >/dev/null; then
  docker exec "$container" sh -c '
    file=/app/data/config/vnc-password
    backup="$file.bak.$1"
    [ -f "$backup" ] && cp -p "$backup" "$file"
  ' sh "$stamp" || true
  echo "SnowLuma restart failed; the previous noVNC password was restored." >&2
  exit 1
fi
attempt=0
while [ "$attempt" -lt 40 ]; do
  if docker exec "$container" sh -c \
    'test -s /root/.vnc/passwd && pgrep -x x11vnc >/dev/null &&
     python3 -c "import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:6081/vnc.html\", timeout=2).read(1)"'; then
    break
  fi
  attempt=$((attempt + 1))
  sleep 0.5
done
if [ "$attempt" -ge 40 ]; then
  docker exec "$container" sh -c '
    set -eu
    file=/app/data/config/vnc-password
    backup="$file.bak.$1"
    [ -f "$backup" ] && cp -p "$backup" "$file"
  ' sh "$stamp" || true
  docker restart "$container" >/dev/null || true
  echo "noVNC verification failed; the previous password was restored." >&2
  exit 1
fi
echo "noVNC password reset completed."
echo "  Username: none"
echo "  New password: $password"
echo "  Backup: /app/data/config/vnc-password.bak.$stamp"
echo "Save the password now; use QQ scan / noVNC to sign in."
REMOTE
}

reset_password() {
    if ! settings_complete; then
        alert "还没有配置" "请先在「设置」里填服务器地址、用户和私钥路径。"
        return 1
    fi
    if [ ! -f "$ADMIN_KEY_PATH" ]; then
        alert "缺少管理员私钥" "密码重置需要 root 管理员私钥：
$ADMIN_KEY_PATH

客户端私钥只能转发端口，不能执行服务器命令。
请在「设置」里填写管理员私钥路径。"
        return 1
    fi

    # 可选参数供 GUI 直接指定目标；不带参数时走原来的菜单选择
    local choice target requested="${1:-}"
    case "$requested" in
        panel)
            target="panel"; choice="集成平台（面板，账号 admin）" ;;
        astrbot)
            target="astrbot"; choice="AstrBot（6185，账号 astrbot）" ;;
        snowluma)
            target="snowluma"; choice="SnowLuma（5099，账号 admin）" ;;
        vnc)
            target="vnc"; choice="noVNC / VNC（6081）" ;;
        "")
            choice="$(choose_list "重置哪个服务的密码？" "通过管理员 SSH 在服务器上执行；旧密码立即失效，新密码只显示一次。" \
                "集成平台（面板，账号 admin）" "AstrBot（6185，账号 astrbot）" \
                "SnowLuma（5099，账号 admin）" "noVNC / VNC（6081）")" || return 1
            [ -z "$choice" ] && return 1
            case "$choice" in
                集成平台*) target="panel" ;;
                AstrBot*)  target="astrbot" ;;
                SnowLuma*) target="snowluma" ;;
                *)         target="vnc" ;;
            esac
            ;;
        *)
            say "未知的重置目标：${requested}（可用：panel / astrbot / snowluma / vnc）"
            return 2
            ;;
    esac

    if ! confirm "重置 $choice" "会备份现有配置并重启对应服务，当前密码立即失效，新密码只显示一次。继续吗？"; then
        return 1
    fi

    say "正在通过管理员通道重置 $choice 密码…"
    local output rc
    case "$target" in
        panel)    output="$(reset_remote_panel 2>&1)";    rc=$? ;;
        astrbot)  output="$(reset_remote_astrbot 2>&1)";  rc=$? ;;
        snowluma) output="$(reset_remote_snowluma 2>&1)"; rc=$? ;;
        vnc)      output="$(reset_remote_vnc 2>&1)";      rc=$? ;;
    esac

    if [ "$rc" -ne 0 ]; then
        say "[$target] 重置失败：$(printf '%s' "$output" | tail -3 | tr '\n' ' ')"
        alert "重置失败" "$(printf '%s' "$output" | tail -8)"
        return 1
    fi

    local password
    password="$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*(New password|Temporary password):[[:space:]]*//p' | tail -1)"
    if [ -z "$password" ]; then
        say "[$target] 服务端没有返回新密码"
        alert "结果异常" "$(printf '%s' "$output" | tail -8)"
        return 1
    fi

    printf '%s' "$password" | pbcopy
    [ "$target" = "panel" ] && keychain_set "panel-password" "$password"
    say "[$target] 密码已重置，已复制到剪贴板"
    alert "密码已重置" "$(printf '%s' "$output" | tail -8)

新密码已复制到剪贴板，请立刻保存。"
}

# ---------------------------------------------------------------- 设置

save_from_prompts() {
    write_settings "$SERVER_HOST" "$SERVER_PORT" "$SERVER_USER" "$KEY_PATH" "$LOCAL_PORT" "$OPEN_BROWSER" "$PANEL_USER" "$ADMIN_KEY_PATH"
}

run_settings() {
    local host port user key local_port admin_key
    host="$(prompt_text "服务器地址" "服务器 IP 或域名" "${SERVER_HOST:-}")" || return
    port="$(prompt_text "SSH 端口" "默认 22" "${SERVER_PORT:-22}")" || return
    user="$(prompt_text "登录用户" "服务器分配的客户端账号（不是 root）" "${SERVER_USER:-}")" || return
    key="$(prompt_text "私钥文件" "私钥的完整路径，例如 ~/.ssh/id_ed25519" "${KEY_PATH:-$HOME/.ssh/id_ed25519}")" || return
    case "$key" in "~/"*) key="$HOME/${key#\~/}" ;; esac
    admin_key="$(prompt_text "管理员私钥" "密码重置用的 root 私钥；客户端私钥只能转发端口" "${ADMIN_KEY_PATH:-$HOME/.ssh/bot_manager_admin__}")" || return
    case "$admin_key" in "~/"*) admin_key="$HOME/${admin_key#\~/}" ;; esac
    local_port="$(prompt_text "本地端口" "隧道在本机监听的端口" "${LOCAL_PORT:-$PANEL_PORT}")" || return

    SERVER_HOST="$host"; SERVER_PORT="$port"; SERVER_USER="$user"; KEY_PATH="$key"; LOCAL_PORT="$local_port"; ADMIN_KEY_PATH="$admin_key"
    write_settings "$SERVER_HOST" "$SERVER_PORT" "$SERVER_USER" "$KEY_PATH" "$LOCAL_PORT" "$OPEN_BROWSER" "$PANEL_USER" "$ADMIN_KEY_PATH"

    if ! [ -f "$KEY_PATH" ]; then
        alert "私钥不存在" "$KEY_PATH 不存在，请重新选择。"
        return
    fi
    # 每个口令只弹一次输入框；取消或留空表示不存
    local pass panel_pw
    pass="$(prompt_secret "私钥口令" "如果这把私钥有口令，填一次会存进钥匙串；没有口令就点取消。" || true)"
    [ -n "$pass" ] && keychain_set "key-passphrase" "$pass"
    panel_pw="$(prompt_secret "面板密码" "面板 admin 的密码，用于「复制密码」（可留空）。" || true)"
    [ -n "$panel_pw" ] && keychain_set "panel-password" "$panel_pw"
    say "设置已保存：$SERVER_USER@$SERVER_HOST:$SERVER_PORT → $LOCAL_PORT"
}

copy_panel_password() {
    local password
    password="$(keychain_get "panel-password")"
    if [ -z "$password" ]; then
        alert "没有面板密码" "在「设置」里填一次面板密码，或到服务器上重置。"
        return 1
    fi
    printf '%s' "$password" | pbcopy
    say "面板密码已复制到剪贴板"
}

show_log() {
    ensure_dirs
    if [ -f "$LOG_FILE" ]; then
        tail -20 "$LOG_FILE"
    else
        say "还没有日志"
    fi
}

# ---------------------------------------------------------------- 菜单

main_menu() {
    load_settings
    local status="未配置"
    if settings_complete; then
        status="$SERVER_USER@$SERVER_HOST · 本地 $LOCAL_PORT"
        if tunnel_pid >/dev/null; then
            status="$status · 已连接"
        fi
    fi

    local choice
    choice="$(choose_list "$APP_NAME $APP_VERSION" "$status" \
        "连接并打开面板" "测试连接" "断开连接" "重置服务密码" \
        "生成密钥…" "安装公钥到服务器…" "复制面板密码" "设置…" "查看日志" "退出")" || exit 0
    [ -z "$choice" ] && exit 0

    case "$choice" in
        "连接并打开面板") connect_panel ;;
        "测试连接")
            if ! settings_complete; then alert "还没有配置" "先到「设置」里填服务器和私钥。"; run_settings; main_menu; return; fi
            test_connection && alert "连接成功" "这把私钥可以登录 $SERVER_USER@${SERVER_HOST}。" || alert "连接失败" "看日志：$LOG_FILE"
            main_menu ;;
        "断开连接") disconnect_panel; main_menu ;;
        "重置服务密码") reset_password; main_menu ;;
        "生成密钥…") generate_key; main_menu ;;
        "安装公钥到服务器…") install_public_key; main_menu ;;
        "复制面板密码") copy_panel_password; main_menu ;;
        "设置…") run_settings; main_menu ;;
        "查看日志") show_log; main_menu ;;
        "退出") exit 0 ;;
    esac
}

# ---------------------------------------------------------------- 自检与诊断

self_test() {
    local failures=0
    check() {
        local label="$1" result="$2"
        if [ "$result" = "0" ]; then
            printf '[OK  ] %s\n' "$label"
        else
            printf '[FAIL] %s\n' "$label"
            failures=$((failures + 1))
        fi
    }

    [ -x "$SSH_BIN" ]; check "ssh 可用" $?
    [ -x "$KEYGEN_BIN" ]; check "ssh-keygen 可用" $?
    command -v osascript >/dev/null 2>&1; check "osascript 可用" $?
    command -v security >/dev/null 2>&1; check "security 可用" $?
    command -v lsof >/dev/null 2>&1; check "lsof 可用" $?
    command -v curl >/dev/null 2>&1; check "curl 可用" $?

    local tmp backup=""
    tmp="$(mktemp -d)"
    # 自检会写一份假配置，先备份真实配置，结束后原样恢复，避免把用户设置冲掉
    if [ -f "$CFG_FILE" ]; then
        backup="$tmp/original.json"
        cp "$CFG_FILE" "$backup" 2>/dev/null
    fi
    write_settings "example.com" "22" "root" "/tmp/key" "17321" "true" "admin" "/tmp/admin_key" >/dev/null 2>&1
    [ -s "$CFG_FILE" ]; check "设置文件可写入" $?
    load_settings
    [ "$SERVER_HOST" = "example.com" ]; check "设置可回读" $?
    if [ -n "$backup" ]; then
        cp "$backup" "$CFG_FILE" 2>/dev/null
    else
        rm -f "$CFG_FILE"
    fi
    rm -rf "$tmp"

    keychain_set "selftest" "value-123" >/dev/null 2>&1
    [ "$(keychain_get "selftest")" = "value-123" ]; check "钥匙串读写" $?
    security delete-generic-password -a "selftest" -s "$KEYCHAIN_SERVICE" >/dev/null 2>&1 || true

    port_listening 1; [ $? -ne 0 ]; check "端口探测（1 未监听）" $?

    printf '\n%s 项失败\n' "$failures"
    [ "$failures" -eq 0 ] && return 0 || return 1
}

diagnose() {
    load_settings
    if ! settings_complete; then
        say "配置不完整，先运行一次图形界面填好设置。"
        return 2
    fi
    say "服务器：$SERVER_USER@$SERVER_HOST:$SERVER_PORT"
    say "私钥：$KEY_PATH"
    say "本地端口：$LOCAL_PORT → 面板 $PANEL_PORT"
    if ! test_connection; then
        return 1
    fi
    if port_listening "$LOCAL_PORT"; then
        say "[隧道] 端口 $LOCAL_PORT 已在监听"
    else
        if ! start_tunnel; then
            say "[隧道] 启动失败"
            tail -8 "$SSH_LOG" 2>/dev/null
            return 1
        fi
        say "[隧道] 已启动（PID ${TUNNEL_PID}）"
    fi
    local pair local_svc state
    for pair in $SERVICE_FORWARDS; do
        local_svc="${pair%%:*}"
        state="未监听"
        port_listening "$local_svc" && state="已转发"
        say "[转发] $local_svc -> $state"
    done
    if panel_healthy "$LOCAL_PORT"; then
        say "[面板] /api/health 200，链路可用"
        local code=0
    else
        say "[面板] 无响应"
        local code=1
    fi
    stop_tunnel >/dev/null 2>&1
    say "[隧道] 已停止"
    return $code
}

# ---------------------------------------------------------------- 入口

trap 'cleanup_askpass' EXIT INT TERM

case "${1:-}" in
    --selftest)
        ensure_dirs
        self_test
        exit $?
        ;;
    --diagnose)
        ensure_dirs
        [ "$UI_MODE" = "gui" ] && detect_ui
        diagnose
        exit $?
        ;;
    --action)
        # 供图形客户端调用：--action <test|connect|disconnect|reset|install-key|gen-key|pub-key|log> [参数]
        action="${2:-}"; arg="${3:-}"
        ensure_dirs
        load_settings
        case "$action" in
            test|connect|reset|install-key)
                if ! settings_complete; then
                    say "还没有配置：请先在设置里填写服务器地址、用户和私钥路径。"
                    exit 3
                fi
                ;;
            disconnect|log|gen-key|pub-key) ;;
            *)
                say "未知动作：${action:-（空）}（可用：test / connect / disconnect / reset / install-key / gen-key / pub-key / log）"
                exit 2
                ;;
        esac
        case "$action" in
            test)        test_connection; exit $? ;;
            connect)     connect_panel; exit $? ;;
            disconnect)  disconnect_panel; exit $? ;;
            reset)       reset_password "$arg"; exit $? ;;
            install-key) BM_PASSWORD_STDIN=1 install_public_key; exit $? ;;
            gen-key)     generate_key_pair "$arg"; exit $? ;;
            pub-key)
                [ -n "$KEY_PATH" ] || { say "还没有配置登录私钥"; exit 3; }
                print_public_key; exit $? ;;
            log)         show_log; exit 0 ;;
        esac
        ;;
    --version)
        printf '%s %s\n' "$APP_NAME" "$APP_VERSION"
        exit 0
        ;;
    --help|-h)
        cat <<HELP
$APP_NAME ${APP_VERSION}（macOS）

  （无参数）      打开终端菜单（BM_UI_MODE=gui 用图形菜单）
  --action 动作   供图形客户端调用：test / connect / disconnect / reset / install-key / gen-key / pub-key / log
  --selftest     环境自检：ssh / 钥匙串 / 配置读写 / 端口探测
  --diagnose     链路诊断：连接测试 → 建隧道 → 四个端口 → 面板健康检查
  --version      版本号
HELP
        exit 0
        ;;
esac

ensure_dirs
load_settings

# 供自动化测试 source 使用：只定义函数与常量，不进菜单
if [ "${BM_SOURCE_ONLY:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

[ "$UI_MODE" = "gui" ] && detect_ui
if [ "$UI_MODE" = "text" ]; then
    say "使用终端菜单（图形菜单：BM_UI_MODE=gui）。"
fi

main_menu
