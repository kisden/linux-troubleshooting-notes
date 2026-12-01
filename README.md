# 服务栈组合故障排查笔记

把「两个容器跑起来」变成「说得清每一层为什么这么配」——nginx + Flask 的最小服务栈，从铺骨架、立基线、破坏、到定位，每一步都留了实测输出与判据。

这是 [linux-troubleshooting-notes](https://github.com/kisden/linux-troubleshooting-notes) 的 **W2 支线**（分支 `w2-service-stack`），与主线的区别在层次：

| | 主线 `main` | 本分支 `w2-service-stack` |
|---|---|---|
| 关注点 | **单机内部**：磁盘、systemd、权限、网络协议、资源调度 | **组件之间的接缝**：compose、nginx、容器网络、代理头 |
| 典型问题 | 磁盘满了、服务起不来、403、DNS 走错存根 | 名字解析不了、配置层级错、端口没发布、真实 IP 丢了 |
| 判据基础 | `/proc`、`dmesg`、`journalctl`、`ss` | `nginx -T`、`compose ps`、`docker inspect` |

单机上每个组件都正常，拼在一起仍然不通，原因几乎总在跨组件的约定上——`upstream` 的名字必须等于 compose 的服务名、`include` 的位置决定指令上下文、`expose` 与 `ports` 是两套机制、TCP 对端地址不会自动变成 HTTP 头。

> 核心方法论：**先建基线，再用单一变量破坏，最后逐项对照基线定位**。没有「正常」的样本，就没有「异常」的判断。

## 📚 分册进度

| 分册 | 主题 | 覆盖的故障类型 | 状态 |
|---|---|---|---|
| 分册一 | 最小可跑链路 | 镜像拉取失败（DNS）、容器重启循环（配置语义冲突）、日志字段丢失、监听边界收窄 | ✅ 已完成 |
| 分册二 | 四个破坏实验 | 计划中 | ⏳ |
| 分册三 | 依赖与就绪顺序 | 计划中 | ⏳ |
| 分册四 | HTTPS 与日志轮转 | 计划中 | ⏳ |
| 分册五 | 盲重建与验收 | 计划中 | ⏳ |

[👉 阅读分册一：最小可跑链路](./handbook/01-最小可跑链路.md)

## 🧭 分册一覆盖了什么

一条 `Windows 浏览器 → 宿主机 80 → nginx → app:5000` 的链路，两个容器、两个端口，却踩完了组合故障的四种形态：

| 故障 | 表面现象 | 真正原因 |
|---|---|---|
| 镜像拉取失败 | 「虚拟机断网了」 | daemon 配的加速域名 NXDOMAIN，而 `ping` 14/14 零丢包 |
| nginx 反复重启 | `up -d` 显示 4/4 全 Started | `duplicate "log_format" name "main"`，`include` 解决位置不解决命名冲突 |
| 日志没有 rt/urt | 页面 200、一切正常 | 删掉重复格式后 `access_log` 回落到内置 `main`，可观测性一起被删了 |
| 外部访问被拒 | 本机 200、浏览器 refused | 80 端口绑到了 `127.0.0.1`，DNAT 只对回环生效 |

第三行是这条支线最想讲的一件事：**故障消失不等于基线完整**。它不报错、不告警，只会在三周后排查 504 时让你发现「日志里没有 urt」。

## 🗂 目录结构

```text
w2-service-stack 分支
├── README.md                        # 本分支总览（本文件）
├── LICENSE                          # MIT
├── .gitattributes                   # 统一 LF，避免 .sh 带 CRLF 后报 bad interpreter
├── .gitignore                       # 排除缓存、运行产物、基线快照
├── handbook/
│   └── 01-最小可跑链路.md            # 分册一：环境基线 + 四类故障 + 判据 + 五个脚本
├── scripts/
│   ├── stack-check.sh               # 五维健康检查，支持基线保存与漂移比对
│   ├── nginx-config-audit.sh        # 静态审计：同名 log_format / 引用 / include 层级 / 上下文
│   ├── nginx-timing-log-fix.sh      # 修冲突并把 rt/urt 补回来，语法不过自动回滚
│   ├── header-passthrough-trace.sh  # 三路取证：页面值 / 生效配置 / 挂载文件
│   └── port-exposure-map.sh         # 暴露面地图：谁发布了端口、绑在哪、是否绕过网关
└── images/
    └── 01-*.png                     # 7 张实测截图（基线 / DNS / 启动 / 监听边界）
```

## 🚀 快速开始

本分支的脚本针对「nginx 作网关 + 一个后端服务」的 compose 栈，默认容器名 `w2-nginx` / `w2-app`，全部参数可用选项覆盖。

```bash
# 拉取支线（与 main 无共同祖先，是独立历史）
git clone -b w2-service-stack https://github.com/kisden/linux-troubleshooting-notes.git
cd linux-troubleshooting-notes
chmod +x scripts/*.sh

# 已经在本地克隆过主仓库的，直接切过去
git fetch origin w2-service-stack
git switch w2-service-stack

# 1. 先存一份基线（正常态时跑）
sudo ./scripts/stack-check.sh --save /var/lib/baseline/stack.env

# 2. 改完配置再跑，看有没有漂移
./scripts/stack-check.sh --diff /var/lib/baseline/stack.env

# 3. 容器起不来时：审计静态配置（不依赖 docker exec）
./scripts/nginx-config-audit.sh -d nginx/conf.d -c w2-nginx

# 4. 日志没有 rt/urt：修格式并验证
./scripts/nginx-timing-log-fix.sh --dry-run
./scripts/nginx-timing-log-fix.sh

# 5. 真实 IP 显示成 172.x：三路取证定位
./scripts/header-passthrough-trace.sh -u http://192.168.153.128/

# 6. 查暴露面：有没有服务绕过网关
./scripts/port-exposure-map.sh -p w2-stack -g nginx
```

## 🔍 六个必须背下来的判据

| 判据 | 具体值 | 用来判断什么 |
|---|---|---|
| 端口映射成功 | `0.0.0.0:80->80/tcp` | `docker ps` 的 PORTS 列有箭头才算发布到宿主机 |
| 只 expose 的样子 | `5000/tcp`，无箭头 | 没有箭头 = 只在容器网络内可见 |
| 配置真实来源 | `docker exec <c> nginx -T` | 输出合并后的配置，不是你以为的那份 |
| 真实 IP 是否透传 | 页面 X-Real-IP 显示 `192.168.153.1` | 显示 `172.x` 说明头没传或配置没挂载 |
| 后端有没有收到 | 日志 `urt` 有值 | 有值 = 后端回了；`-` = 没等到 |
| 服务是否真在听 | `ss -lntp` 的监听地址 | `0.0.0.0` 还是 `127.0.0.1`，这是命名空间边界线 |

## 🧠 十条排障原则

1. **基线先行**：没有「正常」的样本，就没有「异常」的判断。
2. **单一变量**：一次只改一处，改完立刻复验。
3. **`Started` 不是健康**：以 `compose ps` 的 STATUS 与 PORTS 为准。
4. **重启循环第一动作是读日志**，不是 `up` 重来、不是 `down && up`。
5. **配置有三个副本**：宿主机文件、容器内文件、进程生效配置；不一致时以 `nginx -T` 为准。
6. **层级合法 ≠ 名称唯一**：`include` 解决位置，不解决冲突。
7. **修好 ≠ 修对**：修完必须复跑基线，确认没把可观测性一起修掉。
8. **IP 通 ≠ 域名可解析**：ICMP、DNS、TCP 三层分开测。
9. **两套 DNS**：宿主机与容器（127.0.0.11）各自独立，别用一套去验另一套。
10. **端口暴露面就是攻击面**：加 `ports` 之前先问「这个服务需要绕过网关吗」。

## 🖥 实验环境

| 项 | 值 |
|---|---|
| 系统 | Ubuntu 24.04.4 LTS，kernel 7.0.0-43-generic |
| 虚拟化 | VMware Workstation，NAT，VMnet8 网关 192.168.153.1 |
| 规格 | 4 vCPU / 4096 MB / 80 GiB，可用内存 3.773 GiB |
| 地址 | 192.168.153.128 |
| 运行时 | Docker Engine + Compose v2 |
| 镜像 | `nginx:1.27-alpine`、`python:3.11-slim` |
| 客户端 | Windows 11 + Edge |

笔记内所有命令、输出、截图均来自上述环境实测；未采集到的数据在正文中标注「本次未采集」，不补写估计值。

## 📜 脚本约定

- 纯 bash，不依赖 jq / python，退出码统一为 `0 通过 / 1 告警 / 2 故障`；
- 每个脚本都带 `-h`，参数可用环境变量或选项覆盖，便于接入 CI 与巡检；
- 涉及写配置的脚本（`nginx-timing-log-fix.sh`）一律先备份、语法不过自动回滚；
- 检查类脚本输出固定检查项，便于 `diff` 两次运行结果。

## 📄 许可

本分支采用 [MIT License](./LICENSE) 发布：笔记与脚本可自由用于学习、教学与生产排障，保留版权声明即可；因直接照搬脚本产生的任何后果，作者不承担责任——排障命令请先在隔离环境验证。

分支内所有命令、输出与截图均来自本人实验环境实测，不含任何真实生产系统地址、账号或凭据。
