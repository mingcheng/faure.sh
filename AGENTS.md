# AGENTS.md

Bash toolkit that turns a Debian/Ubuntu box into a dual-WAN (or one-NIC side-router) gateway with TProxy. User-facing docs: [README.md](README.md) (English), [README_CN.md](README_CN.md) (Simplified Chinese); script reference and variable table: [scripts/README.md](scripts/README.md), sysctl notes: [sysctl.d/README.md](sysctl.d/README.md), compose stacks: [compose/README.md](compose/README.md).

## Development and validation

There is no application build. Run the safe mocked regression suite and static checks from the repository root; [.github/workflows/lint.yml](.github/workflows/lint.yml) is the CI source of truth. [mise.toml](mise.toml) manages only `shfmt`, not the complete lint toolchain. Prefer checks scoped to changed files locally.

```bash
bash tests/regression.sh
bash tests/nftables.sh
for script in scripts/*.sh install.sh tests/*.sh; do bash -n "$script" || exit 1; done
shellcheck -x -e SC1091 -e SC2034 -S warning scripts/*.sh install.sh tests/*.sh
shfmt -d -i 4 -ci -bn $(find . -name '*.sh' -not -path './.git/*')
fish -n misc_scripts/*.fish
```

CI also checks these surfaces; documentation-only changes still need the Markdown and EditorConfig checks:

- Markdown: `markdownlint-cli2 AGENTS.md` (substitute changed Markdown paths), using [.markdownlint.json](.markdownlint.json).
- File formatting: `editorconfig-checker AGENTS.md` (substitute changed paths), using [.editorconfig](.editorconfig) and [.editorconfig-checker.json](.editorconfig-checker.json).
- YAML and Compose: `yamllint -c .yamllint.yml <file>` and `docker compose -f <compose-file> config --quiet`. Validate definitions without starting stacks.
- GitHub Actions: `actionlint`.
- systemd units: `systemd-analyze verify` on Linux. The current CI job reports verification issues as warnings, so a green workflow alone does not establish unit correctness.

Scripts mutate live routing/nftables state and need root — do **not** run `setup-*.sh`, `monitor-*.sh` or `install.sh` on the dev machine to "test" changes. Use the test suites and relevant static checks; `verify-kernel.sh` is read-only but requires the target Linux sysctl environment.

[tests/regression.sh](tests/regression.sh) is also safe locally: it sources guarded function definitions, substitutes command mocks, and writes only temporary fixtures. Keep installer/setup/monitor entrypoints out of these tests.

[tests/nftables.sh](tests/nftables.sh) stages only its required files in a private temporary tree under `/tmp`, then validates real nftables transactions and TCP/UDP delivery in new user/network namespaces. It needs Linux, nftables, iproute2, util-linux and Python 3. Only guarded firewall/routing functions run: no host sysctls, services or quota files. CI uses sudo to avoid unprivileged namespace restrictions; staging avoids accessing runner-owned private paths from namespace-root. Keep both namespace guards and cleanup intact.

For behavioral checks, use a disposable Debian/Ubuntu VM with isolated networking and filesystem state, and point `FAURE_CONFIG` / `UPLINK_STATE_FILE` at disposable files. A plain `unshare -rnm` is not sufficient for the full installer/monitor lifecycle: traffic monitoring persists data under `/var/lib/faure/traffic`, and uplink monitoring invokes systemd. Namespace-based fixtures must also isolate filesystem writes and access to host services.

## Architecture

- [scripts/config.sh](scripts/config.sh) holds all defaults, then sources the first existing override of `$FAURE_CONFIG`, `/etc/faure/config.sh`, `/etc/default/faure`. Never instruct users to edit `config.sh` directly.
- [scripts/utils.sh](scripts/utils.sh) sources `config.sh`; every script only does `source "$SCRIPT_DIR/utils.sh"`. Shared logging, network discovery/probes, `uplink_needs_restore`, `validate_uint`/`validate_routing_config`/`validate_nft_config`/`validate_ttl_config`, and nftables transaction/query/cleanup helpers belong there. Do not redefine colors/loggers per script; getters must print empty + exit 0 when nothing is found so they are safe under `pipefail`.
- Native nftables owns only `inet faure_multipath`, `ip faure_tproxy` and `inet faure_traffic`. The setup renderers generate complete table transactions; validate with `nft --check` before changing routing, then replace atomically without deleting the live table first. Traffic quotas preserve a shared `blocked_ifaces` set, so separate interfaces cannot clear each other's blocks. No legacy firewall backend remains; document old-release teardown rather than adding compatibility rule parsers.
- [install.sh](install.sh) installs target-host packages and configuration, rewrites systemd paths, and enables units. It preserves an existing `/etc/faure/config.sh` on reruns and does not start the routing services or apply sysctls automatically; preserve those boundaries.
- systemd chain: `multipath-routing.service` → `tproxy-routing.service` (both `oneshot`, `RemainAfterExit`; tproxy declares `Requires=`/`After=` multipath and `After=` Docker). `monitor-uplink.timer` triggers the non-enabled `monitor-uplink.service`. It restarts multipath on uplink/routing changes or a missing multipath nftables table; independently starts inactive TProxy or restarts active TProxy with a missing table. Disabled/masked TProxy units are left alone. Query failures are errors, not missing-table signals. Only successful multipath setup writes `$UPLINK_STATE_FILE`, so failed restarts are retried. Unit executable paths ship quoted under `/root/faure.sh/scripts/`; the installer rewrites/escapes them.
- Keep `TimeoutStartSec` in [systemd/tproxy-routing.service](systemd/tproxy-routing.service) above `TPROXY_WAIT_TIMEOUT` in [scripts/config.sh](scripts/config.sh), leaving time for rule setup; the current defaults are 360 and 300 seconds respectively.

## Conventions

- Shebang `#!/usr/bin/env bash`; 4-space indent, shfmt `-ci -bn` style. `setup-*.sh` use `set -o errexit -o nounset -o pipefail` — guard optional vars with `${VAR:-}` and commands that may fail with `|| true`.
- Defaults in `config.sh` use `export VAR="${VAR:-default}"` so env/override values win (use `${VAR-default}` when an explicit empty value is meaningful, e.g. `IF2`, `IF1_GW_FALLBACK`). Values derived from other variables (`LAN_IF`) are resolved after the override block.
- Validate route tables/priorities before setup **and teardown**: private numeric table IDs must be distinct and exclude 0/253/254/255; distinct priorities in 1..32765 put all fwmark rules before both source rules. Use bounded decimal validation before Bash arithmetic; do not accept accidental octal inputs or overflow quota percentages.
- Every network mutation must be **idempotent** (scripts re-run on every uplink change):
  - nftables setup: create-if-absent, delete and recreate the owned table **in one batch**; interface/chain/port/TTL changes leave no stale rules
  - nftables cleanup: use `nft_delete_table`; never flush the global ruleset or another application's table
  - policy rules: `while ip rule del priority N 2>/dev/null; do :; done` before `ip rule add`
- Hook order: multipath prerouting/output `mangle - 10`; TProxy `mangle + 20`; DNS `dstnat + 10`; masquerade `srcnat + 10`; quota drops `filter - 10`. nftables `accept` ends only one base chain: TProxy and DNS must explicitly skip both WAN marks. Preserve router-local/private destination bypass and LAN ingress scoping for Docker coexistence.
- Every feature must work in **one-NIC mode** (`IF2=""` or `IF2=$IF1`): branch on `secondary_uplink_enabled` / `HAS_SECONDARY_UPLINK`, and keep [scripts/verify-network.sh](scripts/verify-network.sh) skipping IF2/TABLE2/MARK2 checks.
- `MULTIPATH_MODE` (`balance`|`failover`) only applies when both uplinks are UP; single-uplink paths ignore it.
- Verify policy selectors and destination tables, not just priority presence. Use numeric `ip -4 -N rule show` output so table aliases cannot cause false failures; share uplink-route checks with the monitor.
- IPv4 TTL/forwarding-block changes need the corresponding IPv6 Hop-Limit/block behavior in the same `inet` table. TProxy and dual-WAN policy routing remain IPv4-only; do not implicitly enable IPv6 or proxy local/container-originated traffic.
- Preserve existing header blocks (copyright, `File:`, `Author:`, `Last Modified:`) and bump `Last Modified` when present.

## Keep in sync when adding/changing a config variable

1. Default in [scripts/config.sh](scripts/config.sh)
2. Commented template in [install.sh](install.sh) (`/etc/faure/config.sh` heredoc)
3. Variable table in [scripts/README.md](scripts/README.md) and, if user-facing, the examples in [README.md](README.md) and [README_CN.md](README_CN.md); keep both language versions aligned
4. Checks in [scripts/verify-network.sh](scripts/verify-network.sh) if it affects tables/marks/priorities/chains

New sysctl files under [sysctl.d/](sysctl.d/) are auto-verified by [scripts/verify-kernel.sh](scripts/verify-kernel.sh); add them to the explicit uninstall file list in [README.md](README.md) (never a glob) and the table in [sysctl.d/README.md](sysctl.d/README.md). Set each key in exactly one file, and remember distro files (e.g. `/usr/lib/sysctl.d/50-default.conf`) override ours when they sort later by name. Keys that need a module at boot go with a matching entry in [modules-load.d/faure.conf](modules-load.d/faure.conf). New systemd units must also be added to `SERVICES` in [install.sh](install.sh). Compose stacks never commit credentials: use `env_file: [{path: ./<name>.env, required: false}]` plus a committed `<name>.env.example`.
