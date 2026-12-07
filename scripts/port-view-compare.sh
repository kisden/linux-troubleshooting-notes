#!/usr/bin/env bash
# port-view-compare.sh —— 同一个端口映射，三个视角并排对照
#
# 为什么需要对照：说「80 端口映射好了」的时候，可能有三个人在说话——
#   compose 文件说一套、docker 的容器配置说一套、内核的监听套接字是另一套。
#   报错时先确认「谁在说话」，再看它说了什么。
#
# 用法：
#   ./port-view-compare.sh                          # 默认 80 / nginx / w2-nginx
#   ./port-view-compare.sh -p 5000 -s app -c w2-app
#   ./port-view-compare.sh -d ~/w2-stack -p 80
#
# 退出码：0 三层一致；1 存在不一致；2 数据取不全（容器不存在 / 权限不足）

set -u

PORT=80
SVC="nginx"
CTN="w2-nginx"
PROJ="."

while [ $# -gt 0 ]; do
    case "$1" in
        -p|--port)      PORT="${2:-80}"; shift 2 ;;
        -s|--service)   SVC="${2:-nginx}"; shift 2 ;;
        -c|--container) CTN="${2:-w2-nginx}"; shift 2 ;;
        -d|--dir)       PROJ="${2:-.}"; shift 2 ;;
        -h|--help)      sed -n '3,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 2 ;;
    esac
done

# 把各种写法归一成三类：all（全部网卡）/ loopback（仅本机）/ specific（指定网卡）
classify() {
    case "$1" in
        "")                     printf 'none' ;;
        *127.0.0.1*|*"[::1]"*)  printf 'loopback' ;;
        *0.0.0.0*|*"[::]"*|*\*:*) printf 'all' ;;
        *)                      printf 'specific' ;;
    esac
}

compose_raw=$( (cd "$PROJ" && docker compose port "$SVC" "$PORT") 2>/dev/null | head -1 )
docker_raw=$(docker port "$CTN" "$PORT" 2>/dev/null | tr '\n' ' ')
kernel_raw=$(ss -lntp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" {print $4}' | tr '\n' ' ')

c_cls=$(classify "$compose_raw")
d_cls=$(classify "$docker_raw")
k_cls=$(classify "$kernel_raw")

printf '== 端口 %s 的三层视图\n' "$PORT"
printf '  1 compose 声明   %-34s [%s]\n' "${compose_raw:-（取不到）}" "$c_cls"
printf '  2 docker 配置    %-34s [%s]\n' "${docker_raw:-（取不到）}" "$d_cls"
printf '  3 内核监听       %-34s [%s]\n' "${kernel_raw:-（无进程监听）}" "$k_cls"

if [ -z "$kernel_raw" ]; then
    echo "结论：内核里没有 :$PORT 的 LISTEN —— 端口根本没被绑上。"
    echo "      先确认容器是否在跑（docker ps），再确认映射是否写进了运行中的容器。"
    exit 2
fi

if [ "$c_cls" = "$d_cls" ] && [ "$d_cls" = "$k_cls" ]; then
    case "$k_cls" in
        all)
            echo "结论：三层一致，监听在全部网卡（0.0.0.0 / [::]），对外可达。" ;;
        loopback)
            echo "结论：三层一致，只绑 127.0.0.1 —— 本机可访问，宿主机与外部一律不通。" ;;
        *)
            echo "结论：三层一致，绑定在指定网卡（$kernel_raw），只对该网段可达。" ;;
    esac
    exit 0
fi

echo "结论：三层不一致 —— 声明与绑定之间存在偏差。"
if [ "$c_cls" != "$d_cls" ]; then
    echo "      compose 与 docker 不同：容器没有按最新 compose 文件重建。"
    echo "      用 docker compose up -d（会 recreate）；只 restart 不会改 HostConfig。"
fi
if [ "$d_cls" != "$k_cls" ]; then
    echo "      docker 配置与内核监听不同：内核里那个 socket 很可能不是这个容器的。"
    echo "      查归属：ss -lntp 'sport = :$PORT' 看 users:(...) 里的 pid，"
    echo "             再与 docker top $CTN / docker inspect -f '{{.State.Pid}}' $CTN 对照。"
    echo "      常见来源：宿主机上另有一个进程占了同一端口（docker 靠 iptables DNAT 转发，"
    echo "              自身不占宿主 socket），或被 firewalld/ufw 改写了转发规则。"
fi
exit 1
