#!/usr/bin/env bash
# stack-break-lab.sh —— 服务栈破坏实验编排器
#
# 用途：把「备份 → 改配置 → 重建/重载 → 观察现象 → 恢复 → 复验」这一套动作
#       固化成命令，保证每次破坏都能原样退回去，每次恢复都有端到端复验。
#
# 五个实验（与笔记 §3 对应）：
#   1   upstream 端口 5000 → 5001      期望 502，errno 111
#   1b  upstream 名字 app → appp       期望容器 Restarting，docker logs 有 [emerg]
#   2   后端 sleep(10)，网关 5s 超时    期望 504，约 5 秒返回
#   3   80 端口只绑 127.0.0.1           本机仍 200，宿主机不通
#   4   后端只绑 127.0.0.1              外部 502，容器内 200
#
# 用法：
#   ./stack-break-lab.sh list                 # 列出五个实验
#   ./stack-break-lab.sh inject 1             # 注入实验 1
#   ./stack-break-lab.sh inject 2 -n          # 只打印将执行的命令，不落盘
#   ./stack-break-lab.sh status               # 当前 HTTP 码 / 容器状态 / 与 .bak 的差异
#   ./stack-break-lab.sh restore              # 从 .bak 还原并复验 200
#
# 环境变量：
#   PROJ=~/w2-stack       项目目录
#   URL=http://localhost/ 端到端探测地址
#   NGINX_CTN / APP_CTN / NGINX_SVC  容器名与服务名
#
# 退出码：0 正常；1 前置条件不满足；3 注入后现象与预期不符

set -u

PROJ="${PROJ:-$HOME/w2-stack}"
URL="${URL:-http://localhost/}"
NGINX_CTN="${NGINX_CTN:-w2-nginx}"
APP_CTN="${APP_CTN:-w2-app}"
NGINX_SVC="${NGINX_SVC:-nginx}"

CONF="$PROJ/nginx/conf.d/app.conf"
APP="$PROJ/app/app.py"
COMPOSE="$PROJ/docker-compose.yml"

DRY=0

say() { printf '%s\n' "$*"; }
die() { printf '[FATAL] %s\n' "$*" >&2; exit 1; }

run() {
    if [ "$DRY" -eq 1 ]; then
        printf '  [dry] %s\n' "$*"
        return 0
    fi
    "$@"
}

need() {
    command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"
}

# 备份只做一次：.bak 一旦存在就不再覆盖，否则第二次破坏会把「已破坏的状态」存成基线
backup() {
    f="$1"
    [ -f "$f" ] || die "找不到 $f（PROJ=$PROJ 是否正确？）"
    if [ -f "$f.bak" ]; then
        say "  沿用已有备份 $f.bak"
    else
        cp -p "$f" "$f.bak" || die "备份失败：$f"
        say "  备份 $f -> $f.bak"
    fi
}

# 端到端探测：只输出「状态码 耗时秒」，curl 失败时状态码为 000
probe() {
    out=$(curl -s -o /dev/null --max-time 25 -w '%{http_code} %{time_total}' "$URL" 2>/dev/null)
    [ -n "$out" ] || out='000 0'
    printf '%s' "$out"
}

expect() {
    want="$1"; note="${2:-}"
    got=$(probe)
    code=${got%% *}
    secs=${got##* }
    if [ "$code" = "$want" ]; then
        say "  [OK]   期望 $want，实测 $code（${secs}s）$note"
    else
        say "  [DIFF] 期望 $want，实测 $code（${secs}s）$note"
        say "         现场与预期不符，先跑 status 看容器状态与配置差异"
        return 1
    fi
}

port_views() {
    say "  [compose 声明] $( (cd "$PROJ" && docker compose port "$NGINX_SVC" 80) 2>&1)"
    say "  [docker 配置]  $(docker port "$NGINX_CTN" 80 2>&1 | tr '\n' ' ')"
    say "  [内核监听]     $(ss -lntp 2>/dev/null | awk '$4 ~ /:80$/ {print $4}' | tr '\n' ' ')"
}

# ---------------------------------------------------------------- 注入

inject_1() {
    backup "$CONF"
    say "== 实验 1：upstream 端口 5000 -> 5001（连接层 / 502 / errno 111）"
    if grep -q 'server app:5001;' "$CONF"; then
        say "  配置已是 5001，跳过 sed"
    else
        run sed -i 's/server app:5000;/server app:5001;/' "$CONF"
    fi
    say "  nginx -t（预期通过——它不检查后端端口是否有进程）"
    run docker exec "$NGINX_CTN" nginx -t
    run docker exec "$NGINX_CTN" nginx -s reload
    expect 502 "（约 0 秒返回，因为连接被立刻拒绝）"
}

inject_1b() {
    backup "$CONF"
    say "== 实验 1b：upstream 名字 app -> appp（配置层 / 容器 Restarting）"
    if grep -q 'server appp:5000;' "$CONF"; then
        say "  配置已是 appp，跳过 sed"
    else
        run sed -i 's/server app:5000;/server appp:5000;/' "$CONF"
    fi
    run docker restart "$NGINX_CTN"
    say "  等 restart 策略拉起容器…"
    [ "$DRY" -eq 1 ] || sleep 3
    say "  容器状态：$(docker ps -a --filter "name=$NGINX_CTN" --format '{{.Status}}' | head -1)"
    say "  docker logs 末尾（证据只在这里，app.error.log 是空的）："
    docker logs --tail 3 "$NGINX_CTN" 2>&1 | sed 's/^/    /'
}

inject_2() {
    backup "$APP"
    say "== 实验 2：后端 index() 插入 sleep(10)，网关 proxy_read_timeout 5s（时序层 / 504）"
    if grep -q 'time.sleep(10)' "$APP"; then
        say "  已有 sleep(10)，跳过改写"
    else
        run python3 - "$APP" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'def index():\n'
new = 'def index():\n    import time; time.sleep(10)\n'
if old not in s:
    raise SystemExit('未找到 def index():，请确认 app.py 结构')
open(p, 'w', encoding='utf-8', newline='\n').write(s.replace(old, new, 1))
PY
    fi
    run docker compose -f "$COMPOSE" up -d --build
    say "  等构建与新容器就绪…"
    [ "$DRY" -eq 1 ] || sleep 4
    expect 504 "（返回耗时应当≈网关超时值 5s）"
}

inject_3() {
    backup "$COMPOSE"
    say "== 实验 3：80 端口只绑 127.0.0.1（映射层 / 宿主不通）"
    if grep -q '127.0.0.1:80:80' "$COMPOSE"; then
        say "  compose 已是 127.0.0.1:80:80，跳过 sed"
    else
        run sed -i 's/- "80:80"/- "127.0.0.1:80:80"/' "$COMPOSE"
    fi
    run docker compose -f "$COMPOSE" up -d
    port_views
    # 这条实验的判据不在本机：127.0.0.1:80 仍然在听，本机 curl 依旧 200
    expect 200 "（本机 200 是正常的——故障只在宿主机侧可见）"
    say "  判据：从宿主机访问 http://<实验机IP>/ 应当不通。"
    say "        本机 curl 通过 ≠ 端口对外可用，这是本实验最容易误判的地方。"
}

inject_4() {
    backup "$APP"
    say "== 实验 4：后端只绑 127.0.0.1（连接层 / 502，容器内却 200）"
    if grep -q 'app.run(host="127.0.0.1"' "$APP"; then
        say "  app.py 已绑 127.0.0.1，跳过 sed"
    else
        run sed -i 's/app.run(host="0.0.0.0"/app.run(host="127.0.0.1"/' "$APP"
    fi
    run docker compose -f "$COMPOSE" up -d --build
    say "  等新容器就绪…"
    [ "$DRY" -eq 1 ] || sleep 4
    expect 502
    say "  对照：容器内直连应当 200"
    docker exec "$APP_CTN" curl -s -o /dev/null -w '    code=%{http_code}\n' http://localhost:5000/ 2>/dev/null \
        || say "    （容器内无 curl，改用 python3 urllib 或 container-probe.sh --probe 5000）"
}

# ---------------------------------------------------------------- 恢复

restore_all() {
    say "== 恢复：从 .bak 还原配置文件"
    restored=0
    for f in "$CONF" "$APP" "$COMPOSE"; do
        if [ -f "$f.bak" ]; then
            run cp -p "$f.bak" "$f" && say "  还原 $f"
            restored=$((restored + 1))
        else
            say "  [SKIP] $f 没有 .bak"
        fi
    done
    [ "$restored" -gt 0 ] || die "没有任何 .bak，无法恢复"
    say "== 重建容器使改动生效（app.py 的改动必须 rebuild）"
    run docker compose -f "$COMPOSE" up -d --build
    say "== 复验端到端"
    [ "$DRY" -eq 1 ] || sleep 4
    expect 200 "（恢复到基线）"
}

# ---------------------------------------------------------------- 只读

status() {
    say "== 项目 $PROJ"
    got=$(probe)
    say "== 端到端 $URL  ->  HTTP ${got%% *}  耗时 ${got##* }s"
    say "== 容器"
    docker ps -a --filter "name=$NGINX_CTN" --filter "name=$APP_CTN" \
        --format '  {{.Names}}  {{.Status}}  {{.Ports}}' 2>/dev/null
    say "== 与 .bak 的差异（空 = 未破坏）"
    found=0
    for f in "$CONF" "$APP" "$COMPOSE"; do
        if [ -f "$f.bak" ]; then
            d=$(diff -u "$f.bak" "$f" 2>/dev/null | sed -n '3,8p')
            if [ -n "$d" ]; then
                found=1
                printf '  -- %s\n' "$f"
                printf '%s\n' "$d" | sed 's/^/     /'
            fi
        fi
    done
    [ "$found" -eq 0 ] && say "  （无差异）"
    say "== 提示：1/1b 只改配置，restore 后 up -d 即可；2/4 改的是 app.py，必须 --build"
}

list_lab() {
    cat <<'EOF'
编号  破坏手法                         预期现象                     证据位置
1     upstream 端口 5000 → 5001        502，约 0s，容器 Up         error.log errno 111
1b    upstream 名字 app → appp         页面打不开，Restarting      docker logs [emerg]
2     后端 sleep(10)，网关超时 5s       504，约 5s，容器 Up         urt / 直连耗时
3     80 只绑 127.0.0.1                宿主不通，本机 200          三层端口视图
4     后端只绑 127.0.0.1               502，容器内 200             ss 的监听地址
EOF
}

usage() {
    sed -n '3,30p' "$0" | sed 's/^# \{0,1\}//'
}

# ---------------------------------------------------------------- 入口

cmd="list"
if [ $# -gt 0 ]; then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) cmd="$1"; shift ;;
    esac
fi
if [ $# -gt 0 ] && { [ "$1" = "-n" ] || [ "$1" = "--dry-run" ]; }; then
    DRY=1
    shift
fi
arg="${1:-}"

case "$cmd" in
    list)    list_lab ;;
    status)  need docker; status ;;
    restore) need docker; restore_all ;;
    inject)
        need docker
        case "$arg" in
            1)  inject_1 ;;
            1b) inject_1b ;;
            2)  inject_2 ;;
            3)  inject_3 ;;
            4)  inject_4 ;;
            *)  die "未知实验编号：${arg:-空}（可选 1 / 1b / 2 / 3 / 4）" ;;
        esac
        ;;
    *) die "未知子命令：$cmd（list / inject / status / restore）" ;;
esac
