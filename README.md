# Hy2 透明代理一键安装包（AC2100 / x86_64 旁路由）

Hysteria2 客户端 + hy2shim 垫片（TCP/UDP 分流 + DNS 中继）+ LuCI 四页菜单。
大陆 IP 直连、国外 TCP/UDP 走 Hy2（UDP 经 mangle TPROXY 交垫片、再经
SOCKS5 UDP ASSOCIATE 进 hysteria，解决浏览器 QUIC/UDP443 直连被墙导致
YouTube 等页面局部一直转圈）。DNS 53 不走 UDP 转发，仍由垫片 5353
分流解析。UDP 接管范围为全部端口（除 53 与大陆/私网/服务器 IP 直连）：
只接 443 能治 QUIC，但游戏、通话、NTP 等 UDP 仍直连被墙或绕路；
全接管的代价是 P2P 打洞类应用经代理 NAT 后可能受限、连接跟踪表多
一份 UDP 会话——垫片会话上限 128、空闲 120 秒回收兜底，菜单可关。

## 安装（一键）
在路由器上执行一条命令，自动下载最新 Release 安装包并安装：
```sh
curl -L https://github.com/Tao314/hy2-ac2100/releases/latest/download/hy2-ac2100.tar.gz | tar xz && cd hy2-ac2100 && ./install.sh
```
无 curl 时可用 wget：
```sh
wget -O- https://github.com/Tao314/hy2-ac2100/releases/latest/download/hy2-ac2100.tar.gz | tar xz && cd hy2-ac2100 && ./install.sh
```
一键装完不问任何东西；节点装完后在 LuCI 参数设置页填，网关默认关，
填好后在服务控制页开启。hysteria 二进制不随包：已有则复用，
否则按架构从 GitHub 下载 v2.14.1。
卸载：`./uninstall.sh`（恢复安装前备份）。

手动替换 LuCI 文件升级时，必须清缓存并重启 uhttpd，否则页面会跑旧控制器（状态显示错、按钮像没反应）：
`rm -rf /tmp/luci-modulecache /tmp/luci-indexcache && /etc/init.d/uhttpd restart`
（install.sh 已自动做这步。）

## UDP 转发开关
默认开。LuCI「服务控制」表里有「UDP 垫片」一行，与 Hy2、TCP 垫片同格式
三按钮：开机自启（已启用/已禁用，UCI `hysteria2.gateway.udp`，未设置视为
开，决定重启/网关开启时是否自动接管，改它不影响当前运行）、运行控制
（停止/开始，立即停/开 UDP 接管，不改自启）、重启（重建 UDP 规则并按
当前运行状态重新应用，不重启垫片进程、TCP 不受影响，已代理包数清零）。
与总开关关系：总开关关则 UDP 也不接管、且不加拒绝（全直连）。
国外 UDP/443（QUIC）永远不进代理：QUIC 套 QUIC 经 Hy2 隧道会把
YouTube 连接速度压到约 1Mbps。网关开时它被明确拒绝（filter FORWARD
REJECT，ICMP port-unreachable，大陆/私网/服务器 IP 不拒绝，DNS 53
不受影响），浏览器立刻回退 TCP 走快路；游戏、通话等其他 UDP 照常
转发。UDP 运行关时同样拒绝，不再因 QUIC 包被默默丢弃而转圈；状态列
标注「443 拒绝回退 TCP」。命令行等效：`hy2gw udp_auto_on|udp_auto_off|
udp_run_on|udp_run_off|udp_restart|udp_status|udp_auto_status`
（`udp_on|udp_off` 为自启+运行一起开关的兼容命令）。

## 内存控制（128MB 机器优先）
| 组件 | RSS 目标 | 措施 |
|---|---|---|
| hy2shim | <4MB（LP 实测空载约 2.1MB、带 UDP 会话约 3.7MB） | TCP 并发上限 128、DNS 并发 32、UDP 会话上限 128 空闲 120 秒回收（超限丢弃）；splice 零拷贝转发不占用户缓冲；UDP 缓冲池复用；madvdontneed（无 GOMEMLIMIT/GOGC、无 socket 缓冲钉死，2026-12-17 SH 油管 390→7300Kbps 实锤）；无逐连接日志 |
| hysteria | 正常约 15MB，四流压力可涨至 36–50MB | socks/http 只听 127.0.0.1；**不设 GOMEMLIMIT/GOGC**（24MiB 致 GC 抖动、36MiB 无效，SH 实测）；看门狗已撤（2026-12-18：缓冲放开后 RSS 正常涨过 32MB 致连环重启，min_free=4MB 下 OOM 0） |
| hy2health | 无常驻 | cron 每分钟 shell 探活，连续失败 3 次切节点、全挂 Fail Open；状态/健康检查报实际生效节点（`active` 指向不存在的段时回退第一个 server 并标 `mismatch`，不报假节点） |
| hy2watchdog | 无常驻 | cron 每分钟查 hysteria VmRSS，超 50MB（正常流量 33–38MB、OOM 区 58MB+）重启 hysteria-client，5 分钟冷却防连环；服务控制页「内存看门狗」开关，UCI `hysteria2.watchdog.enabled` 默认开 |
| 菜单 | 无常驻 | 状态接口不查日志，日志独立接口 2 秒超时 |

## 转发效率
- relay 用 io.Copy：两端都是无 deadline 的 TCPConn（socks 握手后
  清 deadline、接入连接不设 deadline），Go 走 splice(2) 零拷贝，
  数据不进用户态、每连接不占拷贝缓冲（CopyBuffer 会挡住 splice）
- TCP_NODELAY + 64KB socket 收发缓冲
- socks 握手 greeting+request 一次写出，省一个 RTT
- relay 半关闭正确处理（CloseWrite + 15 秒排空）
- DNS 超时 5 秒、并发上限 32
- UDP：TPROXY 原始目的地址经 cmsg 直达垫片（无 NAT 改写、无额外进程）；
  每会话一条 SOCKS5 UDP ASSOCIATE，会话表有界、缓冲池复用；
  回包用 IP_TRANSPARENT 绑原始目的地址发出，客户端无感知

## 性能调优（尽量发挥 Hy2 速度）
UCI `hysteria2.client.*`，菜单「参数设置」可改带宽/Fast Open，
改后重启 Hy2 生效；其余项 uci set 后重启。

| 参数 | 默认 | 说明 |
|---|---|---|
| bw_up / bw_down | 40 / 40 mbps | Brutal 按声明带宽发包，服务端上限 40、两边都 40（实际带宽约 50 的 80%）。填 0 不声明、改走 BBR。bandwidth 段固定带 disableLossCompensation: true（SH 实测无改善也未变差，保持关闭） |
| fast_open | 1 | 首包带数据，建连省一个 RTT（约 200ms 线路感知明显） |
| quic_init_stream_window | 2MiB | 单流初始接收窗口，起步速度 |
| quic_max_stream_window | 4MiB | 单流窗口上限（SH 实测默认；缩到 1MiB 四流全灭，已恢复） |
| quic_init_conn_window | 4MiB | 连接初始窗口 |
| quic_max_conn_window | 6MiB | 连接窗口上限（SH 实测默认；缩到 2MiB 内存峰值更高，已恢复；x86 可调大） |
| quic_max_idle_timeout | 60s | 空闲断开判定 |
| quic_keepalive | 20s | 保活防 CGNAT 的 UDP 映射空闲失效（长空闲后首访卡顿多半是它） |

窗口与内存：窗口是流控上限不是预分配，实际占用随在途数据增长，
连接窗口封顶总接收缓冲；调大窗口只在高带宽×高延迟下提速，
128MB 机器不建议 max_conn_window 超过 16MiB。
MTU：已开 Path MTU Discovery（disablePathMTUDiscovery: false），
PPPoE/隧道叠加时自动探；若出现大包丢、小包通，先查 MTU 再调窗口。
服务端带宽声明同样影响 Brutal，客户端填对了但服务端声明低也会限速。

## 文件体积
| 文件 | 字节 |
|---|---|
| files/bin/hy2shim-mipsle | 2,425,015 |
| files/bin/hy2shim-amd64 | 2,150,552 |
| files/etc/chnroute.ipset | 110,199 |
| install.sh | 8,262 |
| LuCI 菜单（6 文件） | 21,607 |
| 其余脚本 | 约 11,000 |
| 安装包 hy2-ac2100.tar.gz | 见交付说明（目标 <3MB，不含 hysteria） |

二进制已 `-trimpath -ldflags '-s -w -buildid='` 静态编译并 strip。
未用 UPX：mipsle 上 UPX 兼容性与启动解压内存代价不划算，128MB
机器上启动峰值和稳定性优先于省约 1MB 闪存；gzip 打包后体积已达标。

## 边界
- 旁路由模式；DHCP 管不管都保留原配置，只换 DNS 上游
- 与 PassWall/SSR-Plus 不能同时开透明网关（安装时会警告）
- IPv6 不分流：建议关 IPv6 或确保客户端不走 IPv6 出口
- chnroute 每周日 04:30 原子更新（ipset swap，失败保留旧表）
