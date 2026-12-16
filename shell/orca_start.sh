#!/bin/bash

# Orca Server 启动配置：写入 Claude 的启动参数/环境变量，创建当前项目工作区，
# 启动 Claude agent 终端，并按原 tmux 窗口的命令创建其余终端标签页/分屏。
# 由 /bin/start 在基础服务、系统提示词和 /etc/harness-orca/runtime.env 准备好之后调用。

set -u

ORCA_BIN=/opt/orca-server/bin/orca-ide
PROFILE_SCRIPT=/usr/local/lib/harness/orca/orca_prepare_profile.py
PROMPT_FILE=/tmp/append_system_prompt.md
WORKSPACE_PATH="${PRJ_HOME:-/var/www}"
export ORCA_CLAUDE_PROMPT_FILE="$PROMPT_FILE"

log() { echo "[orca-start] $*"; }
err() { echo "[orca-start] $*" >&2; }

orca_cli() { "$ORCA_BIN" "$@"; }

wait_for_orca() {
    python3 - <<'PY'
import json, os, socket, sys, time

attempts = int(os.environ.get("ORCA_WAIT_ATTEMPTS", "180"))
home = os.environ.get("HOME") or "/root"
config_home = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config")
runtime_file = os.path.join(config_home, "orca", "orca-runtime.json")
deadline = time.time() + attempts * 0.5
last_err = "orca-runtime.json 尚未生成"
while time.time() < deadline:
    try:
        with open(runtime_file, encoding="utf-8") as handle:
            meta = json.load(handle)
        transport = next(
            (item for item in meta.get("transports", []) if item.get("kind") == "unix" and item.get("endpoint")),
            None,
        )
        if not transport or not meta.get("authToken"):
            raise RuntimeError("orca-runtime.json 缺少 unix transport / authToken")
        sock = socket.socket(socket.AF_UNIX)
        sock.settimeout(2)
        sock.connect(transport["endpoint"])
        request = {
            "id": "harness-start-check",
            "authToken": meta["authToken"],
            "method": "status.get",
            "params": {"probe": True},
        }
        sock.sendall((json.dumps(request) + "\n").encode())
        buffer = b""
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            buffer += chunk
            if buffer.endswith(b"\n"):
                break
        sock.close()
        response = json.loads(buffer.decode().strip())
        if response.get("ok") is True and (response.get("result") or {}).get("graphStatus", "ready") == "ready":
            sys.exit(0)
        last_err = str(response.get("error") or response.get("result"))
    except Exception as exc:  # noqa: BLE001
        last_err = str(exc)
    time.sleep(0.5)
print(f"等待 Orca 运行时就绪超时: {last_err}", file=sys.stderr)
sys.exit(1)
PY
}

json_get() {
    python3 -c '
import json, sys
data = json.load(sys.stdin)
result = data.get("result") or {}
expr = sys.argv[1]
try:
    value = eval(expr, {"result": result, "data": data})
except Exception:
    value = ""
print(value if isinstance(value, str) else ("" if value is None else value))
' "$1"
}

ensure_profile_settings() {
    local check_rc=0
    python3 "$PROFILE_SCRIPT" --check || check_rc=$?
    if [ "$check_rc" -eq 0 ]
    then
        log "Orca profile 中的 Claude 启动配置已是最新"
        return 0
    fi
    if [ "$check_rc" -ne 10 ]
    then
        err "检查 Orca profile 配置失败"
        return 1
    fi
    log "写入 Orca profile 中的 Claude 启动配置（需要重启 orca_server）"
    supervisorctl stop orca_server >/dev/null || { err "停止 orca_server 失败"; return 1; }
    sleep 0.5
    if ! python3 "$PROFILE_SCRIPT" --apply
    then
        err "写入 Orca profile 配置失败"
        return 1
    fi
    supervisorctl start orca_server >/dev/null || { err "启动 orca_server 失败"; return 1; }
    wait_for_orca || return 1
}

create_terminal_tab() {
    local title="$1"
    local command="$2"
    local output
    output=$(orca_cli terminal create --worktree "path:$WORKSPACE_PATH" --title "$title" --command "$command" --json) || return 1
    printf '%s' "$output" | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(((data.get("result") or {}).get("terminal") or {}).get("handle") or "")
'
}

split_terminal() {
    local target="$1"
    local command="$2"
    local output
    output=$(orca_cli terminal split --terminal "$target" --direction vertical --command "$command" --json) || return 1
    printf '%s' "$output" | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(((data.get("result") or {}).get("split") or {}).get("handle") or "")
'
}

build_env_exports() {
    local name value quoted
    local out=""
    for name in HOME SHELL CLAUDE_CONFIG_DIR PRJ_HOME HTTP_PORT TIMEZONE ENV ENABLED_COMPONENTS
    do
        value="${!name-}"
        [ -n "$value" ] || continue
        printf -v quoted '%q' "$value"
        out+="export $name=$quoted; "
    done
    printf '%s' "$out"
}

setup_workspace() {
    if [ ! -d "$WORKSPACE_PATH" ]
    then
        err "工作区目录不存在: $WORKSPACE_PATH"
        return 1
    fi

    if ! orca_cli repo add --path "$WORKSPACE_PATH" --kind folder --json >/dev/null
    then
        err "添加 Orca 工作区失败: $WORKSPACE_PATH"
        return 1
    fi

    # 容器重启后 profile 里可能还留着上一轮布局，先清空再按窗口顺序重建
    orca_cli terminal close --worktree "path:$WORKSPACE_PATH" --all --json >/dev/null 2>&1 || true

    local launch_json claude_handle
    launch_json=$(orca_cli agent launch --agent claude --surface terminal --worktree "path:$WORKSPACE_PATH" --json) || {
        err "启动 Claude agent 失败"
        return 1
    }
    claude_handle=$(printf '%s' "$launch_json" | json_get "(result.get('outcome') or {}).get('handle')")
    if [ -z "$claude_handle" ]
    then
        err "启动 Claude agent 未返回终端 handle: $launch_json"
        return 1
    fi
    orca_cli terminal rename --terminal "$claude_handle" --title claude --json >/dev/null 2>&1 || true
    log "Claude agent 已在 Orca 终端启动: $claude_handle"

    local env_exports bash_cmd handle
    env_exports=$(build_env_exports)
    printf -v ws_quoted '%q' "$WORKSPACE_PATH"
    bash_cmd="${env_exports}cd $ws_quoted; clear"

    # 原 tmux 窗口的命令逐条还原为 Orca 终端标签页 / 分屏
    local cmd_php_exception cmd_php_notice cmd_php_module
    local cmd_sql_slow cmd_sql
    local cmd_redis cmd_cda cmd_cyc

    read -r -d '' cmd_php_exception <<'EOF' || true
printf '\033]2;%s\033\\' 'exception-log'; clear; tail -n 100 -F /tmp/php_exception.log | perl -pe 's/(DEBUG)|(INFO)|(ERROR|EXCEPTION)/\e[1;34m$1\e[0m\e[1;33m$2\e[0m\e[1;31m$3\e[0m/gi'
EOF
    read -r -d '' cmd_php_notice <<'EOF' || true
printf '\033]2;%s\033\\' 'notice-log'; clear; tail -n 100 -F /tmp/php_notice.log | perl -pe 's/(DEBUG)|(INFO)|(ERROR|EXCEPTION)/\e[1;34m$1\e[0m\e[1;33m$2\e[0m\e[1;31m$3\e[0m/gi'
EOF
    read -r -d '' cmd_php_module <<'EOF' || true
printf '\033]2;%s\033\\' 'module-log'; clear; tail -n 100 -F /tmp/php_module.log | perl -pe 's/(DEBUG)|(INFO)|(ERROR|EXCEPTION)/\e[1;34m$1\e[0m\e[1;33m$2\e[0m\e[1;31m$3\e[0m/gi'
EOF
    read -r -d '' cmd_sql_slow <<'EOF' || true
printf '\033]2;%s\033\\' 'slow-sql-log'; clear; tail -n 100 -F /var/log/mysql/slow.log | perl -pe 's/(explain)|(Using where)|(Yes)|(No)/\e[1;34m$1\e[0m\e[1;33m$2\e[0m\e[1;31m$3\e[0m\e[1;32m$4\e[0m/g'
EOF
    read -r -d '' cmd_sql <<'EOF' || true
printf '\033]2;%s\033\\' 'sql-log'; clear; tail -n 100 -F /var/log/mysql/mysql.log | perl -pe 's/(Close stmt|Quit|Connect)|(Execute)|(ROLLBACK)/\e[1;34m$1\e[0m\e[1;33m$2\e[0m\e[1;31m$3\e[0m/gi'
EOF
    read -r -d '' cmd_redis <<'EOF' || true
printf '\033]2;%s\033\\' 'action-log'; clear; redis-cli monitor | tee /var/log/redis/redis-cli.log | perl -pe 's/(GET|SET)|(KEYS)|(HGET|HSET)/\e[1;34m$1\e[0m\e[1;33m$2\e[0m\e[1;31m$3\e[0m/gi'
EOF
    read -r -d '' cmd_cda <<'EOF' || true
printf '\033]2;%s\033\\' 'cda-log'; clear; tail -n 100 -F /tmp/chrome/supervisor-*.log
EOF
    cmd_cyc="${env_exports}cd /var/www/chrome_call_your_claude_code/server && node index.js --orca-terminal $claude_handle --log-dir /tmp/chrome/"

    handle=$(create_terminal_tab "bash" "$bash_cmd") || { err "创建 bash 标签页失败"; return 1; }
    handle=$(create_terminal_tab "php-code-logs" "$cmd_php_exception") || { err "创建 php-code-logs 标签页失败"; return 1; }
    handle=$(split_terminal "$handle" "$cmd_php_notice") || { err "php-code-logs 分屏失败"; return 1; }
    handle=$(split_terminal "$handle" "$cmd_php_module") || { err "php-code-logs 分屏失败"; return 1; }
    handle=$(create_terminal_tab "mysql-sql-logs" "$cmd_sql_slow") || { err "创建 mysql-sql-logs 标签页失败"; return 1; }
    handle=$(split_terminal "$handle" "$cmd_sql") || { err "mysql-sql-logs 分屏失败"; return 1; }
    handle=$(create_terminal_tab "redis-logs" "$cmd_redis") || { err "创建 redis-logs 标签页失败"; return 1; }
    handle=$(create_terminal_tab "cda-logs" "$cmd_cda") || { err "创建 cda-logs 标签页失败"; return 1; }
    handle=$(create_terminal_tab "cyc" "$cmd_cyc") || { err "创建 cyc 标签页失败"; return 1; }

    log "已创建 Orca 工作区终端：claude / bash / php-code-logs / mysql-sql-logs / redis-logs / cda-logs / cyc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]
then
    log "等待 Orca Server 就绪"
    if ! wait_for_orca
    then
        err "Orca Server 未就绪，跳过工作区初始化"
        exit 1
    fi

    if ! ensure_profile_settings
    then
        err "Orca profile 配置失败，跳过工作区初始化"
        exit 1
    fi

    if ! setup_workspace
    then
        err "Orca 工作区初始化失败"
        exit 1
    fi
fi
