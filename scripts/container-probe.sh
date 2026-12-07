#!/bin/sh
# container-probe.sh —— 镜像里没有 ss / netstat 时，仍能定位「谁在哪个地址上监听」
#
# 背景：python:3.11-slim、distroless 这类精简镜像不带 iproute2，
#       `docker exec <容器> ss -lntp` 会直接返回
#       exec: "ss": executable file not found in $PATH。
#       本脚本按可靠性从高到低给出三条取证路径：
#         1) ss / netstat —— 有就用，输出最完整
#         2) /proc/net/tcp{,6} —— 内核真相，只依赖 awk（busybox 也可）
#         3) socket 连接探测 —— 行为验证：loopback 通 + eth0 拒 = 只听 loopback
#
# 用法：
#   ./container-probe.sh                          # 在容器内执行，列出全部 LISTEN
#   ./container-probe.sh 5000                     # 只看 5000
#   ./container-probe.sh -c w2-app 5000           # 从宿主机经 docker exec 执行
#   ./container-probe.sh -c w2-app --probe 5000   # 追加行为探测（需要 python3）
#
# 说明：/proc/net/tcp 的地址是小端十六进制，直接看得懂的人不多，
#       但这个文件在几乎所有 Linux 镜像里都存在，是最可靠的兜底。

set -u

CTN=""
PORT=""
DO_PROBE=0
PROC="${PROC:-/proc}"          # 便于离线自测：PROC=/tmp/fakeproc

usage() {
    sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--container)
            CTN="${2:-}"
            [ -n "$CTN" ] || { echo "缺少容器名" >&2; exit 1; }
            shift 2 ;;
        -p|--probe)
            DO_PROBE=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            PORT="$1"; shift ;;
    esac
done

# ---------------------------------------------------------------- 路径 1：ss / netstat

native_listen() {
    if command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | awk -v p="$PORT" 'NR>1 { if (p=="" || $4 ~ ":"p"$") print "ss   " $4 }'
        return 0
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk -v p="$PORT" '$1=="tcp"||$1=="tcp6" { if (p=="" || $4 ~ ":"p"$") print "net  " $4 }'
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------- 路径 2：/proc/net/tcp

# inode -> pid，靠扫 /proc/*/fd 的 socket:[inode] 反查；找不到就返回 ?
pid_of_inode() {
    ino="$1"
    for p in "$PROC"/[0-9]*; do
        [ -d "$p/fd" ] || continue
        if ls -l "$p/fd" 2>/dev/null | grep -q "socket:\[$ino\]"; then
            printf '%s' "${p##*/}"
            return 0
        fi
    done
    printf '?'
}

proc_listen() {
    found=0
    for f in "$PROC/net/tcp" "$PROC/net/tcp6"; do
        [ -r "$f" ] || continue
        awk -v want="$PORT" '
        BEGIN { for (i = 0; i < 256; i++) H[sprintf("%02X", i)] = i }
        NR == 1 { next }
        $4 == "0A" {                      # 0A = TCP_LISTEN
            split($2, a, ":")
            ip = a[1]; ph = a[2]
            port = H[substr(ph, 1, 2)] * 256 + H[substr(ph, 3, 2)]
            if (want != "" && port != want) next
            if (length(ip) == 8) {
                addr = H[substr(ip, 7, 2)] "." H[substr(ip, 5, 2)] "." \
                       H[substr(ip, 3, 2)] "." H[substr(ip, 1, 2)]
                fam = "v4  "
            } else {
                if (ip == "00000000000000000000000000000000")      addr = "[::]"
                else if (ip == "00000000000000000000000001000000") addr = "[::1]"
                else                                               addr = "[v6]"
                fam = "v6  "
            }
            printf "proc %s %s:%d inode=%s\n", fam, addr, port, $10
        }' "$f"
        found=1
    done
    [ "$found" -eq 1 ]
}

# ---------------------------------------------------------------- 路径 3：行为探测

behavior_probe() {
    command -v python3 >/dev/null 2>&1 || {
        echo "  python3 不可用，跳过行为探测"
        return 0
    }
    python3 - "$PORT" <<'PY'
import socket, sys, os, subprocess

port = int(sys.argv[1])

def self_ip():
    cand = os.environ.get("PROBE_IP")
    if cand:
        return cand
    try:
        proc = subprocess.run(["hostname", "-i"], capture_output=True)
        out = proc.stdout.decode("utf-8", "ignore").split()
        for ip in out:
            if ip and not ip.startswith("127."):
                return ip
    except Exception:
        pass
    try:
        ip = socket.gethostbyname(socket.gethostname())
        if ip and not ip.startswith("127."):
            return ip
    except Exception:
        pass
    return None

def test(ip):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(1.0)
    try:
        s.connect((ip, port))
        return "OPEN"
    except ConnectionRefusedError:
        return "REFUSED"
    except socket.timeout:
        return "TIMEOUT"
    except OSError as e:
        return "ERR%d" % (e.errno or 0)
    finally:
        s.close()

print("lo", test("127.0.0.1"))
ip = self_ip()
if ip:
    print("eth", test(ip))
    print("ip", ip)
else:
    print("eth", "UNKNOWN")
    print("ip", "-")
PY
}

verdict() {
    lo=$(printf '%s\n' "$1" | awk '$1 == "lo"  {print $2}')
    eth=$(printf '%s\n' "$1" | awk '$1 == "eth" {print $2}')
    eip=$(printf '%s\n' "$1" | awk '$1 == "ip"  {print $2}')
    echo "  行为探测：127.0.0.1 -> $lo   ${eip:-eth0} -> ${eth:-UNKNOWN}"
    case "$lo/$eth" in
        OPEN/REFUSED)
            echo "  结论：只听 loopback。跨容器、跨网卡连接必然被拒（errno 111）。" ;;
        OPEN/OPEN)
            echo "  结论：loopback 与 $eip 都可达，监听在 0.0.0.0 或至少 eth0 上。" ;;
        REFUSED/OPEN)
            echo "  结论：只听 eth0，loopback 反而不通（少见，多见于显式绑定容器 IP）。" ;;
        OPEN/UNKNOWN)
            echo "  结论：只能确认 loopback 在听；eth0 地址取不到，跨网卡可达性未知。" ;;
        REFUSED/REFUSED|TIMEOUT/TIMEOUT)
            echo "  结论：该端口没有进程在监听（或者被 iptables DROP 了，表现为超时而非拒绝）。" ;;
        *)
            echo "  结论：信号不一致（$lo/$eth），先确认端口号与容器是否正确。" ;;
    esac
}

# ---------------------------------------------------------------- 入口

if [ -n "$CTN" ]; then
    # 把脚本自身送进容器执行，避免依赖容器里有没有这个文件
    command -v docker >/dev/null 2>&1 || { echo "宿主机没有 docker 命令" >&2; exit 1; }
    docker cp "$0" "$CTN:/tmp/container-probe.sh" >/dev/null 2>&1 || {
        echo "把脚本复制进容器失败：$CTN" >&2; exit 1; }
    if [ "$DO_PROBE" -eq 1 ]; then
        docker exec "$CTN" sh /tmp/container-probe.sh --probe "$PORT"
    else
        docker exec "$CTN" sh /tmp/container-probe.sh "$PORT"
    fi
    rc=$?
    docker exec "$CTN" rm -f /tmp/container-probe.sh >/dev/null 2>&1
    exit $rc
fi

echo "== 监听地址（端口过滤：${PORT:-全部}）"
if command -v ss >/dev/null 2>&1 || command -v netstat >/dev/null 2>&1; then
    native_listen
else
    out=$(proc_listen)
    if [ -n "$out" ]; then
        echo "   注：ss/netstat 不可用，以下来自 /proc/net/tcp（同一份内核数据）"
        printf '%s\n' "$out" | while read -r tag fam addr inode; do
            ino=${inode#inode=}
            pid=$(pid_of_inode "$ino")
            name=""
            if [ "$pid" != "?" ] && [ -r "$PROC/$pid/comm" ]; then
                name=" ($(cat "$PROC/$pid/comm" 2>/dev/null))"
            fi
            printf '   %s %-16s pid=%s%s\n' "$fam" "$addr" "$pid" "$name"
        done
    else
        echo "   ss / netstat / $PROC/net/tcp 都取不到，改用行为探测"
    fi
fi

if [ "$DO_PROBE" -eq 1 ]; then
    [ -n "$PORT" ] || { echo "--probe 需要指定端口" >&2; exit 1; }
    echo "== 行为探测（从本命名空间发起真实连接）"
    res=$(behavior_probe)
    printf '%s\n' "$res" | sed 's/^/   /'
    verdict "$res"
fi
