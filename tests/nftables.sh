#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: nftables.sh
# Author: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-07
#
# Only render/apply firewall functions in private user/network namespaces.
# Never run setup/monitor/installer entrypoints or change host services/sysctls.

set -o errexit -o nounset -o pipefail

if [ "${1:-}" != "--isolated" ]; then
    for cmd in unshare nsenter ip nft python3; do
        command -v "$cmd" >/dev/null || {
            printf 'Required test command not found: %s\n' "$cmd" >&2
            exit 1
        }
    done
    # Under sudo, namespace-root cannot traverse the runner's private home.
    # Stage only the tested files in a caller-owned tree; keep isolation intact.
    SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    STAGE_DIR=$(mktemp -d /tmp/faure-nftables.XXXXXX)
    STAGED_SCRIPTS=(config.sh utils.sh setup-multipath.sh setup-tproxy.sh monitor-traffic-limit.sh verify-network.sh)
    cleanup_stage() {
        local script
        for script in "${STAGED_SCRIPTS[@]}"; do
            rm -f "$STAGE_DIR/scripts/$script"
        done
        rm -f "$STAGE_DIR/tests/nftables.sh"
        rmdir "$STAGE_DIR/scripts" "$STAGE_DIR/tests" "$STAGE_DIR"
    }
    trap cleanup_stage EXIT
    mkdir "$STAGE_DIR/scripts" "$STAGE_DIR/tests"
    for script in "${STAGED_SCRIPTS[@]}"; do
        cp "$SOURCE_ROOT/scripts/$script" "$STAGE_DIR/scripts/$script"
    done
    cp "$SOURCE_ROOT/tests/nftables.sh" "$STAGE_DIR/tests/nftables.sh"
    cd "$STAGE_DIR"
    TMPDIR="$STAGE_DIR" unshare --user --map-root-user --net bash "$STAGE_DIR/tests/nftables.sh" --isolated \
        "$(readlink /proc/self/ns/net)" "$(readlink /proc/self/ns/user)"
    exit 0
fi
if [ "$#" -ne 3 ] || [ "$(id -u)" -ne 0 ] \
    || [ "$(readlink /proc/self/ns/net)" = "$2" ] \
    || [ "$(readlink /proc/self/ns/user)" = "$3" ]; then
    printf 'Refusing to test outside private user and network namespaces.\n' >&2
    exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR=$(mktemp -d)
trap 'rm -f "$TEST_DIR/config" "$TEST_DIR/before" "$TEST_DIR/after" "$TEST_DIR/sentinel" "$TEST_DIR/output"; rmdir "$TEST_DIR"' EXIT
export FAURE_CONFIG="$TEST_DIR/config"
cat >"$FAURE_CONFIG" <<'EOF'
export IF1=lan0 IF2=wan1 LAN_IF=lan0 LAN_NET=192.168.50.0/24
export TABLE1=100 TABLE2=101
export MARK1=0x100 MARK2=0x200 TPROXY_MARK=0x1
export TPROXY_TABLE=200 PRIO_TPROXY=99 CHAIN_NAME=MIHOMO_TPROXY
export PRIO_MARK1=90 PRIO_MARK2=91 PRIO_SRC1=100 PRIO_SRC2=101
export TPROXY_PORT=8848 TPROXY_DNS_PORT=1053
export TPROXY_WAIT_TIMEOUT=0 TPROXY_WAIT_INTERVAL=2
export TTL_BYPASS_ENABLED=1 TTL_BYPASS_VALUE=65
EOF
# shellcheck source=../scripts/setup-multipath.sh
source "$ROOT_DIR/scripts/setup-multipath.sh"
# shellcheck source=../scripts/setup-tproxy.sh
source "$ROOT_DIR/scripts/setup-tproxy.sh"
# shellcheck source=../scripts/monitor-traffic-limit.sh
source "$ROOT_DIR/scripts/monitor-traffic-limit.sh"

# Simulate an independent firewall's port publication and WAN connmark.
nft -f - <<'EOF'
table ip unrelated {
    counter wan_bypass {}
    chain marking {
        type filter hook prerouting priority mangle - 20;
        udp dport 18082 ct mark set 0x100
    }
    chain observe {
        type filter hook prerouting priority mangle + 30;
        udp dport 18082 meta mark 0x100 counter name wan_bypass
    }
    chain dstnat {
        type nat hook prerouting priority dstnat;
        iifname "lan0" ip daddr 192.168.50.1 meta l4proto { tcp, udp } th dport 53 redirect to :1054
    }
}
EOF
nft -s list table ip unrelated >"$TEST_DIR/sentinel"

HAS_IF1=1 HAS_IF2=1
CONFIGURED_UPLINKS=("$IF1" "$IF2")
render_multipath_nft | nft_transaction --check
render_multipath_nft | nft_transaction
render_tproxy_nft | nft_transaction --check
render_tproxy_nft | nft_transaction
nft -s list table inet faure_multipath >"$TEST_DIR/before"
render_multipath_nft | nft_transaction
nft -s list table inet faure_multipath >"$TEST_DIR/after"
cmp "$TEST_DIR/before" "$TEST_DIR/after"
nft -s list table ip faure_tproxy >"$TEST_DIR/before"
render_tproxy_nft | nft_transaction
nft -s list table ip faure_tproxy >"$TEST_DIR/after"
cmp "$TEST_DIR/before" "$TEST_DIR/after"

if {
    render_tproxy_nft
    printf 'add rule ip faure_tproxy nonexistent_chain drop\n'
} | nft_transaction >"$TEST_DIR/output" 2>&1; then
    printf 'An invalid transaction unexpectedly succeeded.\n' >&2
    exit 1
fi
nft -s list table ip faure_tproxy >"$TEST_DIR/after"
cmp "$TEST_DIR/before" "$TEST_DIR/after"
printf '[PASS] Atomic replacements, repeat application and failed-batch rollback.\n'

LAN_IF=lan9 LAN_NET=192.168.60.0/24 CHAIN_NAME=RENAMED
render_tproxy_nft | nft_transaction
if nft list chain ip faure_tproxy MIHOMO_TPROXY >/dev/null 2>&1; then
    printf 'Old proxy chain survived a configuration change.\n' >&2
    exit 1
fi
IF2="" HAS_IF2=0 TTL_BYPASS_ENABLED=0
CONFIGURED_UPLINKS=("$IF1")
render_multipath_nft | nft_transaction
nft list table inet faure_multipath >"$TEST_DIR/after"
if grep -qE 'wan1|ip ttl set|ip6 hoplimit set' "$TEST_DIR/after"; then
    printf 'Stale secondary-uplink or TTL rules survived reconfiguration.\n' >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$FAURE_CONFIG"
HAS_IF2=1
CONFIGURED_UPLINKS=("$IF1" "$IF2")
render_multipath_nft | nft_transaction
render_tproxy_nft | nft_transaction
printf '[PASS] Interface, chain and TTL changes remove stale rules.\n'

IFACE=lan0
block_interface
block_interface
IFACE=wan1
block_interface
IFACE=wan.100
block_interface
clear_traffic_limit_block lan0
clear_traffic_limit_block lan0
nft get element inet faure_traffic blocked_ifaces '{ "wan1", "wan.100" }' >/dev/null
if nft get element inet faure_traffic blocked_ifaces '{ "lan0" }' >/dev/null 2>&1; then
    printf 'Quota unblock left the interface in the blocked set.\n' >&2
    exit 1
fi
[ "$(nft list chain inet faure_traffic forward | grep -c ' drop')" -eq 2 ]
nft_delete_table inet faure_traffic
printf '[PASS] Independent, idempotent quota blocks for multiple interfaces.\n'

ip link set lo up
ip link add lan0 type veth peer name client0
ip address add 192.168.50.1/24 dev lan0
ip link set lan0 up
ip link add wan1 type veth peer name upstream0
ip address add 198.51.100.2/24 dev wan1
ip link set wan1 up
ip route add default dev wan1
setup_routing >/dev/null
setup_routing >/dev/null

python3 - <<'PY'
import concurrent.futures
import json
import os
import socket
import struct
import subprocess
import sys

client_code = """
import json, socket, sys
print("ready", flush=True)
for line in sys.stdin:
    protocol, address, port = json.loads(line)
    if protocol == "tcp":
        with socket.create_connection((address, port), timeout=3) as client:
            client.sendall(b"test")
            reply = client.recv(64)
    else:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.settimeout(3)
            client.sendto(b"test", (address, port))
            reply = client.recvfrom(64)[0] if protocol == "udp" else b""
    print(reply.decode(), flush=True)
"""
child = subprocess.Popen(
    ["unshare", "--net", sys.executable, "-u", "-c", client_code],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
)
listeners = []
try:
    assert child.stdout.readline().strip() == "ready", "Client namespace failed"
    subprocess.run(["ip", "link", "set", "client0", "netns", str(child.pid)], check=True)
    for args in (
        ["link", "set", "lo", "up"],
        ["address", "add", "192.168.50.2/24", "dev", "client0"],
        ["link", "set", "client0", "up"],
        ["route", "add", "default", "via", "192.168.50.1"],
    ):
        subprocess.run(["nsenter", "-t", str(child.pid), "-n", "ip", *args], check=True)

    def listen(port, protocol, transparent):
        kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
        listener = socket.socket(socket.AF_INET, kind)
        listeners.append(listener)
        listener.settimeout(5)
        if transparent:
            listener.setsockopt(socket.SOL_IP, 19, 1)  # IP_TRANSPARENT
            if protocol == "udp":
                listener.setsockopt(socket.SOL_IP, 20, 1)  # IP_RECVORIGDSTADDR
        listener.bind(("0.0.0.0", port))
        if protocol == "tcp":
            listener.listen()
        return listener

    def serve(listener, protocol, payload, transparent):
        if protocol == "tcp":
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(3)
                if transparent:
                    assert connection.getsockname() == ("203.0.113.1", 18080)
                assert connection.recv(64) == b"test"
                connection.sendall(payload)
        else:
            data, ancillary, _, peer = listener.recvmsg(64, 128)
            assert data == b"test"
            if transparent:
                original = next(value for level, kind, value in ancillary
                                if level == socket.SOL_IP and kind == 20)
                assert socket.inet_ntoa(original[4:8]) == "203.0.113.1"
                assert struct.unpack("!H", original[2:4])[0] == 18081
            listener.sendto(payload, peer)

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        futures = []
        for port, prefix, transparent in (
            (int(os.environ["TPROXY_PORT"]), "proxy", True),
            (int(os.environ["TPROXY_DNS_PORT"]), "dns", False),
            (1054, "published", False),
        ):
            for protocol in ("tcp", "udp"):
                listener = listen(port, protocol, transparent)
                futures.append(pool.submit(
                    serve, listener, protocol, f"{prefix}-{protocol}".encode(), transparent
                ))
        for protocol, address, port, expected in (
            ("tcp", "203.0.113.1", 18080, "proxy-tcp"),
            ("udp", "203.0.113.1", 18081, "proxy-udp"),
            ("tcp", "8.8.8.8", 53, "dns-tcp"),
            ("udp", "8.8.8.8", 53, "dns-udp"),
            ("tcp", "192.168.50.1", 53, "published-tcp"),
            ("udp", "192.168.50.1", 53, "published-udp"),
        ):
            child.stdin.write(json.dumps([protocol, address, port]) + "\n")
            child.stdin.flush()
            actual = child.stdout.readline().strip()
            assert actual == expected, (protocol, address, port, actual, expected)
        for future in futures:
            future.result()
    child.stdin.write(json.dumps(["send", "203.0.113.1", 18082]) + "\n")
    child.stdin.flush()
    assert child.stdout.readline() == "\n"
    counters = json.loads(subprocess.check_output(
        ["nft", "-j", "list", "counter", "ip", "unrelated", "wan_bypass"], text=True
    ))
    counter = next(item["counter"] for item in counters["nftables"] if "counter" in item)
    assert counter["packets"] == 1, "TProxy overwrote the restored WAN mark"
finally:
    for listener in listeners:
        listener.close()
    child.stdin.close()
    try:
        child.wait(timeout=3)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait()
    child.stdout.close()
assert child.returncode == 0, "Client process failed"
print("[PASS] LAN TCP/UDP TProxy, original destinations, DNS redirect, published ports and WAN-mark bypass.")
PY

# shellcheck source=../scripts/verify-network.sh
source "$ROOT_DIR/scripts/verify-network.sh"
RULES=$(ip -4 -N rule show)
check_nftables >"$TEST_DIR/output"
if [ "$FAIL_COUNT" -ne 0 ]; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
LAN_NET=192.168.50.2/32
render_multipath_nft | nft_transaction
render_tproxy_nft | nft_transaction
FAIL_COUNT=0
check_nftables >"$TEST_DIR/output"
if [ "$FAIL_COUNT" -ne 0 ]; then
    cat "$TEST_DIR/output" >&2
    exit 1
fi
LAN_NET=192.168.50.0/24
render_multipath_nft | nft_transaction
render_tproxy_nft | nft_transaction
nft flush chain inet faure_multipath output
FAIL_COUNT=0
check_nftables >"$TEST_DIR/output"
[ "$FAIL_COUNT" -gt 0 ]
grep -q 'Output connmark restoration.*MISSING' "$TEST_DIR/output"
render_multipath_nft | nft_transaction
TPROXY_DNS_PORT=1055 FAIL_COUNT=0
check_nftables >"$TEST_DIR/output"
[ "$FAIL_COUNT" -gt 0 ]
grep -q 'DNS redirect to 1055.*MISSING' "$TEST_DIR/output"
TPROXY_DNS_PORT=1053
nft_delete_table ip faure_tproxy
FAIL_COUNT=0
check_nftables >"$TEST_DIR/output"
[ "$FAIL_COUNT" -gt 0 ]
grep -q 'policy routing exists.*missing' "$TEST_DIR/output"
cleanup_tproxy_firewall >/dev/null
cleanup_tproxy_firewall >/dev/null
RULES=$(ip -4 -N rule show)
FAIL_COUNT=0
check_nftables >"$TEST_DIR/output"
[ "$FAIL_COUNT" -eq 0 ]
nft_delete_table inet faure_multipath
nft_delete_table inet faure_multipath
nft_delete_table inet faure_traffic
nft_delete_table inet faure_traffic
nft -s list table ip unrelated >"$TEST_DIR/after"
cmp "$TEST_DIR/sentinel" "$TEST_DIR/after"
printf '[PASS] Live verifier catches partial/stale state; cleanup preserves unrelated firewall tables.\n'
