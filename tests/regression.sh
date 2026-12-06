#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: regression.sh
# Author: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-07
#
# Only source guarded scripts and exercise functions with command mocks.
# Never invoke the installer, setup or monitor entrypoints here.
# shellcheck disable=SC2317

set -o errexit -o nounset -o pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR/netplan"; rm -f "$TEST_DIR/config" "$TEST_DIR/calls" "$TEST_DIR/output" "$TEST_DIR/rules" "$TEST_DIR/rules-next" "$TEST_DIR/check-rules" "$TEST_DIR/uplink_status"; rmdir "$TEST_DIR"' EXIT
export FAURE_CONFIG="$TEST_DIR/config"
export IF1=wan0 IF2=wan1 LAN_IF=wan0
export TPROXY_PORT=8848 TPROXY_DNS_PORT=53
export TABLE1=100 TABLE2=101 TPROXY_TABLE=200
export MARK1=0x100 MARK2=0x200 TPROXY_MARK=0x1
export PRIO_MARK1=90 PRIO_MARK2=91 PRIO_TPROXY=99 PRIO_SRC1=100 PRIO_SRC2=101
export UPLINK_STATE_FILE="$TEST_DIR/uplink_status"
: >"$FAURE_CONFIG"
# shellcheck source=../scripts/utils.sh
source "$ROOT_DIR/scripts/utils.sh"

assert_equal() {
    if [ "$1" != "$2" ]; then
        printf 'Expected: %s\nActual:   %s\n' "$1" "$2" >&2
        return 1
    fi
}

assert_status() {
    local expected=$1 status=0
    shift
    "$@" >"$TEST_DIR/output" 2>&1 || status=$?
    if [ "$expected" -ne "$status" ]; then
        cat "$TEST_DIR/output" >&2
        assert_equal "$expected" "$status"
    fi
}

assert_calls() {
    local count
    count=$(FAURE_TEST_TEXT="$1" awk 'index($0, ENVIRON["FAURE_TEST_TEXT"]) { n++ } END { print n+0 }' "$TEST_DIR/calls")
    assert_equal "$2" "$count"
}

test_config_precedence() (
    unset IF1 IF2 LAN_IF
    # shellcheck source=../scripts/config.sh
    source "$ROOT_DIR/scripts/config.sh"
    assert_equal "eth0/eth1/eth0" "$IF1/$IF2/$LAN_IF"
    IF1=environment0
    IF2=""
    unset LAN_IF
    # shellcheck source=../scripts/config.sh
    source "$ROOT_DIR/scripts/config.sh"
    assert_equal "environment0//environment0" "$IF1/$IF2/$LAN_IF"
    printf '%s\n' 'export IF1=override0' >"$FAURE_CONFIG"
    unset LAN_IF
    # shellcheck source=../scripts/config.sh
    source "$ROOT_DIR/scripts/config.sh"
    assert_equal "override0//override0" "$IF1/$IF2/$LAN_IF"
    assert_equal "$FAURE_CONFIG" "$FAURE_CONFIG_LOADED"
)

test_single_uplink() (
    get_ip() { printf '%s' "${ADDRESS:-}"; }
    IF2=""
    assert_status 1 secondary_uplink_configured
    IF2="$IF1"
    assert_status 1 secondary_uplink_enabled
    IF2=wan1
    assert_status 0 secondary_uplink_configured
    assert_status 1 secondary_uplink_enabled
    ADDRESS=192.0.2.2
    assert_status 0 secondary_uplink_enabled
    assert_equal BOTH "$(uplink_state 1 1)"
    assert_equal IF1_ONLY "$(uplink_state 1 0)"
    assert_equal IF2_ONLY "$(uplink_state 0 1)"
    assert_equal NONE "$(uplink_state 0 0)"
)

test_empty_getters() (
    ip() { return 1; }
    IF1_GW_FALLBACK=""
    assert_equal "" "$(get_ip wan0)"
    assert_equal "" "$(get_subnet wan0)"
    assert_equal "" "$(get_gateway wan0 100)"
)

test_gateway_prefers_updated_routes() (
    ip() {
        case "$*" in
            "-4 route show default dev wan0") printf '%s\n' "$MAIN_ROUTES" ;;
            "-4 route show table 100 default dev wan0")
                printf '%s\n' 'default via 192.0.2.1 dev wan0 src 192.0.2.2'
                ;;
            "route get 192.0.2.1 dev wan0") return 0 ;;
            *) return 99 ;;
        esac
    }
    MAIN_ROUTES=$'default via 192.0.2.1 dev wan0\ndefault via 192.0.2.254 dev wan0 proto dhcp metric 100'
    assert_equal 192.0.2.254 "$(get_gateway wan0 100)"
    MAIN_ROUTES='default via 192.0.2.253 dev wan0 proto static'
    assert_equal 192.0.2.253 "$(get_gateway wan0 100)"
    MAIN_ROUTES='default via 192.0.2.254 dev wan0 proto dhcp linkdown'
    assert_equal 192.0.2.1 "$(get_gateway wan0 100)"
    MAIN_ROUTES=$'default\n\tnexthop via 192.0.2.9 dev wan0 weight 1\n\tnexthop via 198.51.100.1 dev wan1 weight 1'
    assert_equal 192.0.2.9 "$(get_gateway wan0)"
    MAIN_ROUTES=""
    assert_equal 192.0.2.1 "$(get_gateway wan0 100)"
)

test_subnet_ignores_host_routes() (
    ip() {
        case "$*" in
            "-4 route show dev wan0 scope link")
                printf '%s\n' \
                    '10.0.0.1 scope link' \
                    '192.0.2.0/24 proto kernel scope link src 192.0.2.2 linkdown' \
                    '192.0.2.0/24 proto kernel scope link src 192.0.2.2'
                ;;
            *) return 99 ;;
        esac
    }
    assert_equal "192.0.2.0/24" "$(get_subnet wan0)"
)

mock_probes() {
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "link show wan0") return 0 ;;
            "-4 route add "*) return "${ADD_STATUS:-0}" ;;
            "-4 route del "*) return "${DELETE_STATUS:-0}" ;;
            *) return 99 ;;
        esac
    }
    ping() {
        printf 'ping %s\n' "$*" >>"$TEST_DIR/calls"
        return "${PING_STATUS:-0}"
    }
    timeout() {
        printf 'timeout %s\n' "$*" >>"$TEST_DIR/calls"
        return "${TCP_STATUS:-0}"
    }
}

test_probe_preserves_existing_routes() (
    mock_probes
    ADD_STATUS=2 PING_STATUS=1
    assert_status 1 check_connectivity wan0 192.0.2.1
    assert_calls "ip -4 route add " 2
    assert_calls "route replace" 0
    assert_calls "route del" 0
    assert_calls "ping " 2
    assert_calls "timeout " 0
)

test_probe_existing_route_icmp() (
    mock_probes
    ADD_STATUS=2
    assert_status 0 check_connectivity wan0 192.0.2.1
    assert_calls "ping " 1
    assert_calls "route del" 0
    assert_calls "timeout " 0
)

test_probe_icmp_cleanup() (
    mock_probes
    assert_status 0 check_connectivity wan0 192.0.2.1
    assert_calls "ip -4 route add 223.5.5.5/32 via 192.0.2.1 dev wan0 metric 0" 1
    assert_calls "ip -4 route del 223.5.5.5/32 via 192.0.2.1 dev wan0 metric 0" 1
    assert_calls "timeout " 0
)

test_probe_tcp_cleanup() (
    mock_probes
    PING_STATUS=1
    assert_status 0 check_connectivity wan0 192.0.2.1
    assert_calls "timeout " 1
    assert_calls "route del" 1
)

test_probe_failure_cleanup() (
    mock_probes
    PING_STATUS=1 TCP_STATUS=1
    assert_status 1 check_connectivity wan0 192.0.2.1
    assert_calls "route add" 2
    assert_calls "route del" 2
)

test_probe_without_gateway() (
    mock_probes
    PING_STATUS=1
    assert_status 1 check_connectivity wan0 ""
    assert_calls "route add" 0
    assert_calls "route del" 0
    assert_calls "timeout " 0
)

test_probe_cleanup_failure() (
    mock_probes
    DELETE_STATUS=1
    assert_status 1 check_connectivity wan0 192.0.2.1
)

test_probe_termination_cleanup() (
    mock_probes
    # Signal only the dedicated probe subshell, not the test runner.
    ping() { /bin/sh -c 'kill -TERM "$PPID"'; }
    assert_status 1 check_connectivity wan0 192.0.2.1
    assert_calls "route add" 1
    assert_calls "route del" 1
)

mock_nft() {
    nft() {
        printf 'nft %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "--check -f -")
                cat >"$TEST_DIR/check-rules"
                return "${NFT_CHECK_STATUS:-0}"
                ;;
            "-f -")
                cat >"$TEST_DIR/rules-next"
                [ "${NFT_STATUS:-0}" -eq 0 ] || return 1
                mv "$TEST_DIR/rules-next" "$TEST_DIR/rules"
                ;;
            "list tables")
                [ "${NFT_QUERY_STATUS:-0}" -eq 0 ] || return 1
                printf '%s\n' "${NFT_TABLES-$'table inet faure_multipath\ntable ip faure_tproxy'}"
                ;;
            *) return 99 ;;
        esac
    }
}

test_multipath_nft_generation() (
    # shellcheck source=../scripts/setup-multipath.sh
    source "$ROOT_DIR/scripts/setup-multipath.sh"
    mock_nft
    HAS_IF1=1 HAS_IF2=1
    CONFIGURED_UPLINKS=("$IF1" "$IF2")
    TTL_BYPASS_ENABLED=1 TTL_BYPASS_VALUE=65
    render_multipath_nft | nft_transaction
    assert_calls "nft -f -" 1
    grep -qF 'type filter hook prerouting priority mangle - 10;' "$TEST_DIR/rules"
    grep -qF 'type route hook output priority mangle - 10;' "$TEST_DIR/rules"
    grep -qF 'meta nfproto ipv4 ct mark != 0 meta mark set ct mark' "$TEST_DIR/rules"
    grep -qF 'meta mark { 0x100, 0x200 } ct mark set meta mark' "$TEST_DIR/rules"
    grep -qF 'iifname "wan1" ct state new meta mark set 0x200' "$TEST_DIR/rules"
    grep -qF 'type nat hook postrouting priority srcnat + 10;' "$TEST_DIR/rules"
    grep -qF 'meta nfproto ipv4 oifname "wan1" masquerade' "$TEST_DIR/rules"
    grep -qF 'oifname "wan0" ip ttl set 65' "$TEST_DIR/rules"
    grep -qF 'oifname "wan1" ip6 hoplimit set 65' "$TEST_DIR/rules"
    awk '
        /ip saddr .* return/ { bypass = NR }
        /ct state new/ && !mark { mark = NR }
        END { exit !(bypass && mark && bypass < mark) }
    ' "$TEST_DIR/rules"
)

test_multipath_single_and_inactive_uplink() (
    # shellcheck source=../scripts/setup-multipath.sh
    source "$ROOT_DIR/scripts/setup-multipath.sh"
    HAS_IF1=1 HAS_IF2=0
    CONFIGURED_UPLINKS=("$IF1" "$IF2")
    TTL_BYPASS_ENABLED=0
    render_multipath_nft >"$TEST_DIR/rules"
    grep -qF 'oifname "wan1" masquerade' "$TEST_DIR/rules"
    assert_status 1 grep -qF 'iifname "wan1" ct state new' "$TEST_DIR/rules"
    IF2=""
    CONFIGURED_UPLINKS=("$IF1")
    render_multipath_nft >"$TEST_DIR/rules"
    assert_status 1 grep -qE 'wan1|ip ttl set|ip6 hoplimit set' "$TEST_DIR/rules"
    IF2="$IF1"
    render_multipath_nft >"$TEST_DIR/rules-next"
    cmp "$TEST_DIR/rules" "$TEST_DIR/rules-next"
    HAS_IF1=0 HAS_IF2=1 IF2=wan1
    CONFIGURED_UPLINKS=("$IF1" "$IF2")
    render_multipath_nft >"$TEST_DIR/rules"
    assert_status 1 grep -qF 'iifname "wan0" ct state new' "$TEST_DIR/rules"
    grep -qF 'iifname "wan1" ct state new' "$TEST_DIR/rules"
)

mock_default_routes() {
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "-o -4 route show default") printf 'default via 192.0.2.1 dev wan0 metric 100\n' ;;
            "-4 route del default "*) return 0 ;;
            "route replace default "*) return "${REPLACE_STATUS:-0}" ;;
            *) return 99 ;;
        esac
    }
    HAS_IF1=1 HAS_IF2=1 IF1_UP=1 IF2_UP=1
    IP1=192.0.2.2 IP2=198.51.100.2 GW1=192.0.2.1 GW2=198.51.100.1
    CONFIGURED_UPLINKS=("$IF1" "$IF2")
}

test_default_route_rejects_invalid_mode_settings() (
    # shellcheck source=../scripts/setup-multipath.sh
    source "$ROOT_DIR/scripts/setup-multipath.sh"
    mock_default_routes
    MULTIPATH_MODE=balance WEIGHT2=1
    local value
    for value in 0 257 08 invalid; do
        WEIGHT1="$value"
        assert_status 1 configure_default_route
    done
    WEIGHT1=1 MULTIPATH_MODE=invalid
    assert_status 1 configure_default_route
    MULTIPATH_MODE=failover PRIMARY_IF=wan1
    assert_status 1 configure_default_route
    assert_calls "ip " 0
    MULTIPATH_MODE=balance WEIGHT1=256
    assert_status 0 configure_default_route
    assert_calls 'nexthop via 192.0.2.1 dev wan0 weight 256' 1
)

test_default_route_modes_and_single_uplink() (
    # shellcheck source=../scripts/setup-multipath.sh
    source "$ROOT_DIR/scripts/setup-multipath.sh"
    mock_default_routes
    MULTIPATH_MODE=balance WEIGHT1=1 WEIGHT2=3
    assert_status 0 configure_default_route
    assert_calls 'ip route replace default scope global nexthop via 192.0.2.1 dev wan0 weight 1 nexthop via 198.51.100.1 dev wan1 weight 3' 1
    MULTIPATH_MODE=failover PRIMARY_IF=IF2 WEIGHT1=invalid
    assert_status 0 configure_default_route
    assert_calls 'ip route replace default via 198.51.100.1 dev wan1 src 198.51.100.2' 1
    PRIMARY_IF=IF1
    assert_status 0 configure_default_route
    assert_calls 'ip route replace default via 192.0.2.1 dev wan0 src 192.0.2.2' 1
    IF1_UP=0 MULTIPATH_MODE=invalid PRIMARY_IF=invalid
    assert_status 0 configure_default_route
    assert_calls 'ip route replace default via 198.51.100.1 dev wan1 src 198.51.100.2' 2
    IF2_UP=0
    assert_status 0 configure_default_route
    assert_calls 'ip route replace default via 192.0.2.1 dev wan0 src 192.0.2.2' 2
    REPLACE_STATUS=1
    assert_status 1 configure_default_route
)

test_nft_config_validation() (
    local value
    for value in 'wan"; drop' 'too-long-interface' '..' ''; do
        LAN_IF="$value"
        assert_status 1 validate_nft_config
    done
    LAN_IF=wan0
    for value in '192.168.1.0/33' '999.0.0.0/8' '192.168.1.0/24; drop' '192.168.1.2/24'; do
        LAN_NET="$value"
        assert_status 1 validate_nft_config
    done
    LAN_NET=192.168.1.0/24
    for value in 0 0x0 08 -1 4294967296 '0x100; drop'; do
        MARK1="$value"
        assert_status 1 validate_nft_config
    done
    MARK1=512
    assert_status 1 validate_nft_config
    MARK1=1
    assert_status 1 validate_nft_config
    MARK1=256
    assert_status 0 validate_nft_config
    LAN_NET=192.168.1.2/32
    assert_status 0 validate_nft_config
)

test_routing_config_validation() (
    local value
    for value in 0 253 254 255 main local all 4294967296 0100; do
        TABLE1="$value"
        assert_status 1 validate_nft_config
    done
    TABLE1=100 TABLE2=100
    assert_status 1 validate_nft_config
    TABLE2=101 TPROXY_TABLE=100
    assert_status 1 validate_nft_config
    TPROXY_TABLE=200
    for value in 0 32766 32767 -1 abc 099; do
        PRIO_TPROXY="$value"
        assert_status 1 validate_nft_config
    done
    PRIO_TPROXY="$PRIO_MARK1"
    assert_status 1 validate_nft_config
    PRIO_TPROXY=99 PRIO_SRC1=50
    assert_status 1 validate_nft_config
    PRIO_SRC1=100 TABLE1=4294967295
    assert_status 0 validate_nft_config
)

test_cleanup_rejects_unsafe_config() (
    # shellcheck source=../scripts/disable-multipath.sh
    source "$ROOT_DIR/scripts/disable-multipath.sh"
    mock_nft
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        [[ $* != "rule del "* ]]
    }
    TPROXY_TABLE=254
    assert_status 1 cleanup_tproxy_firewall
    TPROXY_TABLE=200 TABLE2=255
    assert_status 1 cleanup_multipath_rules
    assert_calls "nft " 0
    assert_calls "ip " 0
)

test_invalid_ttl_rejected_before_rendering() (
    # shellcheck source=../scripts/setup-multipath.sh
    source "$ROOT_DIR/scripts/setup-multipath.sh"
    CONFIGURED_UPLINKS=("$IF1")
    TTL_BYPASS_ENABLED=1
    local value
    for value in 0 256 -1 abc 08 ''; do
        TTL_BYPASS_VALUE="$value"
        assert_status 1 render_multipath_nft
        assert_equal 0 "$(grep -c '^table ' "$TEST_DIR/output" || true)"
    done
    TTL_BYPASS_ENABLED=0
    assert_status 0 render_multipath_nft
    TTL_BYPASS_ENABLED=tru
    assert_status 1 render_multipath_nft
)

test_nft_errors_preserve_routing() (
    mock_nft
    NFT_STATUS=1
    ip() { printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"; }
    printf 'existing rules\n' >"$TEST_DIR/rules"
    assert_status 1 cleanup_tproxy_firewall
    assert_equal 'existing rules' "$(cat "$TEST_DIR/rules")"
    assert_calls "ip " 0
    assert_status 1 clear_traffic_limit_block wan1
)

test_tproxy_rules_scoped() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    render_tproxy_nft >"$TEST_DIR/rules"
    grep -qF 'meta mark { 0x100, 0x200 } return' "$TEST_DIR/rules"
    grep -qF 'fib daddr type local return' "$TEST_DIR/rules"
    grep -qF 'ip daddr @bypass_ipv4 return' "$TEST_DIR/rules"
    grep -qF 'meta l4proto { tcp, udp } th dport 53 return' "$TEST_DIR/rules"
    grep -qF "meta l4proto { tcp, udp } tproxy to :$TPROXY_PORT meta mark set $TPROXY_MARK accept" "$TEST_DIR/rules"
    grep -qF "iifname \"$LAN_IF\" ip saddr $LAN_NET jump $CHAIN_NAME" "$TEST_DIR/rules"
    grep -qF "iifname \"$LAN_IF\" ip saddr $LAN_NET meta l4proto { tcp, udp } th dport 53 redirect to :$TPROXY_DNS_PORT" "$TEST_DIR/rules"
    grep -qF 'type nat hook prerouting priority dstnat + 10;' "$TEST_DIR/rules"
    grep -qF 'ct status dnat return' "$TEST_DIR/rules"
)

test_traffic_block_transactions() (
    # shellcheck source=../scripts/monitor-traffic-limit.sh
    source "$ROOT_DIR/scripts/monitor-traffic-limit.sh"
    mock_nft
    IFACE=wan1
    block_interface
    grep -qF 'type filter hook forward priority filter - 10;' "$TEST_DIR/rules"
    grep -qF 'iifname @blocked_ifaces drop' "$TEST_DIR/rules"
    grep -qF 'oifname @blocked_ifaces drop' "$TEST_DIR/rules"
    grep -qF 'add element inet faure_traffic blocked_ifaces { "wan1" }' "$TEST_DIR/rules"
    assert_status 1 grep -qE '(delete|flush) (table|set)' "$TEST_DIR/rules"
    unblock_interface >/dev/null
    grep -qF 'delete element inet faure_traffic blocked_ifaces { "wan1" }' "$TEST_DIR/rules"
    NFT_STATUS=1
    assert_status 1 block_interface
    assert_status 1 unblock_interface
    IFACE='invalid"name'
    assert_status 1 block_interface
    assert_calls "nft -f -" 4
)

test_traffic_limit_bounds_and_overflow() (
    # shellcheck source=../scripts/monitor-traffic-limit.sh
    source "$ROOT_DIR/scripts/monitor-traffic-limit.sh"
    LIMIT_GB=100 WARNING_PERCENT=80
    calculate_traffic_limits
    assert_equal 107374182400 "$LIMIT_BYTES"
    assert_equal 85899345920 "$WARNING_BYTES"
    LIMIT_GB=8589934591 WARNING_PERCENT=100
    calculate_traffic_limits
    assert_equal 9223372035781033984 "$LIMIT_BYTES"
    assert_equal "$LIMIT_BYTES" "$WARNING_BYTES"
    local value
    for value in 08 8589934592 999999999999999999999 -1; do
        LIMIT_GB="$value"
        assert_status 1 calculate_traffic_limits
    done
    LIMIT_GB=100
    for value in 08 101 -1 invalid; do
        WARNING_PERCENT="$value"
        assert_status 1 calculate_traffic_limits
    done
    LIMIT_GB=0 WARNING_PERCENT=0
    calculate_traffic_limits
    assert_equal 0 "$LIMIT_BYTES"
    assert_equal 0 "$WARNING_BYTES"
)

test_traffic_counter_read_failure() (
    # shellcheck source=../scripts/monitor-traffic-limit.sh
    source "$ROOT_DIR/scripts/monitor-traffic-limit.sh"
    IFACE=wan1
    cat() {
        case "$1" in
            */rx_bytes)
                [ "${MISSING_COUNTER:-}" != rx ] || return 1
                printf '100\n'
                ;;
            */tx_bytes)
                [ "${MISSING_COUNTER:-}" != tx ] || return 1
                printf '200\n'
                ;;
            *) command cat "$@" ;;
        esac
    }
    assert_equal 300 "$(get_bytes)"
    MISSING_COUNTER=rx
    assert_status 1 get_bytes
    MISSING_COUNTER=tx
    assert_status 1 get_bytes
)

mock_listeners() {
    ss() {
        printf 'ss %s\n' "$*" >>"$TEST_DIR/calls"
        [ "${SS_STATUS:-0}" -eq 0 ] || return 1
        [ "$*" != "${MISSING_SOCKET:-}" ] || return 0
        printf '%s\n' 'LISTEN 0 128 0.0.0.0:8848 0.0.0.0:*'
    }
}

test_tproxy_setup_prerequisites() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    mock_nft
    mock_listeners
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "rule del "*) return 1 ;;
            "rule add "*) return "${ROUTE_STATUS:-0}" ;;
        esac
    }
    TPROXY_WAIT_TIMEOUT=0
    MISSING_SOCKET="-H -lnu sport = :$TPROXY_PORT"
    assert_status 1 configure_tproxy
    assert_calls "nft " 0
    assert_calls "ip " 0
    MISSING_SOCKET="" NFT_CHECK_STATUS=1
    assert_status 1 configure_tproxy
    assert_calls "nft --check -f -" 1
    assert_calls "nft -f -" 0
    assert_calls "ip " 0
    NFT_CHECK_STATUS=0 ROUTE_STATUS=1
    assert_status 1 configure_tproxy
    assert_calls "nft -f -" 0
    ROUTE_STATUS=0
    assert_status 0 configure_tproxy
    assert_calls "nft -f -" 1
    assert_calls "route flush" 0
    cmp "$TEST_DIR/check-rules" "$TEST_DIR/rules"
    NFT_STATUS=1
    assert_status 1 configure_tproxy
)

test_all_listener_protocols() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    mock_listeners
    TPROXY_WAIT_TIMEOUT=0
    assert_status 0 check_listeners
    local proto port
    for proto in t u; do
        for port in "$TPROXY_PORT" "$TPROXY_DNS_PORT"; do
            MISSING_SOCKET="-H -ln$proto sport = :$port"
            assert_status 1 check_listeners
        done
    done
)

test_listener_query_failure() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    mock_listeners
    SS_STATUS=1
    assert_status 1 check_listeners
)

test_listener_deadline() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    mock_listeners
    MISSING_SOCKET="-H -lnu sport = :$TPROXY_PORT"
    TPROXY_WAIT_TIMEOUT=3 TPROXY_WAIT_INTERVAL=10
    sleep() {
        printf 'sleep %s\n' "$*" >>"$TEST_DIR/calls"
        SECONDS=$((SECONDS + $1))
    }
    SECONDS=0
    assert_status 1 check_listeners
    assert_calls "sleep 3" 1
    assert_calls "sleep 10" 0
)

test_tproxy_config_validation() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    assert_status 0 validate_tproxy_config
    local value
    for value in 1 65535; do
        TPROXY_PORT="$value"
        assert_status 0 validate_tproxy_config
    done
    for value in 0 65536 08 -1 abc 999999999999999999999; do
        TPROXY_PORT="$value"
        assert_status 1 validate_tproxy_config
    done
    TPROXY_PORT=8848 TPROXY_WAIT_INTERVAL=0
    assert_status 1 validate_tproxy_config
    TPROXY_WAIT_INTERVAL=2 TPROXY_WAIT_TIMEOUT=invalid
    assert_status 1 validate_tproxy_config
    TPROXY_WAIT_TIMEOUT=0
    assert_status 0 validate_tproxy_config
    TPROXY_DNS_PORT=65536
    assert_status 1 validate_tproxy_config
    TPROXY_DNS_PORT=53 LAN_IF=""
    assert_status 1 validate_tproxy_config
    LAN_IF=wan0
    for value in 'bad;chain' prerouting dstnat bypass_ipv4 ''; do
        CHAIN_NAME="$value"
        assert_status 1 validate_tproxy_config
    done
)

test_monitor_address_changes() (
    # shellcheck source=../scripts/monitor-uplink.sh
    source "$ROOT_DIR/scripts/monitor-uplink.sh"
    get_ip() { printf '%s' "$ADDRESS"; }
    get_gateway() { printf '%s' "${GATEWAY:-192.0.2.1}"; }
    ip() {
        case "$*" in
            "-4 route show table 100 default") printf '%s' "$ROUTE" ;;
            "route get "*) return "${GATEWAY_STATUS:-0}" ;;
            *) return 99 ;;
        esac
    }
    ADDRESS=192.0.2.2
    ROUTE="default via 192.0.2.1 dev wan0 src 192.0.2.2"
    assert_status 1 uplink_needs_restore wan0 100
    ADDRESS=192.0.2.3
    assert_status 0 uplink_needs_restore wan0 100
    ROUTE=""
    assert_status 0 uplink_needs_restore wan0 100
    ADDRESS=""
    assert_status 1 uplink_needs_restore wan0 100
    ADDRESS=192.0.2.2
    ROUTE="default via 192.0.2.1 dev wan0 src 192.0.2.2"
    GATEWAY_STATUS=1
    assert_status 0 uplink_needs_restore wan0 100
    GATEWAY_STATUS=0 GATEWAY=192.0.2.254
    assert_status 0 uplink_needs_restore wan0 100
)

mock_systemd() {
    mock_nft
    systemctl() {
        printf 'systemctl %s\n' "$*" >>"$TEST_DIR/calls"
        case "$1" in
            is-active) return "${ACTIVE_STATUS:-1}" ;;
            is-enabled)
                printf '%s\n' "${ENABLED_STATE:-enabled}"
                [ "${ENABLED_STATE:-enabled}" = enabled ]
                ;;
            start) return "${START_STATUS:-0}" ;;
            restart) return "${RESTART_STATUS:-0}" ;;
            *) return 99 ;;
        esac
    }
}

test_monitor_missing_firewall_tables() (
    # shellcheck source=../scripts/monitor-uplink.sh
    source "$ROOT_DIR/scripts/monitor-uplink.sh"
    mock_nft
    get_ip() { return 0; }
    ip() {
        [ "${IP_QUERY_STATUS:-0}" -eq 0 ] || return 1
        printf '%s\n' "${MAIN_ROUTE-default via 192.0.2.1 dev wan0}"
    }
    assert_status 1 routing_needs_restore 0
    NFT_TABLES='table ip faure_tproxy'
    assert_status 0 routing_needs_restore 0
    NFT_QUERY_STATUS=1
    assert_status 2 routing_needs_restore 0
    NFT_QUERY_STATUS=0 NFT_TABLES='table inet faure_multipath' MAIN_ROUTE=""
    assert_status 0 routing_needs_restore 0
    IP_QUERY_STATUS=1
    assert_status 2 routing_needs_restore 0
)

test_active_tproxy_missing_table_recovery() (
    # shellcheck source=../scripts/monitor-uplink.sh
    source "$ROOT_DIR/scripts/monitor-uplink.sh"
    mock_systemd
    ACTIVE_STATUS=0
    assert_status 0 ensure_tproxy_started
    assert_calls "systemctl restart " 0
    NFT_TABLES='table inet faure_multipath'
    assert_status 0 ensure_tproxy_started
    assert_calls "systemctl restart tproxy-routing.service" 1
    RESTART_STATUS=1
    assert_status 1 ensure_tproxy_started
    NFT_QUERY_STATUS=1
    assert_status 1 ensure_tproxy_started
    assert_calls "systemctl restart tproxy-routing.service" 2
    NFT_QUERY_STATUS=0 ENABLED_STATE=disabled
    assert_status 0 ensure_tproxy_started
    assert_calls "systemctl restart tproxy-routing.service" 2
    assert_calls "systemctl start " 0
)

test_tproxy_retry() (
    # shellcheck source=../scripts/monitor-uplink.sh
    source "$ROOT_DIR/scripts/monitor-uplink.sh"
    mock_systemd
    START_STATUS=1
    assert_status 1 ensure_tproxy_started
    START_STATUS=0
    assert_status 0 ensure_tproxy_started
    assert_calls "systemctl start tproxy-routing.service" 2
    assert_calls "systemctl restart " 0
)

test_tproxy_disabled_or_active() (
    # shellcheck source=../scripts/monitor-uplink.sh
    source "$ROOT_DIR/scripts/monitor-uplink.sh"
    mock_systemd
    local state
    for state in disabled masked masked-runtime; do
        ENABLED_STATE="$state"
        assert_status 0 ensure_tproxy_started
    done
    ACTIVE_STATUS=0
    assert_status 0 ensure_tproxy_started
    assert_calls "systemctl start " 0
    ACTIVE_STATUS=1 ENABLED_STATE=unknown
    assert_status 1 ensure_tproxy_started
)

test_routing_restart_failures() (
    # shellcheck source=../scripts/monitor-uplink.sh
    source "$ROOT_DIR/scripts/monitor-uplink.sh"
    mock_systemd
    RESTART_STATUS=1
    assert_status 1 trigger_restart test
    assert_calls "systemctl start " 0
    RESTART_STATUS=0
    assert_status 0 trigger_restart test
    assert_calls "systemctl restart multipath-routing.service" 2
    assert_calls "systemctl start tproxy-routing.service" 1
)

test_systemd_path_escaping() (
    # shellcheck source=../install.sh
    source "$ROOT_DIR/install.sh"
    local unit="$ROOT_DIR/systemd/multipath-routing.service"
    assert_equal 'ExecStart="/srv/faure with spaces/scripts/setup-multipath.sh"' \
        "$(render_systemd_unit '/srv/faure with spaces' "$unit" | grep '^ExecStart=')"
    assert_equal 'ExecStart="/srv/quote\"back\\percent%%dollar$and&pipe|/scripts/setup-multipath.sh"' \
        "$(render_systemd_unit '/srv/quote"back\percent%dollar$and&pipe|' "$unit" | grep '^ExecStart=')"
    assert_equal 'ExecStart="/srv/faure with spaces/scripts/setup-tproxy.sh"' \
        "$(render_systemd_unit '/srv/faure with spaces' "$ROOT_DIR/systemd/tproxy-routing.service" | grep '^ExecStart=')"
    assert_equal 'ExecStart="/srv/faure with spaces/scripts/monitor-uplink.sh"' \
        "$(render_systemd_unit '/srv/faure with spaces' "$ROOT_DIR/systemd/monitor-uplink.service" | grep '^ExecStart=')"
)

test_delete_managed_default_routes() (
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "-o -4 route show default")
                printf '%s\n' \
                    'default scope global nexthop via 192.0.2.1 dev wan0 weight 1 nexthop via 198.51.100.1 dev wan1 weight 2' \
                    'default via 192.0.2.1 dev wan0 proto static metric 100' \
                    'default via 203.0.113.1 dev eth9 proto dhcp metric 50'
                ;;
            "-4 route del "*) return 0 ;;
            *) return 99 ;;
        esac
    }
    delete_managed_default_routes wan0 wan1
    assert_calls "ip -4 route del default" 2
    assert_calls "ip -4 route del default dev wan0 metric 100" 1
    assert_calls "eth9" 0
)

test_disable_tproxy() (
    # shellcheck source=../scripts/disable-tproxy.sh
    source "$ROOT_DIR/scripts/disable-tproxy.sh"
    mock_nft
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        [[ $* == "route flush table "* ]]
    }
    disable_tproxy >/dev/null
    assert_equal $'table ip faure_tproxy\ndelete table ip faure_tproxy' "$(cat "$TEST_DIR/rules")"
    assert_calls "nft -f -" 1
    assert_calls "ip rule del priority $PRIO_TPROXY" 1
    assert_calls "ip rule del lookup $TPROXY_TABLE" 1
    assert_calls "ip route flush table $TPROXY_TABLE" 1
)

test_disable_multipath_with_netplan() (
    # shellcheck source=../scripts/disable-multipath.sh
    source "$ROOT_DIR/scripts/disable-multipath.sh"
    local netplan_dir="$TEST_DIR/netplan"
    mkdir -p "$netplan_dir"
    : >"$netplan_dir/90-multipath.yaml"
    NETPLAN_DIR="$netplan_dir"
    UPLINK_STATE_FILE="$TEST_DIR/uplink_status"
    printf 'BOTH\n' >"$UPLINK_STATE_FILE"

    mock_nft
    netplan() {
        printf 'netplan %s\n' "$*" >>"$TEST_DIR/calls"
        NETPLAN_APPLIED=1
        return 0
    }
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "-4 -o addr show dev wan0") printf '%s\n' '2: wan0 inet 192.0.2.2/24 scope global wan0' ;;
            "-4 -o addr show dev wan1") printf '%s\n' '3: wan1 inet 198.51.100.2/24 scope global wan1' ;;
            "-4 route show default dev wan0") printf '%s\n' 'default via 192.0.2.1 dev wan0' ;;
            "-4 route show default dev wan1") printf '%s\n' 'default via 198.51.100.1 dev wan1' ;;
            "-o -4 route show default")
                printf '%s\n' 'default scope global nexthop via 192.0.2.1 dev wan0 weight 1 nexthop via 198.51.100.1 dev wan1 weight 1'
                ;;
            "-4 route show default")
                [ "${NETPLAN_APPLIED:-0}" -eq 1 ] && printf '%s\n' 'default via 192.0.2.1 dev wan0 proto static metric 100'
                ;;
            "rule del "*) return 1 ;;
            "-4 route get "*) return 0 ;;
            *) return 0 ;;
        esac
    }

    disable_multipath 1 >/dev/null
    assert_calls "nft -f -" 1
    assert_equal $'table inet faure_multipath\ndelete table inet faure_multipath' "$(cat "$TEST_DIR/rules")"
    assert_calls "ip route flush table $TABLE1" 1
    assert_calls "ip route flush table $TABLE2" 1
    assert_calls "netplan apply" 1
    assert_calls "ip -4 route replace default" 0
    [ ! -e "$UPLINK_STATE_FILE" ]
    rm -rf "$netplan_dir"
)

test_restore_default_routes_large_listing() (
    # shellcheck source=../scripts/disable-multipath.sh
    source "$ROOT_DIR/scripts/disable-multipath.sh"
    has_netplan_config() { return 0; }
    netplan() { return 0; }
    delete_managed_default_routes() { :; }
    cleanup_gateway_host_route() { :; }
    has_managed_non_os_default() { return "${MANAGED_DEFAULT_STATUS:-1}"; }
    install_fallback_default_route() {
        printf 'fallback %s\n' "$*" >>"$TEST_DIR/calls"
    }
    ip() {
        [ "$*" = "-4 route show default" ] || return 99
        # Exceed the pipe buffer so an early-exiting reader cannot hide SIGPIPE.
        awk 'BEGIN {
            for (i = 1; i <= 50000; i++)
                printf "default via 203.0.113.1 dev eth9 proto static metric %d\n", i
        }'
    }

    assert_status 0 restore_default_routes 1 192.0.2.2 192.0.2.1 "" "" wan0
    assert_calls "fallback " 0
    assert_status 0 restore_default_routes 0 192.0.2.2 192.0.2.1 "" "" wan0
    assert_calls "fallback " 0
    MANAGED_DEFAULT_STATUS=0
    assert_status 0 restore_default_routes 0 "" "" "" "" wan0
)

test_disable_multipath_fallback_and_single_nic() (
    # shellcheck source=../scripts/disable-multipath.sh
    source "$ROOT_DIR/scripts/disable-multipath.sh"
    UPLINK_STATE_FILE="$TEST_DIR/uplink_status"

    mock_nft
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "-4 -o addr show dev wan0") [ -n "${IP1_ADDR:-}" ] && printf '2: wan0 inet %s/24 scope global wan0\n' "$IP1_ADDR" || return 0 ;;
            "-4 -o addr show dev wan1") [ -n "${IP2_ADDR:-}" ] && printf '3: wan1 inet %s/24 scope global wan1\n' "$IP2_ADDR" || return 0 ;;
            "-4 route show default dev wan0") [ -n "${GW1_MAIN:-}" ] && printf 'default via %s dev wan0\n' "$GW1_MAIN" || return 0 ;;
            "-4 route show default dev wan1") return 0 ;;
            "-4 route show table $TABLE1 default dev wan0") [ -n "${GW1_TBL:-}" ] && printf 'default via %s dev wan0\n' "$GW1_TBL" || return 0 ;;
            "-4 route show table $TABLE2 default dev wan1") [ -n "${GW2_TBL:-}" ] && printf 'default via %s dev wan1\n' "$GW2_TBL" || return 0 ;;
            "route get "* | "-4 route get "*) return 0 ;;
            "-o -4 route show default") [ -n "${MAIN_DEFAULTS:-}" ] && printf '%s\n' "$MAIN_DEFAULTS" || return 0 ;;
            "-4 route show default") [ -n "${MAIN_DEFAULTS:-}" ] && printf '%s\n' "$MAIN_DEFAULTS" || return 0 ;;
            "rule del "*) return 1 ;;
            *) return 0 ;;
        esac
    }

    # Dual-WAN with non-.1 DHCP gateway in TABLE2 and --no-netplan.
    IP1_ADDR="192.0.2.2" IP2_ADDR="192.168.42.50"
    GW1_MAIN="192.0.2.1" GW2_TBL="192.168.42.129"
    MAIN_DEFAULTS="default scope global nexthop via 192.0.2.1 dev wan0 weight 1 nexthop via 192.168.42.129 dev wan1 weight 1"
    disable_multipath 0 >/dev/null
    assert_calls "ip -4 route replace default via 192.0.2.1 dev wan0 src 192.0.2.2 metric 100" 1
    assert_calls "ip -4 route replace default via 192.168.42.129 dev wan1 src 192.168.42.50 metric 200" 1

    # One-NIC mode: never installs a wan1 route.
    : >"$TEST_DIR/calls"
    IF2=""
    MAIN_DEFAULTS="default via 192.0.2.1 dev wan0 src 192.0.2.2"
    disable_multipath 0 >/dev/null
    assert_calls "ip -4 route replace default via 192.0.2.1 dev wan0 src 192.0.2.2 metric 100" 1
    assert_calls "dev wan1" 0

    # Existing OS-managed default route without multipath: left untouched.
    : >"$TEST_DIR/calls"
    MAIN_DEFAULTS="default via 192.0.2.1 dev wan0 proto static metric 100"
    disable_multipath 0 >/dev/null
    assert_calls "ip -4 route del default" 0
    assert_calls "ip -4 route replace default" 0

    # Cleanup succeeds, but an unavailable default route must not report success.
    : >"$TEST_DIR/calls"
    IP1_ADDR="" IP2_ADDR="" GW1_MAIN="" GW2_TBL="" MAIN_DEFAULTS=""
    assert_status 1 disable_multipath 0
)

test_disable_network_services() (
    # shellcheck source=../scripts/disable-network.sh
    source "$ROOT_DIR/scripts/disable-network.sh"
    systemctl() {
        printf 'systemctl %s\n' "$*" >>"$TEST_DIR/calls"
        case "$1" in
            show-environment) return 0 ;;
            is-active)
                case "$2" in
                    monitor-uplink.timer | multipath-routing.service) printf 'active\n' ;;
                    tproxy-routing.service)
                        printf 'activating\n'
                        return 3
                        ;;
                    *)
                        printf 'inactive\n'
                        return 3
                        ;;
                esac
                ;;
            is-enabled)
                case "${3:-$2}" in
                    monitor-uplink.timer | tproxy-routing.service | multipath-routing.service) return 0 ;;
                    *) return 1 ;;
                esac
                ;;
            stop | disable) return 0 ;;
            *) return 99 ;;
        esac
    }
    stop_faure_services 1 >/dev/null
    assert_calls "systemctl stop monitor-uplink.timer" 1
    assert_calls "systemctl stop monitor-uplink.service" 0
    assert_calls "systemctl stop tproxy-routing.service" 1
    assert_calls "systemctl stop multipath-routing.service" 1
    assert_calls "systemctl disable monitor-uplink.timer" 1
    assert_calls "systemctl disable tproxy-routing.service" 1
    assert_calls "systemctl disable multipath-routing.service" 1
    assert_calls "systemctl disable monitor-uplink.service" 0
    # Timer must be stopped before routing services.
    local timer_line multipath_line
    timer_line=$(grep -n 'systemctl stop monitor-uplink.timer' "$TEST_DIR/calls" | cut -d: -f1)
    multipath_line=$(grep -n 'systemctl stop multipath-routing.service' "$TEST_DIR/calls" | cut -d: -f1)
    [ "$timer_line" -lt "$multipath_line" ]

    # --keep-enabled stops units without disabling them.
    : >"$TEST_DIR/calls"
    stop_faure_services 0 >/dev/null
    assert_calls "systemctl stop " 3
    assert_calls "systemctl disable " 0
)

test_nft_verification_query_failure() (
    # shellcheck source=../scripts/verify-network.sh
    source "$ROOT_DIR/scripts/verify-network.sh"
    nft() { return 1; }
    assert_status 1 check_nftables
    assert_equal 1 "$FAIL_COUNT"
)

test_policy_verification_checks_selectors() (
    # shellcheck source=../scripts/verify-network.sh
    source "$ROOT_DIR/scripts/verify-network.sh"
    RULES='90: from all fwmark 0x100 lookup 100'
    check_rule 90 100 'from all fwmark 0x100' "WAN rule" >/dev/null
    assert_equal 0 "$FAIL_COUNT"
    RULES='90: from all fwmark 0x200 lookup 100'
    check_rule 90 100 'from all fwmark 0x100' "WAN rule" >/dev/null
    assert_equal 1 "$FAIL_COUNT"
    RULES='90: from all fwmark 0x100 lookup 999'
    check_rule 90 100 'from all fwmark 0x100' "WAN rule" >/dev/null
    assert_equal 2 "$FAIL_COUNT"
    RULES='100: from 192.0.2.9 lookup 100'
    check_rule 100 100 'from 192\.0\.2\.2(/32)?' "Source rule" >/dev/null
    assert_equal 3 "$FAIL_COUNT"
    RULES='90: from all fwmark 0x100/0xff lookup 100'
    check_mark_rule 90 0x100 100 >/dev/null
    assert_equal 4 "$FAIL_COUNT"
)

test_table_verification_checks_current_uplink() (
    # shellcheck source=../scripts/verify-network.sh
    source "$ROOT_DIR/scripts/verify-network.sh"
    get_ip() { printf '192.0.2.2\n'; }
    get_gateway() { printf '192.0.2.1\n'; }
    ip() {
        case "$*" in
            "-4 route show table 100 default") printf '%s\n' "$ROUTE" ;;
            "route get "*) return 0 ;;
            *) return 99 ;;
        esac
    }
    ROUTE='default via 192.0.2.1 dev wan0 src 192.0.2.2'
    check_table_default 100 wan0 >/dev/null
    assert_equal 0 "$FAIL_COUNT"
    ROUTE='default via 192.0.2.1 dev wan1 src 192.0.2.2'
    check_table_default 100 wan0 >/dev/null
    assert_equal 1 "$FAIL_COUNT"
)

tests=(
    test_config_precedence
    test_single_uplink
    test_empty_getters
    test_gateway_prefers_updated_routes
    test_subnet_ignores_host_routes
    test_probe_preserves_existing_routes
    test_probe_existing_route_icmp
    test_probe_icmp_cleanup
    test_probe_tcp_cleanup
    test_probe_failure_cleanup
    test_probe_without_gateway
    test_probe_cleanup_failure
    test_probe_termination_cleanup
    test_multipath_nft_generation
    test_multipath_single_and_inactive_uplink
    test_default_route_rejects_invalid_mode_settings
    test_default_route_modes_and_single_uplink
    test_nft_config_validation
    test_routing_config_validation
    test_cleanup_rejects_unsafe_config
    test_invalid_ttl_rejected_before_rendering
    test_nft_errors_preserve_routing
    test_tproxy_rules_scoped
    test_traffic_block_transactions
    test_traffic_limit_bounds_and_overflow
    test_traffic_counter_read_failure
    test_tproxy_setup_prerequisites
    test_all_listener_protocols
    test_listener_query_failure
    test_listener_deadline
    test_tproxy_config_validation
    test_monitor_address_changes
    test_monitor_missing_firewall_tables
    test_active_tproxy_missing_table_recovery
    test_tproxy_retry
    test_tproxy_disabled_or_active
    test_routing_restart_failures
    test_systemd_path_escaping
    test_delete_managed_default_routes
    test_disable_tproxy
    test_disable_multipath_with_netplan
    test_restore_default_routes_large_listing
    test_disable_multipath_fallback_and_single_nic
    test_disable_network_services
    test_nft_verification_query_failure
    test_policy_verification_checks_selectors
    test_table_verification_checks_current_uplink
)

for test in "${tests[@]}"; do
    : >"$FAURE_CONFIG"
    : >"$TEST_DIR/calls"
    : >"$TEST_DIR/rules"
    "$test"
    printf '[PASS] %s\n' "$test"
done
printf 'Passed %s regression tests (mock commands only).\n' "${#tests[@]}"
