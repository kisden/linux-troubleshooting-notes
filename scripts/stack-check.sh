#!/usr/bin/env bash
# stack-check.sh —— 服务栈五维健康检查
#
# 一次跑完五项，输出完全一致的检查项，用于「改配置前后对比」与「故障期对照基线」。
# 五项分别是：端口暴露面、容器状态、生效配置、真实 IP 透传、访问日志字段。
#
# 用法：
#   ./stack-check.sh                                  # 默认容器名 w2-nginx / w2-app
#   ./stack-check.sh -n my-nginx -a my-app -u http://127.0.0.1/
#   ./stack-check.sh -e 10.0.0.                          # 期望的客户端网段前缀
#   ./stack-check.sh --save /var/lib/baseline/stack.env  # 存一份基线
#   ./stack-check.sh --diff /var/lib/baseline/stack.env  # 与基线逐项比对
#
# 退出码：0 全部通过 / 1 有告警 / 2 有失败
set -u

NGINX=${NGINX:-w2-nginx}
APP=${APP:-w2-app}
URL=${URL:-http://localhost/}
LOG=${LOG:-/var/log/nginx/app.access.log}
EXPECT_IP=${EXPECT_IP:-192.168.153.}
MODE=check
BASE=""
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD" 2>/dev/null' EXIT

while [ $# -gt 0 ]; do
    case "$1" in
        -n) NGINX=$2; shift 2 ;;
        -a) APP=$2; shift 2 ;;
        -u) URL=$2; shift 2 ;;
        -l) LOG=$2; shift 2 ;;
        -e) EXPECT_IP=$2; shift 2 ;;
        --save) MODE=save; BASE=$2; shift 2 ;;
        --diff) MODE=diff; BASE=$2; shift 2 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        *) echo "未知参数: $1（-h 查看用法）" >&2; exit 64 ;;
    esac
done

FAIL=0
WARN=0
: > "$TMPD/state"

ok()   { printf '  [PASS] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; WARN=$((WARN + 1)); }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }
kv()   { printf '%s=%s\n' "$1" "$2" >> "$TMPD/state"; }

have() { command -v "$1" >/dev/null 2>&1; }

# ---------- 1. 端口暴露面 ----------
echo "== 1. 端口暴露面"
EXPOSE_MAP=$(docker ps --format '{{.Names}}|{{.Ports}}' 2>/dev/null)
if [ -z "$EXPOSE_MAP" ]; then
    bad "docker ps 无输出：daemon 未运行或无权限（见前置三查）"
    kv expose_map "none"
else
    printf '%s\n' "$EXPOSE_MAP" | sed 's/^/     /'
    NG_LINE=$(printf '%s\n' "$EXPOSE_MAP" | grep -E "^${NGINX}\|" || true)
    APP_LINE=$(printf '%s\n' "$EXPOSE_MAP" | grep -E "^${APP}\|" || true)

    case "$NG_LINE" in
        *"->"*) ok "网关 ${NGINX} 已映射到宿主机（PORTS 列有箭头）" ;;
        "")     bad "找不到网关容器 ${NGINX}" ;;
        *)      bad "网关 ${NGINX} 没有宿主机映射：外部访问必然不通" ;;
    esac
    case "$APP_LINE" in
        *"->"*) warn "后端 ${APP} 也映射到了宿主机：存在绕过网关的入口，属于攻击面" ;;
        *)      ok "后端 ${APP} 只在容器网络内（PORTS 列无箭头）" ;;
    esac
    kv expose_nginx "$(printf '%s' "$NG_LINE" | cut -d'|' -f2)"
    kv expose_app "$(printf '%s' "$APP_LINE" | cut -d'|' -f2)"
fi

# ---------- 2. 容器状态 ----------
echo "== 2. 容器状态"
PS=$(docker ps -a --format '{{.Names}}|{{.Status}}' 2>/dev/null)
printf '%s\n' "$PS" | sed 's/^/     /'
for c in "$NGINX" "$APP"; do
    st=$(printf '%s\n' "$PS" | grep -E "^${c}\|" | cut -d'|' -f2)
    case "$st" in
        "")                 bad "${c} 不存在（可能从未创建或被删除）" ;;
        Up*Restarting*|Restarting*) bad "${c} 处于重启循环：${st}（先看 docker logs，不要反复 up）" ;;
        Up*"("*)            warn "${c} 曾重启过：${st}" ;;
        Up*)                ok "${c} 运行中：${st}" ;;
        Exited*)            bad "${c} 已退出：${st}" ;;
        *)                  warn "${c} 状态异常：${st}" ;;
    esac
    # 记录去掉耗时后的稳定状态，供基线比对
    kv "status_${c}" "$(printf '%s' "$st" | sed -E 's/(Up|Exited)[^(]*/\1/; s/[0-9]+ (second|minute|hour|day|week)s? ago//g' | tr -s ' ')"
done

# ---------- 3. 生效配置 ----------
echo "== 3. 生效配置（nginx -T）"
CONF_LINES=$(docker exec "$NGINX" nginx -T 2>/dev/null | wc -l | tr -d ' ')
if [ "${CONF_LINES:-0}" -gt 0 ]; then
    ok "nginx -T 输出 ${CONF_LINES} 行：配置可被进程读到"
    if docker exec "$NGINX" nginx -T 2>/dev/null | grep -q 'rt=\$request_time'; then
        ok "生效配置里存在 rt=\$request_time"
        kv timing_directive yes
    else
        bad "生效配置里没有 rt=\$request_time：日志不会带耗时字段"
        kv timing_directive no
    fi
else
    bad "nginx -T 无输出：容器内进程未起或容器名不对（用 docker logs 定位）"
    kv timing_directive unknown
fi
kv conf_lines "${CONF_LINES:-0}"

# ---------- 4. 真实 IP 透传 ----------
echo "== 4. 真实 IP 透传"
BODY=$(curl -s -m 5 "$URL" 2>/dev/null)
REALIP=$(printf '%s' "$BODY" | sed -n 's/.*X-Real-IP<\/td><td[^>]*>\([^<]*\)<.*/\1/p' | head -1)
CODE=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$URL" 2>/dev/null)
echo "     请求 ${URL} -> HTTP ${CODE}，页面 X-Real-IP=${REALIP:-<未取到>}"
case "$REALIP" in
    "")           bad "页面上取不到 X-Real-IP 字段：页面结构变了，或请求没到 app" ;;
    "(没传)")     bad "页面显示 (没传)：proxy_set_header 被删或没生效" ;;
    172.*|10.*)   bad "页面显示容器网段地址 ${REALIP}：头没传，或配置没挂载/没 reload" ;;
    "$EXPECT_IP"*) ok "页面显示 ${REALIP}，落在期望网段 ${EXPECT_IP} 内" ;;
    *)            warn "页面显示 ${REALIP}，不在期望网段 ${EXPECT_IP}：确认请求来源" ;;
esac
kv http_code "$CODE"
kv real_ip "$REALIP"

# ---------- 5. 访问日志字段 ----------
echo "== 5. 访问日志字段"
LAST=$(docker exec "$NGINX" tail -1 "$LOG" 2>/dev/null)
if [ -z "$LAST" ]; then
    warn "读不到 ${LOG}：可能路径不同，或还没有请求进来"
    kv log_line ""
else
    echo "     ${LAST}"
    case "$LAST" in
        *rt=*urt=*) ok "日志行含 rt= 与 urt=" ;;
        *)          bad "日志行缺 rt=/urt=：access_log 引用了不含耗时的格式" ;;
    esac
    kv log_line "$LAST"
fi

# ---------- 汇总 ----------
echo
echo "== 结果：FAIL ${FAIL} 项，WARN ${WARN} 项"

case "$MODE" in
    save)
        mkdir -p "$(dirname "$BASE")" 2>/dev/null
        {
            echo "# stack-check baseline $(date '+%F %T')"
            sort "$TMPD/state"
        } > "$BASE"
        echo "== 基线已保存到 ${BASE}"
        ;;
    diff)
        if [ ! -f "$BASE" ]; then
            echo "== 基线文件不存在：${BASE}" >&2
            exit 64
        fi
        echo "== 与基线比对（${BASE}）"
        DRIFT=0
        while IFS='=' read -r k v; do
            case "$k" in ''|'#'*) continue ;; esac
            old=$(grep -E "^${k}=" "$BASE" | head -1 | cut -d= -f2-)
            if [ "$old" != "$v" ]; then
                printf '  [DIFF] %-22s 基线=%s\n         现况=%s\n' "$k" "${old:-<空>}" "${v:-<空>}"
                DRIFT=$((DRIFT + 1))
            fi
        done < <(sort "$TMPD/state")
        if [ "$DRIFT" -eq 0 ]; then
            echo "  与基线完全一致"
        else
            echo "  共 ${DRIFT} 项漂移，按上表逐项确认是有意变更还是故障"
        fi
        ;;
esac

[ "$FAIL" -gt 0 ] && exit 2
[ "$WARN" -gt 0 ] && exit 1
exit 0
