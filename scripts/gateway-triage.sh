#!/usr/bin/env bash
# gateway-triage.sh —— 由「HTTP 状态码 + 容器状态」直接给出该查哪一层
#
# 这张分流表在脑子里过一遍要十秒，写成命令就不会记错：
#   200            → 这条链路是通的，问题不在网关
#   502            → 连接层：nginx 连不上后端（errno 111 / 101 / 104）
#   504            → 时序层：连上了，后端没在超时内回话（errno 110）
#   000 + Restarting → 配置层：nginx 根本没起来，看 docker logs 的 [emerg]
#   000 + Exited   → 容器层：主进程崩溃退出
#   000 + Up       → 映射层：进程活着但端口没暴露出来
#
# 用法：
#   ./gateway-triage.sh                        # 自动探测
#   ./gateway-triage.sh -u http://192.168.153.128/
#   ./gateway-triage.sh --code 502 --status Up # 离线复盘：按已知现象走分流
#
# 退出码：0 通；1 未知；2 连接层；3 时序层；4 容器/配置层；5 映射层

set -u

URL="http://localhost/"
NGINX_CTN="w2-nginx"
APP_CTN="w2-app"
CODE=""
STATUS=""

while [ $# -gt 0 ]; do
    case "$1" in
        -u|--url)       URL="${2:-}"; shift 2 ;;
        -c|--nginx)     NGINX_CTN="${2:-}"; shift 2 ;;
        -a|--app)       APP_CTN="${2:-}"; shift 2 ;;
        --code)         CODE="${2:-}"; shift 2 ;;
        --status)       STATUS="${2:-}"; shift 2 ;;
        -h|--help)      sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 1 ;;
    esac
done

ELAPSED="?"
if [ -z "$CODE" ]; then
    out=$(curl -s -o /dev/null --max-time 25 -w '%{http_code} %{time_total}' "$URL" 2>/dev/null)
    CODE=${out%% *}
    ELAPSED=${out##* }
    [ -n "$CODE" ] || { CODE=000; ELAPSED=0; }
fi
if [ -z "$STATUS" ]; then
    STATUS=$(docker ps -a --filter "name=$NGINX_CTN" --format '{{.Status}}' 2>/dev/null | head -1)
    [ -n "$STATUS" ] || STATUS="(取不到)"
fi

echo "== 观察"
printf '   URL        %s\n' "$URL"
if [ "$ELAPSED" = "?" ]; then
    printf '   HTTP       %s\n' "$CODE"
else
    printf '   HTTP       %s   耗时 %ss\n' "$CODE" "$ELAPSED"
fi
printf '   容器状态   %s = %s\n' "$NGINX_CTN" "$STATUS"

case "$STATUS" in
    *Restarting*|*"Up "*"seconds"*"Restarting"*) DIRTY_RESTART=1 ;;
    *) DIRTY_RESTART=0 ;;
esac

echo "== 判定"
case "$CODE" in
    200)
        echo "   链路通。200 说明 DNS / TCP / 网关转发 / 后端响应全链路成立。"
        echo "   要注意的反而是「200 但内容不对」：查 X-Real-IP 是否到达、access.log 有无 rt/urt。"
        exit 0 ;;
    502)
        echo "   连接层：网关连不上后端。下一步只做一件事——证明「有没有人在听那个地址:端口」。"
        cat <<EOF

   在网关容器里看 errno（最精确的线索）：
     docker exec $NGINX_CTN tail -5 /var/log/nginx/app.error.log

   111 Connection refused → 端口写错 / 服务没起 / 只听 127.0.0.1
   101 Network unreachable → 地址或网络写错
   104 Connection reset    → 后端接了又断（崩溃、协议不匹配）

   再确认后端到底听在哪个地址：
     ./container-probe.sh -c $APP_CTN 5000
     docker exec $APP_CTN curl -s -o /dev/null -w '%{http_code}\n' http://localhost:5000/

   注意：容器内 curl 通不代表网关能连 —— localhost 是容器自己的 loopback。
EOF
        exit 2 ;;
    504)
        echo "   时序层：连接建立了，响应没在约定时间内回来。不要去查端口。"
        cat <<EOF

   先量后端自己的耗时（绕开网关）：
     docker exec $APP_CTN curl -s -o /dev/null -w 'code=%{http_code} time=%{time_total}\n' http://localhost:5000/

   再对照网关的超时设置：
     docker exec $NGINX_CTN nginx -T | grep -E 'proxy_(read|connect)_timeout'

   判据：直连耗时 ≈ 网关返回耗时上限，且都 ≥ proxy_read_timeout → 后端慢，不是链路坏。
   本次实测：网关 5.015s（超时 5s），直连 10.01s（后端 sleep 10）。
EOF
        exit 3 ;;
    000)
        if [ "$DIRTY_RESTART" -eq 1 ]; then
            echo "   配置层：nginx 没起来，被 restart 策略反复拉起。"
            cat <<EOF

   证据只在 docker logs —— 配置解析阶段就退出，文件日志还没被打开：
     docker logs --tail 10 $NGINX_CTN
     docker inspect -f '{{.RestartCount}} {{.State.ExitCode}}' $NGINX_CTN

   典型：[emerg] host not found in upstream "xxx"
        → upstream 里的域名解析失败，nginx 启动即退出。
EOF
            exit 4
        fi
        case "$STATUS" in
            *Exited*)
                echo "   容器层：主进程已退出。看退出码再定方向（137=被 SIGKILL/OOM，1=应用自退）。"
                echo "     docker inspect -f '{{.State.ExitCode}}' $NGINX_CTN"
                echo "     docker logs --tail 20 $NGINX_CTN"
                exit 4 ;;
            *Up*)
                echo "   映射层：进程活着，但端口没通到你以为的那一层。"
                cat <<EOF

    三层端口视图对照：
     ./port-view-compare.sh -p 80 -c $NGINX_CTN

   本机通、宿主不通 → 只绑了 127.0.0.1；本机也不通 → 端口没映射或绑到了别的端口。
EOF
                exit 5 ;;
            *)
                echo "   无法判定：容器状态取不到（容器不存在？名字写错？）"
                echo "     docker ps -a --filter name=$NGINX_CTN"
                exit 1 ;;
        esac ;;
    5??)
        echo "   应用层：网关把请求送到了后端，后端自己报错。"
        echo "     docker exec $NGINX_CTN tail -20 /var/log/nginx/app.error.log"
        echo "     docker logs --tail 30 $APP_CTN"
        exit 1 ;;
    4??)
        echo "   路由/应用层：请求没匹配到预期的 location 或被应用拒绝。"
        echo "     docker exec $NGINX_CTN nginx -T | grep -A5 'server {'"
        exit 1 ;;
    *)
        echo "   未覆盖的状态码 $CODE，先手工确认网关是否在监听：ss -lntp | grep ':80 '"
        exit 1 ;;
esac
