#!/usr/bin/env bash
# nginx-timing-log-fix.sh —— 修好 log_format 冲突，同时把 rt/urt 补回来
#
# 背景：conf.d 里自定义 log_format main 会与 nginx.conf 内置的同名格式冲突，
# nginx 直接拒绝启动。删掉重复块能让容器起来，但 access_log 会退回内置 main 格式，
# rt=/urt= 随之消失——「修好了」和「修对了」是两件事。
#
# 本脚本一次做完三件事：
#   1. 删掉本文件里所有 log_format 块（含与内置 main 冲突的那个）
#   2. 写入一个唯一命名的格式（默认 w2_timing），带 rt=$request_time urt=$upstream_response_time
#   3. 把所有 access_log 的格式名改指向它，然后 nginx -t -> reload -> 抓一行新日志验证
#
# 用法：
#   ./nginx-timing-log-fix.sh                      # 改 ./nginx/conf.d/app.conf
#   ./nginx-timing-log-fix.sh -f /srv/stack/nginx/conf.d/app.conf -c w2-nginx
#   ./nginx-timing-log-fix.sh --dry-run            # 只打印将要写入的内容
#
# 退出码：0 修复并验证通过 / 1 已改但日志未出现耗时字段 / 2 语法检查失败已回滚
set -u

CONF=${CONF:-nginx/conf.d/app.conf}
CTN=${CTN:-w2-nginx}
FMT=${FMT:-w2_timing}
URL=${URL:-http://localhost/}
LOGPATH=${LOGPATH:-/var/log/nginx/app.access.log}
DRY=0

while [ $# -gt 0 ]; do
    case "$1" in
        -f) CONF=$2; shift 2 ;;
        -c) CTN=$2; shift 2 ;;
        -n) FMT=$2; shift 2 ;;
        -u) URL=$2; shift 2 ;;
        -l) LOGPATH=$2; shift 2 ;;
        --dry-run) DRY=1; shift 1 ;;
        -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
        *) echo "未知参数: $1（-h 查看用法）" >&2; exit 64 ;;
    esac
done

[ -f "$CONF" ] || { echo "配置文件不存在：$CONF" >&2; exit 64; }

TMPD=$(mktemp -d); trap 'rm -rf "$TMPD" 2>/dev/null' EXIT

# 从现有 access_log 里取日志路径，取不到就用默认值
FOUND_LOG=$(grep -hoE 'access_log[[:space:]]+[^[:space:];]+' "$CONF" 2>/dev/null | awk '{print $2}' | grep '^/' | head -1)
[ -n "$FOUND_LOG" ] && LOGPATH=$FOUND_LOG

echo "== 目标文件 : $CONF"
echo "== 格式名称 : $FMT"
echo "== 日志路径 : $LOGPATH"
echo "== 现有 log_format 块："
grep -nE '^[[:space:]]*log_format' "$CONF" | sed 's/^/   /' || echo "   （无）"
echo "== 现有 access_log 行："
grep -nE '^[[:space:]]*access_log' "$CONF" | sed 's/^/   /' || echo "   （无）"

# ---------- 1. 删除所有 log_format 块（到分号结束） ----------
awk '
/^[[:space:]]*log_format[[:space:]]/ { skip=1 }
{
    if (skip) {
        if ($0 ~ /;[[:space:]]*$/) { skip=0 }
        next
    }
    print
}' "$CONF" > "$TMPD/stripped.conf"

# ---------- 2. 构造唯一命名的格式块 ----------
cat > "$TMPD/block.conf" <<EOF
log_format ${FMT} '\$remote_addr - \$remote_user [\$time_local] "\$request" '
                  '\$status \$body_bytes_sent "\$http_referer" '
                  '"\$http_user_agent" rt=\$request_time urt=\$upstream_response_time';
EOF

# 插到第一个 upstream / server 之前，保持「格式定义在使用之前」的阅读顺序
# 路径经 ENVIRON 传入：-v 会解释反斜杠，Windows 盘符路径会被吃掉
BLOCKFILE="$TMPD/block.conf" awk '
NR == 1 && /^[[:space:]]*$/ { next }
!done && /^[[:space:]]*(upstream|server)[[:space:]]*[{ ]/ {
    while ((getline l < ENVIRON["BLOCKFILE"]) > 0) print l
    close(ENVIRON["BLOCKFILE"]); print ""; done=1
}
{ print }
END {
    if (!done) { while ((getline l < ENVIRON["BLOCKFILE"]) > 0) print l }
}' "$TMPD/stripped.conf" > "$TMPD/step1.conf"

# ---------- 3. access_log 改指向新格式 ----------
sed -E "s#^([[:space:]]*access_log[[:space:]]+[^[:space:];]+)[[:space:]]+[A-Za-z0-9_]+;#\\1 ${FMT};#" \
    "$TMPD/step1.conf" > "$TMPD/step2.conf"
# 原先没写格式名的（access_log /path;）补上格式名
sed -E "s#^([[:space:]]*access_log[[:space:]]+[^[:space:];]+);#\\1 ${FMT};#" \
    "$TMPD/step2.conf" > "$TMPD/new.conf"

echo
echo "== 将要写入的内容（log_format 与 access_log 部分）："
grep -nE '^[[:space:]]*(log_format|access_log)' "$TMPD/new.conf" | sed 's/^/   /'

if [ "$DRY" -eq 1 ]; then
    echo
    echo "== --dry-run：未写入磁盘"
    exit 0
fi

# ---------- 4. 落盘（先备份） ----------
BAK="${CONF}.bak.$(date +%Y%m%d%H%M%S)"
cp -p "$CONF" "$BAK"
echo "== 已备份到 $BAK"
cat "$TMPD/new.conf" > "$CONF"

# ---------- 5. 语法闸 ----------
echo
echo "== nginx -t"
if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CTN"; then
    if ! docker exec "$CTN" nginx -t 2>&1 | sed 's/^/   /'; then
        cp -p "$BAK" "$CONF"
        echo "== 语法检查未通过，已回滚 $CONF"
        exit 2
    fi
    if ! docker exec "$CTN" nginx -t 2>&1 | grep -q 'syntax is ok'; then
        cp -p "$BAK" "$CONF"
        echo "== 语法检查未通过，已回滚 $CONF"
        exit 2
    fi
else
    echo "   [SKIP] 容器 $CTN 未运行，无法做语法检查与 reload"
    echo "          文件已写入 $CONF，备份在 $BAK"
    echo "          启动容器后先跑 docker exec $CTN nginx -t，通过再 reload"
    exit 2
fi

# ---------- 6. reload ----------
echo
echo "== reload"
docker exec "$CTN" nginx -s reload 2>&1 | sed 's/^/   /' || {
    echo "   reload 失败，改用 restart"
    docker restart "$CTN" >/dev/null
}

# ---------- 7. 产生一条新请求并验证字段 ----------
echo
echo "== 产生一条新请求并检查日志"
curl -s -o /dev/null -m 5 "$URL" || echo "   [WARN] 请求 $URL 失败"
sleep 1
LAST=$(docker exec "$CTN" tail -1 "$LOGPATH" 2>/dev/null)
echo "   ${LAST:-<读不到日志>}"
case "$LAST" in
    *rt=*urt=*)
        echo "== 通过：新日志已带 rt= 与 urt="
        exit 0
        ;;
    "")
        echo "== 未能读取 $LOGPATH：确认路径，或容器内没有该文件"
        exit 1
        ;;
    *)
        echo "== 日志仍不含 rt=/urt=：确认 access_log 已指向 ${FMT}，且请求命中了这个 server"
        exit 1
        ;;
esac
