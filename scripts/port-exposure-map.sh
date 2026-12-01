#!/usr/bin/env bash
# port-exposure-map.sh —— 端口暴露面地图：谁能从宿主机外面进来
#
# 回答三个问题：
#   1. 哪些服务真正发布了端口（有 -> 才算），绑在 0.0.0.0 还是 127.0.0.1
#   2. 哪些服务只有 expose（容器网络内可见），是不是符合「只经网关」的设计
#   3. 有没有服务绕过网关直接对外（攻击面），或反过来网关自己没发布（链路断）
#
# 用法：
#   ./port-exposure-map.sh                          # 项目名取当前目录名
#   ./port-exposure-map.sh -p w2-stack -g nginx     # 指定 compose 项目与网关服务名
#   ./port-exposure-map.sh -g nginx,traefik         # 多个网关
#
# 退出码：0 符合预期 / 1 有告警 / 2 有明确问题
set -u

PROJ=${PROJ:-$(basename "$PWD")}
GATEWAYS=${GATEWAYS:-nginx}
WARN=0
BAD=0

while [ $# -gt 0 ]; do
    case "$1" in
        -p) PROJ=$2; shift 2 ;;
        -g) GATEWAYS=$2; shift 2 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "未知参数: $1（-h 查看用法）" >&2; exit 64 ;;
    esac
done

IDS=$(docker ps -q --filter "label=com.docker.compose.project=${PROJ}" 2>/dev/null)
if [ -z "$IDS" ]; then
    echo "项目 ${PROJ} 下没有运行中的容器。"
    echo "确认：docker compose ls 里的 Name 是否等于 ${PROJ}（可用 -p 指定）"
    exit 2
fi

is_gateway() {
    printf '%s\n' "$GATEWAYS" | tr ',' '\n' | grep -qx "$1"
}

echo "== 项目 ${PROJ}｜网关服务：${GATEWAYS}"
echo

for id in $IDS; do
    read -r NAME SVC < <(docker inspect -f '{{.Name}} {{index .Config.Labels "com.docker.compose.service"}}' "$id" | sed 's#^/##')
    BIND=$(docker inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{$p}}=>{{range $b}}{{if .HostIp}}{{.HostIp}}{{else}}0.0.0.0{{end}}:{{.HostPort}} {{end}}{{end}}' "$id")
    EXPO=$(docker inspect -f '{{range $p, $e := .Config.ExposedPorts}}{{$p}} {{end}}' "$id")

    echo "-- ${SVC:-$NAME}（容器 ${NAME}）"
    echo "   镜像       : $(docker inspect -f '{{.Config.Image}}' "$id")"
    echo "   声明端口   : ${EXPO:-<无>}"

    if [ -z "$BIND" ]; then
        echo "   宿主机映射 : 无（仅容器网络内可见）"
        if is_gateway "${SVC:-$NAME}"; then
            echo "   [FAIL] 网关服务没有发布端口：外部访问必然不通"
            BAD=$((BAD + 1))
        else
            echo "   [OK  ] 后端未暴露到宿主机，符合「只经网关」的设计"
        fi
    else
        echo "   宿主机映射 : ${BIND}"
        for one in $BIND; do
            HOSTIP=${one#*=>}; HOSTIP=${HOSTIP%%:*}
            case "$HOSTIP" in
                127.0.0.1|::1)
                    echo "   [WARN] 只绑回环 ${HOSTIP}：本机通、外部拒绝连接（破坏实验的形态）"
                    WARN=$((WARN + 1))
                    ;;
                0.0.0.0|"")
                    if is_gateway "${SVC:-$NAME}"; then
                        echo "   [OK  ] 网关绑 0.0.0.0：局域网可达，符合设计"
                    else
                        echo "   [FAIL] 后端绑 0.0.0.0：绕过网关的直连入口，属攻击面"
                        BAD=$((BAD + 1))
                    fi
                    ;;
                *)
                    echo "   [WARN] 绑在指定地址 ${HOSTIP}：确认这是有意的"
                    WARN=$((WARN + 1))
                    ;;
            esac
        done
    fi
    echo
done

echo "== 汇总：FAIL ${BAD} 项，WARN ${WARN} 项"
echo "   判据：docker ps 的 PORTS 列有 '->' 才是真的发布；只有 '5000/tcp' 表示仅在容器网络内。"
[ "$BAD" -gt 0 ] && exit 2
[ "$WARN" -gt 0 ] && exit 1
exit 0
