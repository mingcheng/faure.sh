# Faure.sh

[English](README.md) | 简体中文

**稳定的双 WAN 负载均衡与透明代理方案。** `faure.sh` 可将 Debian/Ubuntu 服务器配置为高可用网关，自动完成双 WAN 负载均衡、透明代理（TProxy）及网络参数优化，并提供故障检测与自动恢复能力。

![架构图](./assets/route-arch.png)

## ✨ 主要功能

* **双 WAN 多路径路由**：利用两条上行链路的带宽，例如有线网络 `eth0` 和 USB 网络共享 `eth1`。支持加权 **balance** 模式（ECMP）和可指定主链路的 **failover** 模式（主备切换）；禁用备用链路后也可作为单网卡旁路由使用。
* **连接自动恢复**：
  * **热插拔支持**：检测网卡的接入与移除，例如 USB 调制解调器断开。
  * **启动等待**：等待网络初始化，减少启动阶段的时序冲突。
  * **定期监控**：`monitor-uplink` 定时器每五分钟检查连通性，并修复缺失的路由表或 nftables 表。
* **原生 nftables TProxy**：通过专用规则表，将 LAN 的 IPv4 TCP/UDP 流量交给 Mihomo/Sing-box 等代理后端，并处理 DNS 重定向与策略路由。规则表采用原子替换，不清空宿主机或容器的防火墙。
* **TTL/Hop-Limit 归一化**：将已配置上行接口的 IPv4 TTL 和 IPv6 Hop-Limit 固定为指定值，默认值为 65。这只能减少一种网络共享特征，不能保证无法被识别。通过 `TTL_BYPASS_ENABLED` / `TTL_BYPASS_VALUE` 控制。
* **网络优化**：提供 BBR 拥塞控制及面向网关的 sysctl 参数。
* **流量管理**：提供按月统计流量和限制计费链路转发流量的工具。

## 🚀 快速开始

### 环境要求

* 使用 systemd 的 Debian 系发行版：Debian 11+ 或 Ubuntu 22.04+。尚未测试 RHEL 系发行版。
* Root 权限：安装程序需要通过 `sudo` 或以 `root` 身份运行。
* 安装软件包时需要能够访问互联网。
* 一张或两张网卡。典型双 WAN 拓扑为 `eth0`（LAN/WAN1）加 `eth1`（USB 网络共享/WAN2）；单网卡旁路由只需要 `eth0`。
* Linux 内核 **5.10+** 和 **nftables 0.9.8+**，并支持 nftables TProxy、IPv4 FIB、NAT 及 `inet` 表。Debian/Ubuntu 标准内核通常已提供这些功能；安装程序会安装 `nft` 命令。

透明代理和双 WAN 策略路由目前**仅支持 IPv4**。TTL/Hop-Limit 归一化及流量封锁使用同时覆盖 IPv4/IPv6 的 `inet` 规则，但不提供 IPv6 透明代理。项目附带的 sysctl 配置默认禁用 IPv6。

### 步骤 1 — 克隆仓库

通常将项目放在 `/root/faure.sh`，也可以使用其他路径，包括带空格的路径。安装程序默认使用自身所在目录，也可以通过第一个参数指定项目目录；写入 systemd 单元时会正确引用和转义可执行文件路径。

```bash
sudo git clone https://github.com/mingcheng/faure.sh.git /root/faure.sh
cd /root/faure.sh
```

### 步骤 2 — 运行安装程序

安装程序是幂等的：重复运行会更新 sysctl/systemd 文件，但**不会覆盖**已有的 `/etc/faure/config.sh`。安装软件包前会检查平台、包管理器、systemd 可用性及必要的项目文件；安装失败时返回非零状态。

已有部署请在**替换旧版项目目录之前**阅读[从旧版防火墙迁移](#从旧版防火墙迁移)。

```bash
sudo ./install.sh
```

安装程序会：

1. 安装所需软件包，例如 `iproute2`、`nftables`、`netplan.io`、`vnstat`、`jq` 等。
2. 将 [sysctl.d/](sysctl.d/) 中的参数复制到 `/etc/sysctl.d/`，将 [modules-load.d/](modules-load.d/) 中的启动模块列表复制到 `/etc/modules-load.d/`，使 `nf_conntrack_*` 等参数能够在启动时生效。
3. 将 [systemd/](systemd/) 中的单元复制到 `/etc/systemd/system/`，将 `ExecStart` 路径替换为实际项目目录，并启用相应单元。**不会立即启动路由服务或应用 sysctl 参数**，以便先完成配置。
4. 首次安装时创建带注释模板的 `/etc/faure/config.sh`。
5. 为 [scripts/](scripts/) 中的脚本设置可执行权限。

安装程序不会覆盖 `/etc/nftables.conf`、启用 `nftables.service`、卸载 Docker 的防火墙依赖或加载全局规则集。路由服务只管理自己的表；如果系统已经启用 `nftables.service`，多路径路由配置会在它之后执行。

如需不重启系统就应用内核参数：

```bash
sudo systemctl restart systemd-modules-load.service
sudo sysctl --system
```

### 步骤 3 — 配置运行环境

`faure.sh` 从 [scripts/config.sh](scripts/config.sh) 读取默认值。为了便于升级，**不要直接修改该文件**，而应在以下位置之一设置覆盖值，按顺序使用第一个存在的文件：

| 优先级 | 路径 | 典型用途 |
| ---: | --- | --- |
| 1 | `$FAURE_CONFIG`（环境变量） | 单次运行或测试 |
| 2 | `/etc/faure/config.sh` | **推荐**的系统级配置 |
| 3 | `/etc/default/faure` | Debian 风格的替代位置 |

覆盖文件的优先级高于环境变量，环境变量的优先级高于默认值。

`/etc/faure/config.sh` 示例：

```bash
export IF1="enp1s0"            # primary uplink
export IF2="enx001122334455"   # secondary uplink (USB tether)
export LAN_NET="192.168.1.0/24"
export TPROXY_PORT="8848"      # must match your Clash/Sing-box listener
export WEIGHT1=1               # ECMP weight in 1..256
export WEIGHT2=2               # IF2 gets twice the share

# Multi-gateway egress mode (only when BOTH uplinks are UP):
#   balance  - ECMP load balancing using WEIGHT1/WEIGHT2 (default)
#   failover - active/standby; only $PRIMARY_IF is used while it is UP,
#              the other uplink takes over automatically on failure.
export MULTIPATH_MODE="balance"
export PRIMARY_IF="IF1"        # used only when MULTIPATH_MODE=failover

# TTL/Hop-Limit normalization: 65 becomes 64 after one further routing hop.
# This does not hide other tethering fingerprints.
# export TTL_BYPASS_ENABLED=1
# export TTL_BYPASS_VALUE=65
```

其中，`IF1` / `IF2` 分别指定主、备用上行接口；`WEIGHT1` / `WEIGHT2` 指定 ECMP 权重。上例中备用链路的权重为主链路的两倍。模式设置仅在两条链路都健康时生效；`PRIMARY_IF` 使用逻辑名称 `IF1` 或 `IF2`，不是实际网卡名称。

单网卡旁路由可让 LAN 客户端和上游共用一张物理网卡，并显式禁用备用链路：

```bash
export IF1="enp1s0"
export IF2=""
export LAN_IF="$IF1"
export LAN_NET="192.168.1.0/24"
```

配置、监控及验证脚本都会自动读取覆盖文件。

LAN 子网必须使用规范的网络地址，例如 `192.168.1.0/24`，而不是 `192.168.1.2/24`。
数字路由表编号之间、策略规则优先级之间均不得重复，也不能占用系统保留的表和规则。
具体范围与顺序要求见[配置参考（英文）](scripts/README.md#configuration)。
无效的模式专用参数会在删除主路由表中的默认路由之前被拒绝；单链路运行时则忽略这些参数。

### 步骤 4 — 配置 netplan 接口地址

根据实际网卡修改 [netplan/](netplan/) 中的 YAML 示例，将其复制到 `/etc/netplan/` 后应用：

```bash
sudo cp netplan/90-static.yaml /etc/netplan/
sudo chmod 600 /etc/netplan/90-static.yaml
sudo netplan apply
```

确认接口已经获得 IP 地址：

```bash
ip -br addr show
```

### 步骤 5 — 可选：启动 TProxy 后端

[`setup-tproxy.sh`](scripts/setup-tproxy.sh) 最多等待 `TPROXY_WAIT_TIMEOUT` 秒，默认 300 秒，检查 `TPROXY_PORT` 和 `TPROXY_DNS_PORT`（默认 53）上的 **TCP 与 UDP** 监听器。两组端口、两种协议的四项监听检查都必须通过，因为规则会处理这两种协议。监听地址必须能够从 LAN 访问，不能仅绑定回环地址。

配置无效或 `nft --check` 失败时，脚本会在修改路由之前中止；最终 nftables 事务失败时则保留原规则表。请先启动代理后端，例如 Mihomo。[compose/](compose/) 提供可直接使用的 Docker Compose 配置；未跟踪的 `*.env` 凭据文件用法见 [compose/README.md](compose/README.md)。例如：

```bash
cd compose/mihomo
sudo docker compose up -d
```

网关自身发起的连接和来自 Docker 网桥的连接**不会**被透明代理。只有从 `LAN_IF` 进入、源地址属于 `LAN_NET` 的流量才会被截获，因此无需创建专门的代理用户账号来避免代理回环。

### 步骤 6 — 启动服务

```bash
sudo systemctl start multipath-routing.service
sudo systemctl start tproxy-routing.service
sudo systemctl start monitor-uplink.timer
```

这些单元也会在系统启动时运行，其依赖关系如下：

```text
network-online.target
        └── multipath-routing.service   (oneshot)
                  └── tproxy-routing.service  (oneshot，等待代理监听器)

monitor-uplink.timer  → monitor-uplink.service（每 5 分钟）
```

### 步骤 7 — 验证安装结果

```bash
sudo ./scripts/verify-network.sh       # routing, nftables hooks/marks/NAT/TTL, per-uplink connectivity
sudo ./scripts/verify-kernel.sh        # cross-checks every key in sysctl.d/ against the live kernel
```

默认路由、有效策略规则及 `inet faure_multipath` / `ip faure_tproxy` 表应显示 `[PASS]`。任意检查失败时，两个验证脚本都会返回非零状态。

策略规则验证会匹配实际的标记、源地址和目标路由表，而不只是检查优先级是否存在；各上行路由表也必须与当前地址和网关一致。单网卡模式会跳过备用上行的运行时检查；主上行没有 IPv4 地址时，会跳过其源地址规则和路由表检查。

TProxy 表及其策略规则同时不存在时，透明代理视为未启用；部分配置缺失、hook 错误、端口或标记过期、TTL/Hop-Limit 规则缺失都会导致验证失败。`failover` 模式只有一条默认路由是正常现象。内核参数检查中的 `also set in: …` 表示另有 sysctl 文件设置了同一个键。

### 步骤 8 — 可选：限制计费链路流量

对于 4G/5G 等计费链路，可通过 cron 或 systemd timer 定期运行流量监控脚本。达到月度配额后，脚本使用 `inet faure_traffic` 中的接口集合封锁该接口的 IPv4/IPv6 **转发流量**。

各计费接口互相独立，解封一个接口不会清除另一个接口的封锁。统计状态会持久化，重启后在下一次监控运行时重新施加封锁；进入下个月后，在首次监控运行时解封。防火墙更新失败会返回非零状态，不会记录为成功封锁或解封。

```bash
# Check every 5 minutes; warn at 80% of 100 GiB on eth1:
*/5 * * * * /root/faure.sh/scripts/monitor-traffic-limit.sh eth1 100 80
```

配额参数以整数 GiB（2^30 字节）计量，虽然输出仍保留历史上的 `GB` 标签。
告警百分比必须是 0..100 的十进制整数；`08` 等带前导零的输入会被拒绝，而不会按八进制解释。

> [!NOTE]
> 封锁只覆盖**转发流量**。经 TProxy 交给 Mihomo 处理的连接，其外连由路由器自身发起，不在封锁范围内。被封锁的接口仍可能通过健康探测，并继续保留在 ECMP 默认路由中。要对代理或路由器自身发起的流量实行硬性配额，需要在代理或其他出口策略中实施限制；单纯降低 ECMP 权重或切换为备用链路不能保证硬性限额。

### 从旧版防火墙迁移

当前 nftables 实现替代了旧版 iptables/ip6tables 实现，并非兼容后端。已有旧规则**不会自动转换或清理**。

1. 暂停独立调度的流量配额任务。使用**旧版项目目录和旧配置**运行 `sudo ./scripts/disable-network.sh`，停止并禁用路由单元，移除旧规则。请保留控制台访问方式，因为恢复路由可能中断 SSH。
2. 更新项目目录并运行 `sudo ./install.sh`。已有 `/etc/faure/config.sh` 会被保留；路由表编号、标记及 `CHAIN_NAME` 仍可配置。不要同时运行新旧两套路由脚本。
3. 检查配置和监听地址，然后按前面的步骤启动并验证服务。从自定义防火墙持久化或恢复任务中删除旧的 **faure 专属规则**，避免它们在启动时再次生效。

如果已经替换了项目目录，可另外取出上一版本的代码，并使用相同覆盖配置执行清理。如果该旧版本没有清理脚本，应先禁用其规则恢复任务，安排重启以清除未持久化的旧状态，再启动新服务。不要通过清空全局防火墙或卸载 Docker 依赖来完成迁移。

### 卸载

先暂停单独调度的流量配额任务，它们不受路由监控定时器管理。

无法恢复可用默认路由时，清理脚本会报错，而不会宣称网络连接已经恢复。
此前的防火墙清理仍会执行；请检查接口地址和网关后再尝试恢复路由。

```bash
sudo ./scripts/disable-network.sh
sudo rm -f /etc/systemd/system/{multipath-routing,tproxy-routing,monitor-uplink}.service /etc/systemd/system/monitor-uplink.timer
# only the files installed by faure.sh -- do NOT glob, distros ship their own 10-*/99-* files
sudo rm -f /etc/sysctl.d/{10-custom-kernel-bbr,10-custom-kernel-forward,10-custom-kernel-ipv6,20-network-performance,30-security,40-system-optimization,50-traffic-optimization,99-multipath}.conf
sudo rm -f /etc/modules-load.d/faure.conf
sudo rm -rf /etc/faure                                  # removes your local overrides
sudo systemctl daemon-reload
```

仅删除上面明确列出的项目文件，不要用通配符删除发行版提供的其他 sysctl 文件。删除 `/etc/faure` 也会删除本机的覆盖配置。

## 逻辑流程

下图展示 [monitor-uplink.sh](scripts/monitor-uplink.sh) 如何维护连接：

```mermaid
graph TD
    Start[定时器触发] --> SanityCheck["检查多路径 nftables 表、路由表、<br/>当前 IP/网关及主默认路由"]
    SanityCheck -- 查询错误 --> Error[报错并等待下次重试]
    SanityCheck -- 异常 --> MarkRestart[记录重启原因]
    SanityCheck -- 正常 --> CheckConn["分别探测上行链路<br/>先用 ICMP，成功添加探测路由后才允许 TCP 回退"]
    MarkRestart --> CheckConn

    CheckConn -- 两条链路均正常 --> StateBoth[状态：BOTH]
    CheckConn -- 仅 IF1 正常 --> StateIF1[状态：IF1_ONLY]
    CheckConn -- 仅 IF2 正常 --> StateIF2[状态：IF2_ONLY]
    CheckConn -- 均不正常 --> StateNone[状态：NONE]

    StateBoth --> ReadOld[读取上次状态]
    StateIF1 --> ReadOld
    StateIF2 --> ReadOld
    StateNone --> ReadOld

    ReadOld -- 已变化 --> MarkChanged[记录重启原因]
    ReadOld -- 未变化 --> Decide{是否需要重启路由？}
    MarkChanged --> Decide

    Decide -- 是 --> UpdateRoute["重启 multipath-routing.service<br/>由 setup-multipath.sh 保存新状态"]
    Decide -- 否 --> CheckTProxy{"已启用的 TProxy 未运行，<br/>或其 nftables 表缺失？"}
    UpdateRoute --> CheckTProxy
    CheckTProxy -- 是 --> UpdateTProxy["启动未运行的 TProxy，<br/>或重启表已丢失但仍显示 active 的 TProxy"]
    CheckTProxy -- 否 --> End[结束]
    UpdateTProxy --> End
```

只有 [setup-multipath.sh](scripts/setup-multipath.sh) 在成功应用路由后才写入状态文件，因此失败的重启会在下次定时器触发时再次尝试。专属 nftables 表缺失也会触发恢复：oneshot 服务显示 active，并不代表其防火墙规则仍然存在。即使上行状态未变，也会检查 TProxy 是否需要恢复；已禁用或被 mask 的 TProxy 单元不会被自动启动。检查或服务操作失败时，监控脚本返回非零状态，不会把权限错误误判为规则表缺失。

健康探测不会替换已有主机路由，只会清理自己创建的临时路由，包括在收到可捕获的终止信号时清理。只有成功添加临时探测路由后，才会使用 TCP 回退探测。网关发现优先使用最新的 DHCP/netplan 默认路由，而不是各上行表中缓存的旧值。

## 📂 核心组件

* **[scripts/config.sh](scripts/config.sh)**：默认配置。**不要直接修改**，请通过 `/etc/faure/config.sh` 覆盖。
* **`/etc/faure/config.sh`**：用户自己的覆盖配置，首次安装时生成，升级时保留。
* **[scripts/monitor-uplink.sh](scripts/monitor-uplink.sh)**：监控 WAN 健康状态并触发路由更新。
* **[scripts/setup-multipath.sh](scripts/setup-multipath.sh)** / **[scripts/disable-multipath.sh](scripts/disable-multipath.sh)**：管理路由表（100/101）、下一跳、nftables 连接标记、地址伪装及 TTL/Hop-Limit。
* **[scripts/setup-tproxy.sh](scripts/setup-tproxy.sh)** / **[scripts/disable-tproxy.sh](scripts/disable-tproxy.sh)**：管理 TProxy/DNS nftables 表及对应策略路由。
* **[scripts/disable-network.sh](scripts/disable-network.sh)**：停止并禁用路由单元，移除项目管理的三张 nftables 表，包括遗留的流量封锁，然后恢复默认路由。
* **[scripts/utils.sh](scripts/utils.sh)**：共享配置、日志、网络辅助函数、输入校验及 nftables 事务和清理函数。
* **[scripts/verify-network.sh](scripts/verify-network.sh)** / **[scripts/verify-kernel.sh](scripts/verify-kernel.sh)**：只读的路由/nftables 与内核参数验证工具。

完整变量表、hook 顺序、Docker/防火墙共存边界和测试命令见 [scripts/README.md（英文）](scripts/README.md)。

## 🛠 故障排查

| 现象 | 首先检查 |
| --- | --- |
| 多路径路由启动失败 | 查看 `journalctl -u multipath-routing.service`，检查接口名称、DHCP 地址与网关，以及日志中的 nftables 错误。 |
| TProxy 启动失败 | 查看 `journalctl -u tproxy-routing.service`，检查四项 TCP/UDP 监听、配置端口和等待超时。监控器会重试已启用但未运行的 TProxy。 |
| 重连后默认路由消失 | 定时器通常会在五分钟内处理，也可立即运行 `sudo systemctl start monitor-uplink.service`。 |
| 网络共享流量仍被限速 | 查看 `sudo nft list chain inet faure_multipath postrouting_ttl`，并使用 `tcpdump -i <wan> -n -v` 确认。TTL/Hop-Limit 归一化不能保证隐藏其他网络共享特征。 |
| nftables 配置报错 | 检查出错规则及内核的 TProxy/NAT/FIB 支持。使用 `sudo nft list tables` 检查，不要为修复一张表而清空全局防火墙。 |
| 防火墙重载后规则丢失 | 避免全局清空。定时器下次运行时会恢复缺失的专属表，也可立即启动 `monitor-uplink.service`。已有表内部的规则被修改时，仍需显式重新应用并验证。 |
| faure 规则正确但无法转发 | 其他防火墙或 Docker 仍可能丢弃流量。一个 nftables 基础链中的 `accept` 不能覆盖另一个链的 `drop`；需在相应防火墙策略中允许所需的 LAN 输入与转发。 |
| 覆盖配置未生效 | 确认它是 `$FAURE_CONFIG`、`/etc/faure/config.sh`、`/etc/default/faure` 中第一个存在的文件，并正确导出所需变量。 |
| 需要回滚路由修改 | 暂停流量配额任务并运行 `sudo ./scripts/disable-network.sh`，或按 [scripts/README.md 的说明（英文）](scripts/README.md#usage) 分别执行清理脚本。 |

## 许可证

本项目采用 [MIT License](LICENSE)。如有问题，请联系 `mingcheng@apache.org`。
