#!/bin/bash

# 可选组件默认不启动，用 start --enable <组件名> 按需打开（值可逗号分隔多个，如 --enable kafka）
usage_error()
{
    echo "$1" >&2
    echo "用法：start [--enable <组件名>]（当前支持的可选组件：kafka）" >&2
    exit 1
}

ENABLED_COMPONENTS=""
while [ $# -gt 0 ]
do
    case "$1" in
        --enable)
            [ -n "$2" ] || usage_error "缺少组件名：--enable <组件名>"
            ENABLED_COMPONENTS="$ENABLED_COMPONENTS,$2"
            shift 2
            ;;
        --enable=*)
            [ -n "${1#--enable=}" ] || usage_error "缺少组件名：--enable <组件名>"
            ENABLED_COMPONENTS="$ENABLED_COMPONENTS,${1#--enable=}"
            shift
            ;;
        *)
            usage_error "未知参数：$1"
            ;;
    esac
done
ENABLED_COMPONENTS="${ENABLED_COMPONENTS#,}"

# 组件名写错时宁可启动失败，也不要静默地少启动组件
for component in $(echo "$ENABLED_COMPONENTS" | tr ',' ' ')
do
    case "$component" in
        kafka) ;;
        *) usage_error "不支持的可选组件：$component" ;;
    esac
done

# 用前后逗号包住做整名匹配，避免以后组件名互为前缀时互相误判
is_enabled()
{
    case ",$ENABLED_COMPONENTS," in
        *",$1,"*) return 0 ;;
        *) return 1 ;;
    esac
}

if  [ -n "$TIMEZONE" ]
then
    cp /usr/share/zoneinfo/$TIMEZONE /etc/localtime
    echo $TIMEZONE >/etc/timezone
fi

# 黑盒覆盖率：所有 PHP 入口（FPM / CLI / 队列 worker）都会经过采集器。
# 配置必须在启动 php-fpm 之前写好；pcov.directory 指向项目根目录，只统计项目代码。
COVERAGE_SPOOL="${HARNESS_COVERAGE_DIR:-/var/log/harness-coverage}"
mkdir -p "$COVERAGE_SPOOL"
chmod 0777 "$COVERAGE_SPOOL"

coverage_enabled=1

if [ -z "$PRJ_HOME" ] || [ ! -d "$PRJ_HOME" ] || [ "${HARNESS_COVERAGE:-1}" = "0" ]
then
    coverage_enabled=0
fi

if command -v phpenmod > /dev/null 2>&1
then
    # 清掉上一次启动留下的旧优先级链接，避免同一份配置被加载两次
    rm -f /etc/php/8.4/cli/conf.d/*-harness-coverage.ini
    rm -f /etc/php/8.4/fpm/conf.d/*-harness-coverage.ini

    if [ "$coverage_enabled" = "1" ] && [ -f /usr/local/lib/harness/coverage/coverage_prepend.php ]
    then
        PRJ_HOME_REAL="$(realpath "$PRJ_HOME")"

        cat > /etc/php/8.4/mods-available/harness-coverage.ini <<INI
; priority=99
pcov.enabled=1
pcov.directory="$PRJ_HOME_REAL"
pcov.exclude="~/(vendor|node_modules|\.git)/~"
auto_prepend_file=/usr/local/lib/harness/coverage/coverage_prepend.php
INI

        if [ -f /etc/php/8.4/mods-available/pcov.ini ]
        then
            phpenmod -v 8.4 -s cli pcov > /dev/null 2>&1 || true
            phpenmod -v 8.4 -s fpm pcov > /dev/null 2>&1 || true
        fi

        phpenmod -v 8.4 -s cli harness-coverage > /dev/null 2>&1 || true
        phpenmod -v 8.4 -s fpm harness-coverage > /dev/null 2>&1 || true
    else
        # 显式关闭 PCOV，避免加载扩展后即使不采集也产生插桩开销
        cat > /etc/php/8.4/mods-available/harness-coverage.ini <<'INI'
; priority=99
pcov.enabled=0
INI

        phpenmod -v 8.4 -s cli harness-coverage > /dev/null 2>&1 || true
        phpenmod -v 8.4 -s fpm harness-coverage > /dev/null 2>&1 || true
    fi
fi

if [ -f "$BEFORE_START_SHELL" ]
then
    /bin/bash $BEFORE_START_SHELL
fi

# Orca Server 运行时配置：supervisor 里的 orca-serve-entry 会读取这份文件，
# 必须在 service supervisor start 之前写好。ORCA_PAIRING_ADDRESS 控制配对链接里的地址，
# 默认 127.0.0.1（宿主机通过 -p 6768:6768 访问）；其他机器连接可传宿主机可达地址。
export HOME="${HOME:-/root}"
ORCA_PAIRING_ADDRESS="${ORCA_PAIRING_ADDRESS:-127.0.0.1}"
export ORCA_PAIRING_ADDRESS
mkdir -p /etc/harness-orca
{
    printf 'HOME=%q\n' "$HOME"
    printf 'ORCA_PAIRING_ADDRESS=%q\n' "$ORCA_PAIRING_ADDRESS"
    printf 'ORCA_ALLOW_PUBLIC=%q\n' "${ORCA_ALLOW_PUBLIC:-0}"
} > /etc/harness-orca/runtime.env
chmod 600 /etc/harness-orca/runtime.env

service php8.4-fpm   start > /dev/null &
service nginx        start > /dev/null &
service mariadb      start > /dev/null &
service redis-server start > /dev/null &
service beanstalkd   start > /dev/null &
if is_enabled kafka
then
    # KRaft 元数据的首次格式化、启动与就绪等待都在 kafka 的 init 脚本里
    service kafka start > /dev/null &
fi
service supervisor   start > /dev/null &

wait

if [ -f "$AFTER_START_SHELL" ]
then
    if is_enabled kafka
    then
        # kafka broker 要等 KRaft 元数据加载完才接受请求，等它能应答再往下走
        for i in $(seq 1 60)
        do
            kafka-topics --bootstrap-server 127.0.0.1:9092 --list > /dev/null 2>&1 && break
            sleep 0.5
        done
    fi
    /bin/bash $AFTER_START_SHELL
fi

# 提示词里用 ${HTTP_PORT} 占位宿主机映射 nginx 80 的端口（run 脚本通过 -e HTTP_PORT=... 传入），
# 这里替换成实际值：容器内访问自己始终是 80，容器外浏览器（cda）走宿主机的映射端口。
# 没传或不是数字时按默认 80 处理，避免提示词里出现非法地址
HTTP_PORT=${HTTP_PORT:-80}
case $HTTP_PORT in
    ''|*[!0-9]*) HTTP_PORT=80 ;;
esac
export HTTP_PORT

# 给 claude 的系统提示词要跟着启用的组件走：可选组件的内容在提示词里用 <!-- 组件名 --> ... <!-- /组件名 --> 包着，
# 这里把未启用组件的整块剔除，否则 claude 会去连不存在的服务、查不更新的日志
awk -v enabled=",$ENABLED_COMPONENTS," -v http_port="$HTTP_PORT" '
    BEGIN { n = split(enabled, list, ",") }
    /^<!-- \// { skip = 0; next }
    /^<!-- / {
        skip = 1
        for (i = 1; i <= n; i++) if (list[i] == $2) skip = 0
        next
    }
    !skip { gsub(/\$\{HTTP_PORT\}/, http_port); print }
' /root/.append_system_prompt.md > /tmp/append_system_prompt.md

# 提示词过滤从这份列表取
export ENABLED_COMPONENTS
export PRJ_HOME TIMEZONE ENV CLAUDE_CONFIG_DIR

socat TCP-LISTEN:3425,fork,reuseaddr TCP:host.docker.internal:3425 >>/tmp/socat-3425.log 2>&1 &

# Orca Server 由 supervisor 托管；等它就绪后写入 Claude 启动配置，并创建
# Claude / bash / php-code-logs / mysql-sql-logs / redis-logs / cda-logs / cyc 标签页。
ORCA_START_OK=1
if [ -x /usr/local/lib/harness/orca/orca_start.sh ]
then
    /usr/local/lib/harness/orca/orca_start.sh || ORCA_START_OK=0
else
    echo "[start] 缺少 /usr/local/lib/harness/orca/orca_start.sh" >&2
    ORCA_START_OK=0
fi

# 打印 Orca 客户端配对链接
ORCA_PAIRING_URL="$(/opt/orca-server/bin/orca-ide pair --address "$ORCA_PAIRING_ADDRESS" --json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print(((data.get("result") or {}).get("pairingUrl")) or "")
except Exception:
    print("")
' 2>/dev/null || true)"
if [ -n "$ORCA_PAIRING_URL" ]
then
    printf '%s\n' "$ORCA_PAIRING_URL" > /tmp/orca-pairing-url.txt
    chmod 600 /tmp/orca-pairing-url.txt
    echo
    echo "================ Orca Server ================"
    echo "Orca Server 监听 0.0.0.0:6768（容器端口映射请加 -p 6768:6768）"
    echo "配对链接（Orca 客户端：Settings → Remote Orca Servers → Add server）："
    echo "$ORCA_PAIRING_URL"
    echo "链接保存在 /tmp/orca-pairing-url.txt；换地址可用 orca-ide pair --address <地址> --rotate 重新生成"
    echo "============================================="
fi
if [ "$ORCA_START_OK" != "1" ]
then
    echo "[start] Orca 工作区初始化未完成，请查看 /var/log/supervisor/orca-server-*.log" >&2
fi

# 容器前台保持：由 supervisor / Orca 托管各服务与终端会话
trap 'exit 0' TERM INT
while true
do
    sleep 3600 &
    wait $!
done
