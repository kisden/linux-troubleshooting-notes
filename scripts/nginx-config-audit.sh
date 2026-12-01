#!/usr/bin/env bash
# nginx-config-audit.sh —— nginx 配置静态审计（容器在重启循环里也能跑）
#
# 容器反复重启时 docker exec 必然失败，此时只能审计「宿主机上被挂载的那份文件」。
# 本脚本专查四类「语法通过但运行必炸」的问题：
#   1. log_format 同名重复（nginx.conf 已定义 main，conf.d 再定义一次）
#   2. access_log 引用了不存在的格式名（能启动，但字段全丢）
#   3. include 不在 http 块内（conf.d 顶层就不是 http 上下文）
#   4. http-only 指令写进了 server { }（layering 错误）
#
# 用法：
#   ./nginx-config-audit.sh                        # 审计 ./nginx/conf.d
#   ./nginx-config-audit.sh -d /srv/stack/nginx/conf.d -c w2-nginx
#   ./nginx-config-audit.sh -m /etc/nginx/nginx.conf --no-syntax
#
# 退出码：0 通过 / 1 有告警 / 2 有错误
set -u

CONFD=${CONFD:-nginx/conf.d}
MAIN=${MAIN:-}
CTN=${CTN:-w2-nginx}
SYNTAX=1
WARN=0
ERR=0

while [ $# -gt 0 ]; do
    case "$1" in
        -d) CONFD=$2; shift 2 ;;
        -m) MAIN=$2; shift 2 ;;
        -c) CTN=$2; shift 2 ;;
        --no-syntax) SYNTAX=0; shift 1 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "未知参数: $1（-h 查看用法）" >&2; exit 64 ;;
    esac
done

[ -d "$CONFD" ] || { echo "配置目录不存在：$CONFD" >&2; exit 64; }
FILES=$(find "$CONFD" -maxdepth 1 -name '*.conf' | sort)
[ -n "$FILES" ] || { echo "目录里没有 .conf 文件：$CONFD" >&2; exit 64; }

TMPD=$(mktemp -d); trap 'rm -rf "$TMPD" 2>/dev/null' EXIT

# 主配置：优先用显式 -m，其次从容器里取，取不到就跳过跨文件比对
if [ -z "$MAIN" ] && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CTN"; then
    if docker exec "$CTN" cat /etc/nginx/nginx.conf > "$TMPD/nginx.conf" 2>/dev/null; then
        MAIN="$TMPD/nginx.conf"
    fi
fi
[ -n "$MAIN" ] && [ -f "$MAIN" ] || MAIN=""
SCAN="$FILES"
[ -n "$MAIN" ] && SCAN="$MAIN $FILES"

echo "== 审计范围"
echo "   conf.d : $CONFD"
echo "   主配置 : ${MAIN:-<未取到，跳过跨文件检查>}"
echo "   文件   : $(printf '%s\n' $FILES | wc -l | tr -d ' ') 个 .conf"

# ---------- 1. log_format 同名 ----------
echo
echo "== 1. log_format 名称唯一性"
# shellcheck disable=SC2086
grep -hoE 'log_format[[:space:]]+[A-Za-z0-9_]+' $SCAN 2>/dev/null \
    | awk '{print $2}' | sort | uniq -c | sort -rn > "$TMPD/fmt.txt"
if [ ! -s "$TMPD/fmt.txt" ]; then
    echo "   未发现 log_format 定义"
else
    DUP=0
    while read -r n name; do
        if [ "$n" -gt 1 ]; then
            echo "   [ERR] ${name} 被定义 ${n} 次 —— nginx 启动即报 duplicate \"log_format\" name"
            grep -nE "log_format[[:space:]]+${name}([[:space:]]|$)" $SCAN 2>/dev/null | sed 's/^/         /'
            DUP=$((DUP + 1)); ERR=$((ERR + 1))
        else
            echo "   [OK ] ${name}"
        fi
    done < "$TMPD/fmt.txt"
    # combined 是 nginx 内置格式，自定义同名也会冲突
    if grep -qxE '[[:space:]]*[0-9]+ combined' "$TMPD/fmt.txt"; then
        echo "   [ERR] combined 是内置格式名，不可重复定义"
        ERR=$((ERR + 1))
    fi
    [ "$DUP" -eq 0 ] && echo "   名称无重复"
fi

# ---------- 2. access_log 引用的格式是否存在 ----------
echo
echo "== 2. access_log 引用完整性"
# shellcheck disable=SC2086
grep -hoE 'access_log[[:space:]]+[^;]+' $SCAN 2>/dev/null \
    | awk '{print $NF}' | grep -v '^/' | grep -vx 'off' | sort -u > "$TMPD/ref.txt"
DEFINED=$(awk '{print $2}' "$TMPD/fmt.txt" 2>/dev/null; echo combined)
if [ ! -s "$TMPD/ref.txt" ]; then
    echo "   未发现具名 access_log 引用"
else
    while read -r r; do
        if printf '%s\n' "$DEFINED" | grep -qx "$r"; then
            echo "   [OK ] access_log -> ${r}"
        else
            echo "   [ERR] access_log 引用了未定义的格式 ${r}：nginx 会拒绝加载"
            ERR=$((ERR + 1))
        fi
    done < "$TMPD/ref.txt"
fi

# ---------- 3. include 位置 ----------
echo
echo "== 3. include 位置"
if [ -z "$MAIN" ]; then
    echo "   [SKIP] 没有主配置，无法判断 include 所在层级"
else
    LINE=$(grep -nE 'include[[:space:]]+.*conf\.d/\*\.conf' "$MAIN" | head -1)
    if [ -z "$LINE" ]; then
        echo "   [WARN] 主配置里没有 include conf.d/*.conf：conf.d 下的文件根本不会被读"
        WARN=$((WARN + 1))
    else
        NO=${LINE%%:*}
        # include 之前的 http { 数量减去已闭合的，判断是否在 http 块内
        INHTTP=$(sed -n "1,${NO}p" "$MAIN" | awk '{o=gsub(/\{/,"{"); c=gsub(/\}/,"}"); d+=o-c} END{print d+0}')
        SRV=$(sed -n "1,${NO}p" "$MAIN" | grep -cE '^[[:space:]]*server[[:space:]]*\{')
        if [ "$INHTTP" -ge 1 ] && [ "$SRV" -eq 0 ]; then
            echo "   [OK ] 第 ${NO} 行 include 位于 http 块内（缩进层级 ${INHTTP}）"
            echo "        => conf.d/*.conf 的顶层逻辑上下文就是 http"
        else
            echo "   [ERR] 第 ${NO} 行 include 不在 http 块内：conf.d 顶层写 log_format 会报 not allowed here"
            ERR=$((ERR + 1))
        fi
    fi
fi

# ---------- 4. http-only 指令是否写进 server ----------
echo
echo "== 4. 指令上下文越界"
# shellcheck disable=SC2086
BAD=$(awk '
{
    line=$0
    o=gsub(/\{/,"{"); c=gsub(/\}/,"}")
    if (!insrv && line ~ /^[[:space:]]*server[[:space:]]*\{/) { insrv=1; sd=0 }
    if (insrv && line ~ /^[[:space:]]*(log_format|upstream|proxy_cache_path|geo|map)[[:space:]]/) {
        printf "%s:%d: %s\n", FILENAME, FNR, line
    }
    if (insrv) { sd += o - c; if (sd <= 0) insrv=0 }
}' $SCAN 2>/dev/null)
if [ -n "$BAD" ]; then
    printf '%s\n' "$BAD" | sed 's/^/   [ERR] /'
    echo "   => 这些指令只允许写在 http 上下文，放进 server { } 会被拒绝加载"
    ERR=$((ERR + 1))
else
    echo "   [OK ] 未发现 http-only 指令写进 server 块"
fi

# ---------- 5. 语法检查 ----------
echo
echo "== 5. 语法检查（nginx -t）"
if [ "$SYNTAX" -eq 1 ]; then
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CTN"; then
        OUT=$(docker exec "$CTN" nginx -t 2>&1)
        printf '%s\n' "$OUT" | sed 's/^/   /'
        printf '%s' "$OUT" | grep -q 'syntax is ok' || { ERR=$((ERR + 1)); }
    else
        echo "   [SKIP] 容器 ${CTN} 不在运行，无法做语法检查"
        echo "          静态检查已覆盖最常见的一类启动失败（同名 log_format）"
    fi
else
    echo "   [SKIP] 已按 --no-syntax 跳过"
fi

echo
echo "== 结果：ERR ${ERR} 项，WARN ${WARN} 项"
[ "$ERR" -gt 0 ] && exit 2
[ "$WARN" -gt 0 ] && exit 1
exit 0
