# Faure.sh

[English](README.md) | 简体中文

将 Debian/Ubuntu 设备配置为双 WAN 网关或单网卡旁路由，支持链路自动恢复，并可为局域网客户端提供透明代理。

## 选择使用方式

| 需求 | 配置方式 |
| --- | --- |
| 两条上行链路共同分担流量 | `MULTIPATH_MODE="balance"`，默认模式 |
| 优先使用一条链路，另一条备用 | `MULTIPATH_MODE="failover"`，`PRIMARY_IF` 设为 `"IF1"` 或 `"IF2"` |
| 单网卡旁路由 | 设置 `IF2=""` |

只有一条链路正常时，会自动使用该链路。

## 开始前

- Debian 11+ 或 Ubuntu 22.04+，使用 systemd 和标准 Linux 5.10+ 内核。
- 具备 root 权限、`git`、安装所需的互联网连接，以及至少一张网卡。
- 路由和透明代理目前**仅支持 IPv4**，附带配置会禁用 IPv6。本机和 Docker 网桥自身发起的流量不会自动经过透明代理。

请在目标网关的 root 终端操作，需要时先执行 `sudo -i`。保留控制台访问方式，网络调整可能中断 SSH。

升级旧部署前，请先阅读[从旧版防火墙迁移](#从旧版防火墙迁移)，不要直接替换旧代码。

## 快速开始

### 1. 安装

```bash
git clone https://github.com/mingcheng/faure.sh.git /root/faure.sh
cd /root/faure.sh
./install.sh
```

安装程序会安装依赖并启用开机启动，但不会立即启动路由服务或应用内核参数。已有的 `/etc/faure/config.sh` 会被保留。

安装后不要移动或删除项目目录。后续命令均在项目根目录执行。

### 2. 配置网络

先为 LAN 接口设置固定 IPv4 地址，并确认上游连接可用。用 `ip -br addr` 查看网卡名称；需要调整地址或网关时，可参考 [netplan 示例](netplan/)。

编辑 `/etc/faure/config.sh`，**不要修改** [scripts/config.sh](scripts/config.sh)。将下面的网卡名称和 LAN 网段替换为实际值：

```bash
export IF1="enp1s0"
export IF2="enx001122334455"
export LAN_IF="$IF1"
export LAN_NET="192.168.1.0/24"
export MULTIPATH_MODE="balance"
export PRIMARY_IF="IF1"
export TPROXY_PORT="8848"
export TPROXY_DNS_PORT="53"
```

`IF1`、`IF2` 是上行网卡，`LAN_IF` 是客户端流量进入的网卡。单网卡模式将 `IF2` 留空，运行模式按上表选择，其余参数一般保留默认值。

链路权重、TTL 等可选设置见[参数参考（英文）](scripts/README.md#configuration)。

### 3. 选择是否启用代理

需要透明代理时，先准备好 Mihomo 等兼容后端。让 `TPROXY_PORT`、`TPROXY_DNS_PORT` 与后端监听端口一致，两个端口都要支持 **TCP 和 UDP**，并监听 LAN 可访问的地址。使用附带示例前，先按[容器配置说明](compose/README.md)完成准备：

```bash
docker compose -f compose/mihomo/compose.yaml up -d
```

如果只需要路由功能，则停用 TProxy：

```bash
systemctl disable --now tproxy-routing.service
./scripts/disable-tproxy.sh
```

### 4. 启动并验证

```bash
systemctl restart systemd-modules-load.service
sysctl --system
systemctl restart multipath-routing.service
```

**使用代理时**，待后端就绪后再执行：

```bash
systemctl restart tproxy-routing.service
```

最后启动监控并检查结果：

```bash
systemctl restart monitor-uplink.timer
./scripts/verify-network.sh
./scripts/verify-kernel.sh
```

出现 `[FAIL]` 时先处理对应问题。纯路由模式下，提示 TProxy 未启用的警告可以忽略。

将客户端网关指向本机的 LAN IP；使用本机 DNS 服务时，DNS 也设为该地址。系统会每五分钟自动检查链路状态。

## 日常使用与排错

修改配置后，重新执行第 4 步即可；纯路由模式仍跳过 TProxy 命令。

| 操作或问题 | 处理方式 |
| --- | --- |
| 立即检查或恢复链路 | `systemctl start monitor-uplink.service` |
| 查看最近的服务错误 | `journalctl -u multipath-routing.service -u tproxy-routing.service -n 50 --no-pager` |
| 客户端无法上网 | 检查客户端网关、`LAN_IF`、`LAN_NET` 和上游连接 |
| 代理无法启动 | 确认后端已运行，且配置端口同时支持 TCP/UDP |
| 仍然无法转发 | 检查其他防火墙或 Docker 策略是否拦截了所需流量 |

### 可选：每月流量限制

在 root 的 crontab（`crontab -e`）中加入下面一行，每五分钟检查一次，配额为 100 GiB，达到 80% 时告警。将 `eth1` 替换为计费网卡：

```cron
*/5 * * * * /root/faure.sh/scripts/monitor-traffic-limit.sh eth1 100 80
```

进入下个月后，首次检查会解除封锁。**只限制转发流量**，不包含代理和路由器自身发起的连接，不能单独作为整机硬性限额。更多说明见[流量配额参考（英文）](scripts/README.md#traffic-quotas)。

## 升级

先备份 `/etc/faure/config.sh`，再在项目目录更新：

```bash
git pull --ff-only
./install.sh
```

随后按第 3、4 步恢复所需配置。安装程序保留本地配置，但会重新启用服务；纯路由模式需要再次停用 TProxy。

### 从旧版防火墙迁移

使用旧版 iptables 实现的部署，需要在**更新代码之前**清理：

1. 暂停独立调度的流量配额任务。
2. 使用旧版项目目录和原有配置，运行 `./scripts/disable-network.sh`。
3. 从自定义开机恢复任务中移除旧的 faure 专属规则，再按上面的步骤升级。

如果已经替换代码，请取出上一版本执行清理。旧版本没有清理脚本时，先禁用其规则恢复任务，再安排重启。不要通过清空全局防火墙或卸载 Docker 依赖来迁移。

## 停用与卸载

先暂停单独调度的流量配额任务，再执行：

```bash
./scripts/disable-network.sh
```

这会停用开机启动并恢复普通默认路由，保留本地配置和内核参数。客户端的网关、DNS 请按需改回原设置。若脚本提示路由恢复失败，先检查网卡地址和网关，不要继续删除文件。

<details>
<summary>清理成功后，移除已安装文件</summary>

只删除本项目安装的文件，不要删除发行版提供的其他配置：

```bash
rm -f /etc/systemd/system/{multipath-routing,tproxy-routing,monitor-uplink}.service /etc/systemd/system/monitor-uplink.timer
rm -f /etc/sysctl.d/{10-custom-kernel-bbr,10-custom-kernel-forward,10-custom-kernel-ipv6,20-network-performance,30-security,40-system-optimization,50-traffic-optimization,99-multipath}.conf
rm -f /etc/modules-load.d/faure.conf
systemctl daemon-reload
```

本地配置、流量记录和项目目录仍会保留，不再需要时可另行删除。删除 sysctl 文件不会立即还原运行中的内核参数，需要重启或手动恢复。

</details>

## 更多文档

- [参数与脚本用法（英文）](scripts/README.md)
- [代理与 DNS 容器配置（英文）](compose/README.md)
- [内核参数说明（英文）](sysctl.d/README.md)

## 许可证

[MIT License](LICENSE)。
