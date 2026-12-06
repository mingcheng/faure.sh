# Faure.sh

English | [简体中文](README_CN.md)

**Robust Dual-WAN Load Balancing & Transparent Proxy Solution.** `faure.sh` transforms a Debian/Ubuntu server into a high-availability gateway. It automates Dual-WAN load balancing, transparent proxying (TProxy), and network optimization with self-healing capabilities.

![Architecture](./assets/route-arch.png)

## ✨ Key Features

* **Dual-WAN Multipath Routing**: Aggregates bandwidth from two uplinks (e.g., Wired `eth0` + USB Tethering `eth1`). Egress mode is selectable per deployment — weighted **balance** (ECMP) or **failover** (active/standby with a configurable primary). Can also run as a one-NIC side-router by disabling the secondary uplink.
* **Self-Healing Connectivity**:
  * **Hot-plug Support**: Automatically detects interface addition/removal (e.g., USB modem disconnects).
  * **Boot Resilience**: Waits for network initialization at startup to prevent race conditions.
  * **Active Monitoring**: The `monitor-uplink` timer checks connectivity and repairs missing routing/nftables tables every five minutes.
* **Native nftables TProxy**: Redirects LAN IPv4 TCP/UDP traffic to proxy backends (Mihomo/Sing-box), with DNS redirection and policy routing. Dedicated tables are replaced atomically without flushing the host or container firewall.
* **TTL/Hop-Limit Normalization**: Pins IPv4 TTL and IPv6 Hop-Limit on configured uplinks (default: 65), reducing one tethering fingerprint without guaranteeing undetectability. Controlled by `TTL_BYPASS_ENABLED` / `TTL_BYPASS_VALUE`.
* **Network Optimization**: Pre-configured with BBR congestion control and high-performance sysctl tunings.
* **Traffic Management**: Tools to monitor and limit monthly data usage on metered connections.

## 🚀 Quick Start

### Prerequisites

* A Debian-based system (Debian 11+ / Ubuntu 22.04+) running systemd. RHEL family is not tested.
* Root privileges (the installer must be run with `sudo` or as `root`).
* Outbound Internet connectivity for the package install step.
* One or two network interfaces. Dual-WAN uses `eth0` (LAN/WAN1) + `eth1` (USB tether / WAN2); one-NIC side-router deployments can use only `eth0`.
* Linux kernel **5.10+** and **nftables 0.9.8+**, including nftables TProxy, IPv4 FIB, NAT and `inet` table support (standard Debian/Ubuntu kernels). The installer supplies the `nft` command.

The transparent proxy and dual-WAN policy routing are **IPv4-only**. TTL/Hop-Limit normalization and quota blocks use `inet` rules for both IPv4 and IPv6; they do not add IPv6 proxying. The supplied sysctls disable IPv6 by default.

### Step 1 — Clone the repository

By convention the project lives at `/root/faure.sh`. Other locations, including paths containing spaces, work too: the installer defaults to its own directory (or the path given as its first argument) and quotes/escapes the systemd executable paths accordingly.

```bash
sudo git clone https://github.com/mingcheng/faure.sh.git /root/faure.sh
cd /root/faure.sh
```

### Step 2 — Run the installer

The installer is idempotent — re-running it will refresh sysctl/systemd files but **will not** overwrite your local override at `/etc/faure/config.sh`. It checks the platform, package manager, systemd access and required project files before installing packages, and exits non-zero if installation fails.

For an existing deployment, read [Migrating from the legacy firewall](#migrating-from-the-legacy-firewall) **before replacing the old checkout**.

```bash
sudo ./install.sh
```

What it does:

1. Installs required packages (`iproute2`, `nftables`, `netplan.io`, `vnstat`, `jq`, …).
2. Copies sysctl tunings from [sysctl.d/](sysctl.d/) into `/etc/sysctl.d/` and the boot-time module list from [modules-load.d/](modules-load.d/) into `/etc/modules-load.d/` (so the `nf_conntrack_*` sysctls apply at boot).
3. Copies systemd units from [systemd/](systemd/) into `/etc/systemd/system/` (with `ExecStart` paths pointed at the project directory) and enables them (it does **not** start them or apply the sysctls, so you can edit configuration first).
4. Bootstraps `/etc/faure/config.sh` with a commented template (only on first install).
5. Sets executable bits on the helper scripts under [scripts/](scripts/).

It does not overwrite `/etc/nftables.conf`, enable `nftables.service`, purge Docker's firewall dependencies, or load a global ruleset. The routing units manage only their own tables; an already-enabled `nftables.service` is ordered before multipath setup.

To apply the kernel settings without rebooting:

```bash
sudo systemctl restart systemd-modules-load.service
sudo sysctl --system
```

### Step 3 — Configure your environment

`faure.sh` reads its defaults from [scripts/config.sh](scripts/config.sh). To keep the repository upgrade-clean, **do not edit that file directly** — instead override values in one of these locations (first match wins):

| Priority | Path                      | Typical use                          |
| -------: | ------------------------- | ------------------------------------ |
|        1 | `$FAURE_CONFIG` (env var) | Per-invocation testing               |
|        2 | `/etc/faure/config.sh`    | **Recommended** system-wide override |
|        3 | `/etc/default/faure`      | Debian-style alternative             |

The override file wins over environment variables, which win over the defaults.

Example `/etc/faure/config.sh`:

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

For a one-NIC side-router, keep LAN clients and upstream on the same physical NIC and explicitly disable the secondary uplink:

```bash
export IF1="enp1s0"
export IF2=""
export LAN_IF="$IF1"
export LAN_NET="192.168.1.0/24"
```

Any script (setup, monitor, verify) you run will pick the override up automatically.

Use canonical LAN subnets (for example `192.168.1.0/24`, not `192.168.1.2/24`).
Numeric routing-table IDs and priorities must be distinct and avoid the system
tables/rules. See the [configuration reference](scripts/README.md#configuration)
for enforced ranges and ordering. Invalid mode-specific settings are rejected
before deleting the main default route; single-uplink operation ignores them.

### Step 4 — Configure netplan (interface IPs)

Adapt the YAML samples in [netplan/](netplan/) to your hardware, copy them into `/etc/netplan/`, then apply:

```bash
sudo cp netplan/90-static.yaml /etc/netplan/
sudo chmod 600 /etc/netplan/90-static.yaml
sudo netplan apply
```

Verify the interfaces obtained their IPs:

```bash
ip -br addr show
```

### Step 5 — (Optional) Bring up your TProxy backend

[`setup-tproxy.sh`](scripts/setup-tproxy.sh) waits up to `TPROXY_WAIT_TIMEOUT` (default 300 s) for **both TCP and UDP** listeners on `TPROXY_PORT` and `TPROXY_DNS_PORT` (default 53). All four listeners are required because the firewall redirects both protocols. Bind them to addresses reachable from the LAN, not only loopback. Invalid configuration or a failed `nft --check` aborts before routing changes; the previous nftables table is retained if the final transaction fails. Make sure your proxy (Mihomo) is running first. The [compose/](compose/) directory contains ready-to-use Docker Compose stacks (see [compose/README.md](compose/README.md) for the untracked `*.env` secret files), e.g.:

```bash
cd compose/mihomo
sudo docker compose up -d
```

The gateway's own outbound connections and Docker bridge-originated connections are not transparently proxied. Only traffic arriving on `LAN_IF` from `LAN_NET` is intercepted; this avoids proxy feedback loops without requiring dedicated proxy user accounts.

### Step 6 — Start the services

```bash
sudo systemctl start multipath-routing.service
sudo systemctl start tproxy-routing.service
sudo systemctl start monitor-uplink.timer
```

These are also enabled at boot. The dependency graph is:

```text
network-online.target
        └── multipath-routing.service   (oneshot)
                  └── tproxy-routing.service  (oneshot, waits for proxy listener)

monitor-uplink.timer  → monitor-uplink.service (every 5 min)
```

### Step 7 — Verify the installation

```bash
sudo ./scripts/verify-network.sh       # routing, nftables hooks/marks/NAT/TTL, per-uplink connectivity
sudo ./scripts/verify-kernel.sh        # cross-checks every key in sysctl.d/ against the live kernel
```

You should see `[PASS]` for the default route, active policy rules, and the `inet faure_multipath` / `ip faure_tproxy` tables. Both verifiers exit non-zero on failure. Policy checks match the actual mark/source and destination table, not just priority numbers; uplink tables must match current addresses and gateways. One-NIC mode skips secondary-uplink checks; an absent primary IPv4 address skips its source rule/table checks. TProxy is optional when both its table and policy rule are absent, but partial installation, incorrect hooks, stale ports/marks, and missing TTL/Hop-Limit rules fail verification. A single default route in `failover` mode is expected. Kernel mismatches marked `also set in: …` identify conflicting sysctl files.

### Step 8 — (Optional) Limit traffic on a metered link

For a 4G/5G uplink, schedule the traffic monitor via cron or a systemd timer. The script blocks forwarded IPv4/IPv6 traffic through an interface set in `inet faure_traffic` once the monthly quota is hit. Multiple metered interfaces are independent: unblocking one never clears another's block. Persistent accounting causes the block to be re-applied on the next monitor run after reboot; it is lifted on the first run in the next month. Firewall failures exit non-zero instead of recording a successful block/unblock.

```bash
# Check every 5 minutes; warn at 80% of 100 GiB on eth1:
*/5 * * * * /root/faure.sh/scripts/monitor-traffic-limit.sh eth1 100 80
```

Quota arguments use whole GiB (2^30 bytes), despite the historical `GB` label in
output. Warning percentages must be decimal integers in 0..100; leading-zero
numbers such as `08` are rejected instead of being interpreted as octal.

> [!NOTE]
> Only *forwarded* traffic is blocked. Connections terminated by Mihomo via TProxy leave from the router itself and are not covered. A blocked uplink can still pass the health probe and remain in the ECMP route. A hard cap covering proxy/router-originated traffic requires enforcement in the proxy or another egress policy; lower ECMP weights or standby routing alone do not guarantee it.

### Migrating from the legacy firewall

The nftables implementation replaces the old iptables/ip6tables implementation; it is not a compatibility backend. Existing legacy rules are **not** automatically translated or removed.

1. Pause any separately scheduled traffic-limit jobs. From the **old checkout**, using the old configuration, run `sudo ./scripts/disable-network.sh` to stop/disable the routing units and remove their old rules. Keep a console available: restoring routes can interrupt SSH.
2. Update the checkout and run `sudo ./install.sh`. Your `/etc/faure/config.sh` is preserved; table IDs, marks and `CHAIN_NAME` remain configurable. Do not run old and new routing scripts together.
3. Review the configuration and listener bindings, then start and verify the services as above. Remove any old *faure-owned* rules from custom firewall persistence/restore jobs so they are not replayed at boot.

If the checkout was already replaced, use a separate copy of the previous revision for teardown with the same override configuration. If that revision has no teardown helper, arrange a clean reboot after disabling its rule-restoration jobs, then start the new services. Do not flush the global firewall or uninstall Docker's dependencies to perform the migration.

### Uninstall

Pause separately scheduled traffic-limit jobs first; they are not managed by the routing timer.

If no usable default route can be restored, teardown reports failure rather
than claiming connectivity was restored. Its firewall cleanup still runs;
check interface addressing/gateways before retrying route restoration.

```bash
sudo ./scripts/disable-network.sh
sudo rm -f /etc/systemd/system/{multipath-routing,tproxy-routing,monitor-uplink}.service /etc/systemd/system/monitor-uplink.timer
# only the files installed by faure.sh -- do NOT glob, distros ship their own 10-*/99-* files
sudo rm -f /etc/sysctl.d/{10-custom-kernel-bbr,10-custom-kernel-forward,10-custom-kernel-ipv6,20-network-performance,30-security,40-system-optimization,50-traffic-optimization,99-multipath}.conf
sudo rm -f /etc/modules-load.d/faure.conf
sudo rm -rf /etc/faure                                  # removes your local overrides
sudo systemctl daemon-reload
```

## Logic Flow

The following diagram illustrates how `monitor-uplink.sh` maintains connectivity:

```mermaid
graph TD
    Start[Timer Trigger] --> SanityCheck["Check multipath nftables table, routing tables,<br/>current IPs/gateways and main default route"]
    SanityCheck -- Query error --> Error[Report failure for retry]
    SanityCheck -- Broken --> MarkRestart[Mark restart reason]
    SanityCheck -- OK --> CheckConn["Check connectivity per uplink<br/>(ICMP, then TCP when a probe route was added)"]
    MarkRestart --> CheckConn

    CheckConn -- Both UP --> StateBoth[State: BOTH]
    CheckConn -- IF1 UP Only --> StateIF1[State: IF1_ONLY]
    CheckConn -- IF2 UP Only --> StateIF2[State: IF2_ONLY]
    CheckConn -- Neither UP --> StateNone[State: NONE]

    StateBoth --> ReadOld[Read Previous State]
    StateIF1 --> ReadOld
    StateIF2 --> ReadOld
    StateNone --> ReadOld

    ReadOld -- Changed --> MarkChanged[Mark restart reason]
    ReadOld -- Unchanged --> Decide{Restart reason set?}
    MarkChanged --> Decide

    Decide -- Yes --> UpdateRoute["Restart multipath-routing.service<br/>(setup-multipath.sh persists the new state)"]
    Decide -- No --> CheckTProxy{"Enabled TProxy inactive<br/>or its nftables table missing?"}
    UpdateRoute --> CheckTProxy
    CheckTProxy -- Yes --> UpdateTProxy["Start inactive TProxy,<br/>or restart active TProxy with missing table"]
    CheckTProxy -- No --> End[End]
    UpdateTProxy --> End
```

The state file is written only by `setup-multipath.sh` after it applies routing, so a failed restart is retried on the next timer run. Missing owned nftables tables also trigger recovery: an active oneshot service does not prove its firewall rules still exist. TProxy recovery runs even when uplink state is unchanged, but disabled or masked TProxy units are left alone. Inspection and service failures make the monitor exit non-zero rather than treating permission errors as missing tables.

Health probes never replace existing host routes. Temporary routes are removed on completion or catchable termination, and TCP fallback is used only when the probe successfully added its own route. Gateway discovery prefers fresh DHCP/netplan defaults over cached per-uplink tables.

## 📂 Core Components

* **[scripts/config.sh](scripts/config.sh)**: Default configuration file. **Do not edit** — override values from `/etc/faure/config.sh` instead.
* **`/etc/faure/config.sh`**: User-owned override file, generated on first install and preserved on upgrades.
* **[scripts/monitor-uplink.sh](scripts/monitor-uplink.sh)**: Monitors WAN health and triggers routing updates.
* **[scripts/setup-multipath.sh](scripts/setup-multipath.sh)** / **[scripts/disable-multipath.sh](scripts/disable-multipath.sh)**: Manage routing tables (100/101), nexthops, nftables connection marking, masquerading and TTL/Hop-Limit.
* **[scripts/setup-tproxy.sh](scripts/setup-tproxy.sh)** / **[scripts/disable-tproxy.sh](scripts/disable-tproxy.sh)**: Manage the TProxy/DNS nftables table and policy routing.
* **[scripts/disable-network.sh](scripts/disable-network.sh)**: Stops/disables routing units, removes all three owned nftables tables (including stale quota blocks), and restores default routing.
* **[scripts/utils.sh](scripts/utils.sh)**: Shared configuration, logging, network helpers, input validation and nftables transaction/cleanup helpers.
* **[scripts/verify-network.sh](scripts/verify-network.sh)** / **[scripts/verify-kernel.sh](scripts/verify-kernel.sh)**: Read-only routing/nftables and kernel verifiers.

See [scripts/README.md](scripts/README.md) for the complete variable table, hook ordering, Docker/firewall integration boundaries and test commands.

## 🛠 Troubleshooting

| Symptom | First thing to check |
| ------- | -------------------- |
| Multipath fails at boot | Read `journalctl -u multipath-routing.service`. Check interface names, DHCP addresses/gateways and the reported nftables error. |
| TProxy fails to start | Read `journalctl -u tproxy-routing.service`. Check all four TCP/UDP listeners, configured ports and the wait timeout. The monitor retries enabled but inactive TProxy. |
| Default route disappears after reconnect | Trigger the normal five-minute monitor immediately with `sudo systemctl start monitor-uplink.service`. |
| Carrier still throttles tethered traffic | Inspect `sudo nft list chain inet faure_multipath postrouting_ttl` and confirm with `tcpdump -i <wan> -n -v`. Normalization alone does not guarantee undetectable tethering. |
| nftables setup reports an error | Check the reported rule and kernel TProxy/NAT/FIB support. Inspect `sudo nft list tables`; never globally flush the firewall to repair one table. |
| Rules disappear after a firewall reload | Avoid global flushes. The timer repairs missing owned tables on its next run; trigger it immediately with `sudo systemctl start monitor-uplink.service`. Changes inside an existing table still require explicit reapplication and verification. |
| Forwarding is blocked despite correct faure rules | Another firewall or Docker may drop traffic. An nftables `accept` cannot override another chain's drop; allow the intended LAN input/forwarding in that firewall's policy. |
| Override file is ignored | Confirm it is the first existing file among `$FAURE_CONFIG`, `/etc/faure/config.sh`, `/etc/default/faure`, and exports the intended variables. |
| Need to roll back routing changes | Pause quota jobs and run `sudo ./scripts/disable-network.sh`, or use the individual teardown helpers described in [scripts/README.md](scripts/README.md#usage). |

## License

This project is licensed under the [MIT License](LICENSE), if you have any questions, please contact `mingcheng@apache.org`.
