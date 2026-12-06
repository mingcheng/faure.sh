# Faure.sh

English | [简体中文](README_CN.md)

Turn a Debian/Ubuntu machine into a dual-WAN gateway or one-NIC side-router, with automatic link recovery and optional transparent proxying for LAN clients.

## Choose your setup

| Goal | Configuration |
| --- | --- |
| Share traffic across two uplinks | `MULTIPATH_MODE="balance"` (default) |
| Prefer one uplink and keep the other as backup | `MULTIPATH_MODE="failover"`; set `PRIMARY_IF` to `"IF1"` or `"IF2"` |
| Use a one-NIC side-router | Set `IF2=""` |

When only one uplink is healthy, it is used automatically.

## Before you start

- Debian 11+ or Ubuntu 22.04+, systemd, and a standard Linux 5.10+ kernel.
- Root access, `git`, Internet access for installation, and at least one network interface.
- Routing and transparent proxying support **IPv4 only**. The supplied settings disable IPv6. The gateway's own traffic and Docker bridge-originated traffic are not transparently proxied.

Run the commands on the target gateway as root (`sudo -i` if needed). Keep console access available: network changes may interrupt SSH.

Upgrading an older deployment? Read [Migrating from the legacy firewall](#migrating-from-the-legacy-firewall) before replacing the checkout.

## Quick start

### 1. Install

```bash
git clone https://github.com/mingcheng/faure.sh.git /root/faure.sh
cd /root/faure.sh
./install.sh
```

The installer installs dependencies and enables boot startup, but does not start routing services or apply kernel settings. It preserves existing `/etc/faure/config.sh` overrides.

Keep the checkout in place after installation. Run the remaining commands from its root directory.

### 2. Configure your network

Give the LAN interface a fixed IPv4 address and make sure your upstream connection works. Use `ip -br addr` to identify interfaces; see the [netplan examples](netplan/) if you need to change their addresses or gateways.

Edit `/etc/faure/config.sh`, **not** [scripts/config.sh](scripts/config.sh). Replace the interface names and LAN subnet below with your own:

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

`IF1` and `IF2` are the uplinks; `LAN_IF` is the interface receiving client traffic. For one-NIC mode, leave `IF2` empty. Choose the mode from the table above and keep other settings at their defaults unless needed.

See the [configuration reference](scripts/README.md#configuration) for weights, TTL settings and other options.

### 3. Choose whether to use a proxy

For transparent proxying, prepare Mihomo or another compatible backend. Match `TPROXY_PORT` and `TPROXY_DNS_PORT` to its listeners; both must accept **TCP and UDP** on a LAN-reachable address. Follow the [container setup guide](compose/README.md) before starting the supplied example:

```bash
docker compose -f compose/mihomo/compose.yaml up -d
```

If you only need routing, disable TProxy instead:

```bash
systemctl disable --now tproxy-routing.service
./scripts/disable-tproxy.sh
```

### 4. Start and verify

```bash
systemctl restart systemd-modules-load.service
sysctl --system
systemctl restart multipath-routing.service
```

**Proxy users only:** once the backend is ready, also run:

```bash
systemctl restart tproxy-routing.service
```

Then enable monitoring and check the result:

```bash
systemctl restart monitor-uplink.timer
./scripts/verify-network.sh
./scripts/verify-kernel.sh
```

Resolve any `[FAIL]` results before using the gateway. A warning that TProxy is absent is expected in routing-only mode.

Set your LAN clients' gateway to this machine's LAN IP. If you use its DNS service, set their DNS server to that address too. Link health is checked automatically every five minutes.

## Everyday use and troubleshooting

After editing configuration, repeat step 4, skipping the TProxy command in routing-only mode.

| Task or problem | What to do |
| --- | --- |
| Check or recover a link immediately | `systemctl start monitor-uplink.service` |
| Read recent service errors | `journalctl -u multipath-routing.service -u tproxy-routing.service -n 50 --no-pager` |
| Clients cannot get online | Check their gateway, `LAN_IF`, `LAN_NET`, and the upstream connection |
| Proxy setup fails | Check that the backend is running and both configured ports accept TCP/UDP |
| Forwarding remains blocked | Check whether another firewall or Docker policy blocks the intended traffic |

### Optional: monthly traffic limit

Add this to root's crontab (`crontab -e`) to check every five minutes, with a 100 GiB quota and an 80% warning threshold. Replace `eth1` with the metered interface:

```cron
*/5 * * * * /root/faure.sh/scripts/monitor-traffic-limit.sh eth1 100 80
```

The next month's first check lifts the block. **Only forwarded traffic is limited**; proxy and router-originated connections are not covered, so this is not a whole-device hard cap. See [quota details](scripts/README.md#traffic-quotas).

## Upgrading

Back up `/etc/faure/config.sh`, then update from the checkout:

```bash
git pull --ff-only
./install.sh
```

Repeat steps 3 and 4 to restore your chosen setup. The installer preserves your configuration but re-enables services, so routing-only users must disable TProxy again.

### Migrating from the legacy firewall

Older iptables-based releases need cleanup **before updating**:

1. Pause separately scheduled quota jobs.
2. From the old checkout, using its existing configuration, run `./scripts/disable-network.sh`.
3. Remove old faure-owned rules from any custom boot-time restore jobs, then follow the upgrade steps above.

If you already replaced the checkout, use a copy of the previous revision for cleanup. If that version has no cleanup helper, disable its rule-restoration jobs before arranging a clean reboot. Never flush the global firewall or remove Docker's dependencies to perform the migration.

## Disable or uninstall

Pause any separately scheduled quota jobs, then run:

```bash
./scripts/disable-network.sh
```

This disables boot startup and restores ordinary default routing, while keeping your configuration and kernel settings. Restore clients' original gateway/DNS settings as needed. If cleanup reports a routing error, fix interface addressing or gateways before continuing.

<details>
<summary>Remove installed files after successful cleanup</summary>

Delete only the files installed by this project, not distribution-owned files:

```bash
rm -f /etc/systemd/system/{multipath-routing,tproxy-routing,monitor-uplink}.service /etc/systemd/system/monitor-uplink.timer
rm -f /etc/sysctl.d/{10-custom-kernel-bbr,10-custom-kernel-forward,10-custom-kernel-ipv6,20-network-performance,30-security,40-system-optimization,50-traffic-optimization,99-multipath}.conf
rm -f /etc/modules-load.d/faure.conf
systemctl daemon-reload
```

Local configuration, traffic records and the checkout are kept; remove them separately if no longer needed. Deleting sysctl files does not immediately reset running kernel settings; reboot or restore those settings manually.

</details>

## Further reading

- [Configuration and script options](scripts/README.md)
- [Proxy and DNS containers](compose/README.md)
- [Kernel settings](sysctl.d/README.md)

## License

[MIT License](LICENSE).
