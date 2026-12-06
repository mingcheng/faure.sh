# Scripts Directory

For installation and everyday use, start with the [English guide](../README.md)
or [简体中文指南](../README_CN.md). This page is the detailed configuration and script reference.

Bash helpers for a Debian/Ubuntu IPv4 gateway: dual-WAN routing, native
nftables TProxy, DNS redirection, TTL/Hop-Limit normalization and traffic quotas.
Configuration and shared helpers live in this directory; systemd units live in
[../systemd/](../systemd/).

## File Layout

| File | Purpose |
| ---- | ------- |
| [config.sh](config.sh) | Defaults and external override loading |
| [utils.sh](utils.sh) | Logging, network discovery/probes, shared uplink-state checks, bounded config validation, nftables transactions and cleanup |
| [setup-multipath.sh](setup-multipath.sh) | Per-uplink routes/rules, ECMP or failover default route, `inet faure_multipath`, and uplink-state persistence |
| [disable-multipath.sh](disable-multipath.sh) | Remove multipath state and restore OS/default routing; supports `--no-netplan` |
| [setup-tproxy.sh](setup-tproxy.sh) | Listener readiness, `ip faure_tproxy`, DNS redirection and local-delivery policy routing |
| [disable-tproxy.sh](disable-tproxy.sh) | Remove the TProxy table and policy routing without affecting other firewall tables |
| [disable-network.sh](disable-network.sh) | Stop/disable routing units, remove all three owned nftables tables and restore default routes |
| [monitor-uplink.sh](monitor-uplink.sh) | Repair uplink/routing changes and missing owned nftables tables; recover enabled TProxy services |
| [monitor-traffic-limit.sh](monitor-traffic-limit.sh) | Persistent monthly per-interface accounting and IPv4/IPv6 forwarding blocks |
| [check-balance.sh](check-balance.sh) | Sample upload/download distribution across two interfaces |
| [verify-network.sh](verify-network.sh) | Read-only routing, nftables hook/rule and per-uplink connectivity checks |
| [verify-kernel.sh](verify-kernel.sh) | Compare every key in [../sysctl.d/](../sysctl.d/) with the running kernel |

## Configuration

Do not edit [config.sh](config.sh) on deployed systems. Put overrides in the
first applicable location:

1. `$FAURE_CONFIG`
2. `/etc/faure/config.sh` (recommended)
3. `/etc/default/faure`

Precedence: override file > environment > defaults. `LAN_IF` is resolved after
overrides, so changing `IF1` also changes its default.

```bash
export IF1="enp1s0"
export IF2="enx001122334455"
export LAN_NET="192.168.1.0/24"
export TPROXY_PORT="8848"
export TPROXY_DNS_PORT="53"
```

For a one-NIC side-router, use `export IF2=""` or `export IF2="$IF1"`.
For active/standby egress, set `MULTIPATH_MODE=failover` and `PRIMARY_IF=IF1`
or `IF2`. The mode and weights only matter when both uplinks are healthy.

| Variable | Default | Meaning |
| -------- | ------- | ------- |
| `IF1`, `IF2` | `eth0`, `eth1` | Managed uplinks; an empty/identical `IF2` selects one-NIC mode |
| `LAN_IF` | `$IF1` | LAN ingress interface; may also be the primary uplink |
| `LAN_NET` | `192.168.1.0/24` | Canonical IPv4 LAN subnet for interception/WAN-mark bypass; `/32` is supported |
| `TABLE1`, `TABLE2` | `100`, `101` | Distinct private numeric IPv4 routing-table IDs, separate from `TPROXY_TABLE` |
| `MARK1`, `MARK2` | `0x100`, `0x200` | WAN connection marks; distinct from each other and `TPROXY_MARK` |
| `WEIGHT1`, `WEIGHT2` | `1`, `1` | Decimal ECMP weights in 1..256; only used with two healthy uplinks in `balance` mode |
| `MULTIPATH_MODE` | `balance` | `balance` or `failover` when both uplinks are UP |
| `PRIMARY_IF` | `IF1` | Preferred logical uplink in `failover` mode |
| `TPROXY_PORT` | `8848` | IPv4 TCP/UDP transparent-proxy listener |
| `TPROXY_DNS_PORT` | `53` | IPv4 TCP/UDP DNS listener for LAN port-53 redirects |
| `TPROXY_WAIT_TIMEOUT` | `300` | Non-negative integer seconds; `0` checks once without waiting |
| `TPROXY_WAIT_INTERVAL` | `2` | Positive integer poll interval; final sleep is capped by the deadline |
| `TPROXY_TABLE` | `200` | Private numeric IPv4 local-delivery routing-table ID |
| `TPROXY_MARK` | `0x1` | Packet mark selecting the local-delivery table |
| `CHAIN_NAME` | `MIHOMO_TPROXY` | Regular chain in `ip faure_tproxy`; 1..64 characters, starting with a letter or underscore, then letters/digits/underscores/hyphens |
| `IF1_GW_FALLBACK` | `172.16.1.1` | Last-resort primary gateway; empty disables the fallback |
| `PRIO_MARK1`, `PRIO_MARK2` | `90`, `91` | WAN fwmark policy-rule priorities |
| `PRIO_TPROXY` | `99` | TProxy fwmark policy-rule priority |
| `PRIO_SRC1`, `PRIO_SRC2` | `100`, `101` | Uplink source-address policy-rule priorities |
| `UPLINK_STATE_FILE` | `/run/uplink_status` | State written only after successful multipath setup |
| `TTL_BYPASS_ENABLED` | `1` | Enable WAN TTL/Hop-Limit normalization; `0` removes both; also accepts `true`/`false`, `yes`/`no`, `on`/`off` |
| `TTL_BYPASS_VALUE` | `65` | Decimal value in 1..255; invalid enabled values fail before routing changes |

Ports must be decimal integers in 1..65535. Marks must be non-zero 32-bit decimal
or `0x` hexadecimal integers. Decimal settings reject leading zeroes to avoid
Bash's octal interpretation. Interface names are limited to 1..15 letters,
digits, `_`, `.`, `:`, `@`, `-`; `.` and `..` are rejected.
`CHAIN_NAME` must not collide with `prerouting`, `dstnat` or `bypass_ipv4`.
Routing-table IDs must be in 1..4294967295, excluding system tables 253, 254 and
255; named aliases such as `main` are not accepted. All five rule priorities
must be distinct and in 1..32765, after the local-table rule and before the
main/default rules. Both WAN fwmark priorities and the TProxy priority must
precede both source-rule priorities. These invariants also protect teardown
from accidentally flushing a system table. They apply even in one-NIC mode
because teardown removes stale secondary-uplink state.

Reserve these tables, priorities and marks exclusively for this project.
Before changing routing-table IDs, tear down with the old configuration:
the new configuration cannot identify previously used table IDs.

TProxy and DNS listeners must accept both TCP and UDP on LAN-reachable IPv4
addresses. Readiness checks confirm listening ports, not application health or
correct bind addresses. Keep `TPROXY_WAIT_TIMEOUT` below the service's
`TimeoutStartSec=360`, leaving time for setup.

## Usage

Run these from the scripts directory on the target gateway:

```bash
sudo ./setup-multipath.sh
sudo ./setup-tproxy.sh

sudo ./verify-network.sh
./verify-kernel.sh
./check-balance.sh eth0 eth1 30

sudo ./disable-network.sh
sudo ./disable-network.sh --keep-enabled # stop units, but preserve boot enablement
sudo ./disable-network.sh --no-systemd   # caller manages service lifecycle
sudo ./disable-network.sh --no-netplan   # use fallback default routes
sudo ./disable-tproxy.sh
sudo ./disable-multipath.sh --no-netplan

sudo ./monitor-traffic-limit.sh eth1 1000 80 /opt/alert.sh
```

Pause separately scheduled quota jobs before rollback, or they can recreate
their table. Rollback preserves `/etc/faure/config.sh`, sysctl tunings and IP
forwarding, and does not flush Docker's firewall. If neither OS-managed nor
fallback default routing can be restored, rollback exits non-zero after
cleanup. The combined teardown clears quota blocks before route restoration,
so an unavailable gateway cannot leave a stale forwarding block behind.

Setup validates a complete batch with `nft --check` before routing mutations,
then atomically replaces only its own table. Re-running with different
interfaces, ports, chain names or TTL settings leaves no stale nftables rules.
A failed nftables transaction leaves the previous table intact; there is no
delete-first window. Policy routing uses separate `ip` operations: atomic
nftables replacement does **not** make the whole routing setup transactional.
Default-route arguments are validated before removing existing defaults:
invalid ECMP weights, an unknown mode or an invalid failover primary fail
explicitly, rather than silently selecting a different mode. Settings for
unused modes and single-uplink paths remain ignored.

Gateway discovery prefers fresh main-table DHCP/netplan routes over cached
per-uplink routes. Probes add temporary host routes without replacing existing
ones, remove only their own routes (including on catchable termination), and
use TCP fallback only when a probe route was successfully added. If all probes
fail, setup retains a default via an uplink with a usable gateway and records
`NONE`. If neither gateway exists, it fails before flushing routing tables.

### Traffic quotas

The monitor uses vnStat's current-month total (JSON, then `--oneline`) or local
RX/TX byte deltas. Accounting lives under `/var/lib/faure/traffic`; a per-interface
lock prevents duplicate accounting. The optional alert executable receives
`<WARNING|BLOCK> <interface> <usage_gb> <limit_gb>` once per transition.

Quota values are whole GiB (2^30 bytes); the CLI/alert field names retain `GB`
for compatibility. `limit_gb` accepts 0..8589934591 (the signed 64-bit byte-counter
limit), and `warning_percent` accepts 0..100. Zero quota blocks immediately.
Inputs must be decimal integers without leading zeroes. Percentage arithmetic
avoids an overflowing intermediate product even at the largest quota.
Unreadable interface counters (for example after hot-unplug) fail the run
without treating the missing sample as zero or updating saved accounting.

`inet faure_traffic` holds a shared `blocked_ifaces` set. Block/unblock operations
are atomic and preserve every other interface's membership; repeated runs do not
duplicate rules. Failure to update the firewall exits non-zero without recording
a successful transition. A persisted block is restored on the next monitor run
after reboot and cleared on the next month's first run or after raising the cap.

Only forwarded traffic is blocked, including container egress. Router-originated
traffic and proxy-terminated connections are not covered. The uplink-health
probe can still succeed on a quota-blocked interface, so a quota is not an
automatic failover signal.

## Nftables and Docker Coexistence

The native table layout follows the shell implementation in
[faure.nix](https://github.com/mingcheng/faure.nix), adapted to this project's
Debian/Ubuntu installer and LAN-only proxy behavior.

| Owned table | Chain / hook | Priority | Purpose |
| ----------- | ------------ | -------- | ------- |
| `inet faure_multipath` | `prerouting` | `mangle - 10` (-160) | Restore connmarks, bypass LAN/DHCP, mark new WAN connections |
| `inet faure_multipath` | `output` (route) | `mangle - 10` (-160) | Restore non-zero connmarks without clearing socket marks when connmark is zero |
| `inet faure_multipath` | `postrouting_ttl` | `mangle` (-150) | IPv4 TTL and IPv6 Hop-Limit on configured uplinks |
| `inet faure_multipath` | `postrouting_nat` | `srcnat + 10` (110) | IPv4 masquerade after Docker's normal source NAT |
| `ip faure_tproxy` | `prerouting` | `mangle + 20` (-130) | LAN-scoped IPv4 TCP/UDP TProxy |
| `ip faure_tproxy` | `dstnat` | `dstnat + 10` (-90) | LAN TCP/UDP DNS redirect after Docker's normal destination NAT |
| `inet faure_traffic` | `forward` | `filter - 10` (-10) | Drop forwarded IPv4/IPv6 traffic on quota-blocked interfaces |

- Never use a global `flush ruleset`. Setup/teardown own only these three tables,
  not the system firewall or Docker's tables/chains. Do not put custom rules in
  the owned tables: replacement intentionally removes them.
- nftables `accept` ends **one base chain**, not all later hooks. TProxy and DNS
  explicitly skip both WAN marks to preserve replies to WAN-originated flows.
- TProxy matches `iifname LAN_IF` and `ip saddr LAN_NET`. Router-local addresses,
  private/link-local/multicast/reserved destinations, and TCP/UDP port 53 bypass
  the proxy; DNS is handled in the later NAT hook.
- The router's own outbound traffic and Docker bridge-originated traffic are
  not intercepted. This is not the NixOS-specific local-process proxy mode.
- Router-local destinations bypass TProxy before Docker's DNAT. DNS NAT runs
  later and skips already-DNATed traffic, preserving published container ports.
- Masquerade and TTL rules cover **configured** uplinks, even temporarily
  unplugged ones. Connection marks and per-uplink source rules are installed
  only where the necessary uplink addressing/gateway exists.
- Other firewalls can still drop packets. Permit the required LAN
  input/forwarding in the existing firewall; this toolkit does not replace its
  security policy or disable Docker's forwarding policy.
- The proxy and dual-WAN routing remain IPv4-only. `inet` TTL/quota rules also
  cover IPv6 without separate tools; enabling IPv6 itself requires a separate
  addressing/routing policy.

Useful read-only diagnostics:

```bash
sudo nft list table inet faure_multipath
sudo nft list table ip faure_tproxy
sudo nft list set inet faure_traffic blocked_ifaces
ip rule show
ip route show table 200
```

See the [legacy migration procedure](../README.md#migrating-from-the-legacy-firewall)
before replacing an older deployment. No legacy firewall backend or automatic
legacy-rule cleanup remains in these scripts.

## Systemd and Verification

- `multipath-routing.service` runs after `network-online.target` and any enabled
  `nftables.service`. The installer does not enable a global nftables ruleset.
- `tproxy-routing.service` requires multipath and runs after Docker. It waits
  for proxy/DNS listeners before applying interception.
- `monitor-uplink.timer` runs the non-enabled `monitor-uplink.service`. The
  monitor restarts multipath at most once per run on routing/IP/gateway/state
  changes or a missing `inet faure_multipath` table. It starts enabled but
  inactive TProxy and restarts active TProxy if `ip faure_tproxy` is missing.
  Disabled or masked TProxy units are left alone.
- Only successful multipath setup writes the uplink state, so failed routing
  restarts are retried. nftables query failures are reported, not interpreted
  as missing tables; inspection/service failures exit non-zero. Avoid global
  firewall flushes even though the next timer run can recreate missing owned
  tables. The monitor does not audit individual rules inside existing tables.
- [../install.sh](../install.sh) rewrites and escapes executable paths for the
  checkout location, preserves existing overrides, and enables units without
  starting routing or applying sysctls.

The network verifier checks individual nftables chains, hook priorities,
configured ports/marks, masquerade, TTL/Hop-Limit and the TProxy delivery route.
Policy checks match mark/source selectors and numeric destination table IDs,
including hosts with `rt_tables` aliases. Per-uplink routes must match the
current device, source address and gateway, using the same helper as the monitor.
It exits non-zero on missing/stale state or permission/query failures. TProxy
is optional only when its nftables table and policy rules are absent. Secondary
source/table checks are skipped when the secondary uplink has no IPv4 address.

## Safe Tests

From the repository root:

```bash
bash tests/regression.sh
bash tests/nftables.sh
```

- [../tests/regression.sh](../tests/regression.sh) uses temporary fixtures and
  mocked commands. It needs no root or Linux networking and never runs
  installer/setup/monitor entrypoints. Cases cover destructive configuration
  rejection, route-mode validation, quota overflow, missing-table recovery,
  disabled services, rollback failures and verifier false positives.
- [../tests/nftables.sh](../tests/nftables.sh) requires Linux, `nft`, `ip`,
  `unshare`, `nsenter` and Python 3. It stages the tested files in a private
  temporary tree under `/tmp` before creating user/network namespaces, so
  sudo does not require namespace-root to traverse a runner-owned checkout.
  It refuses the original namespaces and validates real batches, atomic
  failure, idempotence, configuration changes, independent quota blocks,
  verifier failures, TCP/UDP TProxy original destinations, DNS delivery,
  published-port coexistence and WAN-mark bypass. It does not invoke host
  services, apply sysctls or write quota state.
- If unprivileged namespaces are restricted, use a disposable VM or run
  `sudo bash tests/nftables.sh`; namespace isolation remains mandatory.
  CI runs both suites, including the isolated kernel tests.

See [../AGENTS.md](../AGENTS.md) for static checks. Full installer/monitor
lifecycle testing still requires a disposable Debian/Ubuntu VM with isolated
filesystem and services; a network namespace alone is insufficient.
