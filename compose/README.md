# Compose Services

This directory contains optional Docker Compose stacks that complement the gateway role provided by `faure.sh`. Each subdirectory is self-contained and can be deployed independently with `docker compose up -d`.

## Prerequisites

- Docker Engine and the Compose plugin (see [misc_scripts/install-docker.fish](../misc_scripts/install-docker.fish)).
- Host network access (`network_mode: host`) and `NET_ADMIN` capability for services that bind directly to the gateway.
- Image pulls use the `docker.1ms.run` mirror; replace with the upstream registry if your network does not require a mirror.

## Notes

- Adjust DNS, IP addresses, and volume paths in each `compose.yaml` to match your environment before first launch.
- For TProxy integration, use host networking and bind both TCP/UDP TProxy and DNS listeners to LAN-reachable addresses before starting `tproxy-routing.service`. Ports must match `TPROXY_PORT` / `TPROXY_DNS_PORT` in `/etc/faure/config.sh`.
- The gateway manages dedicated nftables tables without changing Docker's firewall backend or flushing its rules. Bridge-originated traffic is not intercepted; see [hook ordering and firewall boundaries](../scripts/README.md#nftables-and-docker-coexistence).
- Logs are capped via the `json-file` driver in each stack to avoid filling the disk on long-running gateways.

## Secrets

Credentials are not committed. Stacks that need them read an untracked env file next to `compose.yaml` (ignored via `compose/**/*.env`); copy the `*.env.example` template and fill it in:

| Stack | File | Variables |
| ----- | ---- | --------- |
| `mihomo` (neko-master) | `neko.env` | `COOKIE_SECRET` (e.g. `openssl rand -hex 32`) |
| `pi-hole` | `pihole.env` | `FTLCONF_webserver_api_password` (when unset, Pi-hole generates a random password and prints it in its log) |

```bash
cd compose/mihomo
cp neko.env.example neko.env && chmod 600 neko.env
sed -i "s/change-me/$(openssl rand -hex 32)/" neko.env
```
