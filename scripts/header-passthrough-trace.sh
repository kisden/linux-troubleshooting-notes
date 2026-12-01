#!/usr/bin/env bash
# header-passthrough-trace.sh —— 三路取证判断「真实 IP 为什么没传过去」
#
# X-Real-IP 显示成容器地址时，原因有三种，处置完全不同：
#   1. 配置里根本没写 proxy_set_header
#   2. 写了，但文件没挂进容器 / 改了没 reload
#   3. 文件与生效配置都有，但请求没命中那个 server/location
# 只看页面永远分不清这三者。本脚本同时取三路证据：
#   A 页面实际值（curl 打进去看 app 收到什么）
#   B 生效配置（nginx -T，进程真正加载的那份）
#   C 挂载文件（cat 容器内路径，确认挂载有没有生效）
#
# 用法：
#   ./header-passthrough-trace.sh
#   ./header-passthrough-trace.sh -u http://192.168.153.128/ -c w2-nginx -e 192.168.153.
#   ./header-passthrough-trace.sh --file /etc/nginx/conf.d/app.conf
#
# 注意：只有「从虚拟机外部发起」的请求，X-Real-IP 才是外部客户端地址。
#       在虚拟机里 curl，无论打 127.0.0.1 还是 192.168.153.128，源地址都是虚拟机自己
#       （前者是 docker 网桥 172.x，后者是虚拟机网卡地址），不能用来判断透传是否正常。
#
# 退出码：0 透传正常 / 1 需要人工确认 / 2 明确故障
set -u

URL=${URL:-http://localhost/}
CTN=${CTN:-w2-nginx}
CONF=${CONF:-/etc/nginx/conf.d/app.conf}
EXPECT=${EXPECT:-192.168.153.}
WARN=0
BAD=0

while [ $# -gt 0 ]; do
    case "$1" in
        -u) URL=$2; shift 2 ;;
        -c) CTN=$2; shift 2 ;;
        -f|--file) CONF=$2; shift 2 ;;
        -e) EXPECT=$2; shift 2 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "未知参数: $1（-h 查看用法）" >&2; exit 64 ;;
    esac
done

field() {
    # 从 app 返回的 HTML 表格里取某个字段的值
    printf '%s' "$1" | sed -n "s/.*>$2<\/td><td[^>]*>\([^<]*\)<.*/\1/p" | head -1
}

echo "== 请求 $URL"
CODE=$(curl -s -m 5 -o /tmp/hpt_body.$$ -w '%{http_code}' "$URL" 2>/dev/null)
PAGE=$(cat /tmp/hpt_body.$$ 2>/dev/null)
rm -f /tmp/hpt_body.$$

if [ -z "$PAGE" ]; then
    echo "   [FAIL] 页面无响应（HTTP ${CODE:-000}）：链路断在 nginx 之前，先查监听与端口映射"
    exit 2
fi

HOST=$(field "$PAGE" Host)
XR=$(field "$PAGE" X-Real-IP)
XFF=$(field "$PAGE" X-Forwarded-For)
XFP=$(field "$PAGE" X-Forwarded-Proto)

echo "   HTTP ${CODE}"
echo "   Host              : ${HOST:-<未取到>}"
echo "   X-Real-IP         : ${XR:-<未取到>}"
echo "   X-Forwarded-For   : ${XFF:-<未取到>}"
echo "   X-Forwarded-Proto : ${XFP:-<未取到>}"

# A. 页面证据
echo
echo "== A. 页面实际值"
case "$XR" in
    "")        echo "   [WARN] 页面没有 X-Real-IP 字段：页面结构变了，或请求没到 app"; WARN=$((WARN+1)) ;;
    "(没传)")  echo "   [FAIL] app 收到空头：nginx 完全没有传这个头"; BAD=$((BAD+1)) ;;
    172.*|10.*|192.168.122.*)
               echo "   [FAIL] app 收到容器/内网地址 ${XR}：透传未生效"; BAD=$((BAD+1)) ;;
    "$EXPECT"*) echo "   [OK  ] app 收到 ${XR}，落在期望网段 ${EXPECT}" ;;
    *)         echo "   [WARN] app 收到 ${XR}，不在期望网段：确认请求来源是否为外部客户端"; WARN=$((WARN+1)) ;;
esac

# B/C. 生效配置与挂载文件
echo
echo "== B. 生效配置（nginx -T）"
EFF=$(docker exec "$CTN" nginx -T 2>/dev/null | grep -c 'proxy_set_header[[:space:]]*X-Real-IP' || true)
if [ "${EFF:-0}" -gt 0 ]; then
    echo "   [OK  ] 生效配置里有 ${EFF} 处 proxy_set_header X-Real-IP"
    docker exec "$CTN" nginx -T 2>/dev/null | grep -n 'proxy_set_header[[:space:]]*X-Real-IP' | sed 's/^/        /'
else
    echo "   [FAIL] 生效配置里没有 proxy_set_header X-Real-IP"
    BAD=$((BAD+1))
fi

echo
echo "== C. 容器内挂载文件（$CONF）"
if docker exec "$CTN" test -f "$CONF" 2>/dev/null; then
    FILEHIT=$(docker exec "$CTN" grep -c 'proxy_set_header[[:space:]]*X-Real-IP' "$CONF" 2>/dev/null || true)
    echo "   文件存在，含 ${FILEHIT:-0} 处 X-Real-IP 指令"
    docker exec "$CTN" head -5 "$CONF" 2>/dev/null | sed 's/^/        /'
else
    echo "   [FAIL] 容器内没有 $CONF：挂载路径写错，或根本没挂"
    BAD=$((BAD+1))
    FILEHIT=0
fi

# D. 结论
echo
echo "== 结论"
if [ "${XR:-}" = "" ]; then
    echo "   页面取不到字段：先用 curl -v 确认响应体是 app 的 HTML，而不是 nginx 默认页"
elif [ "${XR:-}" = "(没传)" ]; then
    if [ "${FILEHIT:-0}" -eq 0 ]; then
        echo "   → 配置里压根没写 proxy_set_header X-Real-IP：补指令后 nginx -t && reload"
    else
        echo "   → 文件里有指令，但 app 仍收到空头：确认该指令在命中的 server/location 内，且未被后续配置覆盖"
    fi
elif printf '%s' "${XR:-}" | grep -qE '^(172|10)\.'; then
    if [ "${FILEHIT:-0}" -eq 0 ]; then
        echo "   → 容器内文件没有该指令：挂载没生效，或改的是宿主机上另一份文件"
    elif [ "${EFF:-0}" -eq 0 ]; then
        echo "   → 文件有、生效配置没有：改了没 reload，或挂载路径指向了别的文件"
    else
        echo "   → 文件与生效配置都有，页面仍是容器地址：请求没命中这个 server/location，或被更靠后的指令覆盖"
        echo "     下一步：nginx -T | grep -n 'server_name\|listen\|location'，对照 access.log 确认落点"
    fi
else
    echo "   → 透传正常：页面值与期望网段一致，无需处置"
fi

echo
echo "== 汇总：FAIL ${BAD} 项，WARN ${WARN} 项"
[ "$BAD" -gt 0 ] && exit 2
[ "$WARN" -gt 0 ] && exit 1
exit 0
