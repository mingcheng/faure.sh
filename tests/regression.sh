#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: regression.sh
# Author: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-05 23:00:00
#
# Only source guarded scripts and exercise functions with command mocks.
# Never invoke the installer, setup or monitor entrypoints here.
# shellcheck disable=SC2317

set -o errexit -o nounset -o pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR/netplan"; rm -f "$TEST_DIR/config" "$TEST_DIR/calls" "$TEST_DIR/output" "$TEST_DIR/rules" "$TEST_DIR/rules-next" "$TEST_DIR/uplink_status"; rmdir "$TEST_DIR"' EXIT
export FAURE_CONFIG="$TEST_DIR/config"
export IF1=wan0 IF2=wan1 LAN_IF=wan0
export TPROXY_PORT=8848 TPROXY_DNS_PORT=53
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

mock_firewall() {
    iptables() {
        printf 'iptables %s\n' "$*" >>"$TEST_DIR/calls"
        case "$3" in
            -S)
                [ "${LIST_STATUS:-0}" -eq 0 ] || return 1
                printf '%s\n' "-P $4 ACCEPT"
                cat "$TEST_DIR/rules"
                if [ "${INSERT_AFTER_LIST:-0}" -eq 1 ]; then
                    {
                        printf '%s\n' '-A PREROUTING -j DOCKER'
                        cat "$TEST_DIR/rules"
                    } >"$TEST_DIR/rules-next"
                    mv "$TEST_DIR/rules-next" "$TEST_DIR/rules"
                fi
                ;;
            -D)
                [ "${DELETE_STATUS:-0}" -eq 0 ] || return 1
                local comment="" arg previous="" quoted line found=0
                for arg in "$@"; do
                    if [ "$previous" = --comment ]; then
                        comment=$arg
                        break
                    fi
                    previous=$arg
                done
                [ -n "$comment" ] || return 1
                printf 'comment=<%s>\n' "$comment" >>"$TEST_DIR/calls"
                quoted=${comment//\\/\\\\}
                quoted=${quoted//\"/\\\"}
                while IFS= read -r line; do
                    if [ "$found" -eq 0 ] && [[ $line == *"--comment \"$quoted\" "* || $line == *"--comment $comment "* ]]; then
                        found=1
                    else
                        printf '%s\n' "$line"
                    fi
                done <"$TEST_DIR/rules" >"$TEST_DIR/rules-next"
                mv "$TEST_DIR/rules-next" "$TEST_DIR/rules"
                [ "$found" -eq 1 ]
                ;;
            -F | -X) return 0 ;;
            *) return 99 ;;
        esac
    }
}

test_delete_quoted_rules() (
    mock_firewall
    printf '%s\n' \
        '-A PREROUTING -m comment --comment "keep spaces and \"quotes\"" -j ACCEPT' \
        '-A PREROUTING -m comment --comment "remove this rule" -j REDIRECT' \
        '-A PREROUTING -m comment --comment "remove \"quotes\" \\path $HOME; *" -j REDIRECT' \
        '-A PREROUTING -m comment --comment remove -j REDIRECT' >"$TEST_DIR/rules"
    delete_rules iptables nat PREROUTING '--comment "?remove'
    assert_equal '-A PREROUTING -m comment --comment "keep spaces and \"quotes\"" -j ACCEPT' "$(cat "$TEST_DIR/rules")"
    assert_calls 'comment=<remove this rule>' 1
    assert_calls 'comment=<remove "quotes" \path $HOME; *>' 1
    assert_calls 'comment=<remove>' 1
)

test_delete_preserves_concurrent_inserts() (
    mock_firewall
    INSERT_AFTER_LIST=1
    printf '%s\n' '-A PREROUTING -m comment --comment remove -j REDIRECT' >"$TEST_DIR/rules"
    delete_rules iptables nat PREROUTING '--comment remove( |$)'
    assert_equal '-A PREROUTING -j DOCKER' "$(cat "$TEST_DIR/rules")"
)

test_dns_cleanup_idempotent() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    mock_firewall
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        [[ $* == "route flush table "* ]]
    }
    printf '%s\n' \
        '-A PREROUTING -j DOCKER' \
        '-A PREROUTING -i old0 -m comment --comment "faure-tproxy-dns" -j REDIRECT' \
        '-A PREROUTING -i old1 -m comment --comment faure-tproxy-dns -j REDIRECT' \
        '-A PREROUTING -m comment --comment "faure-tproxy-dns-other" -j ACCEPT' >"$TEST_DIR/rules"
    cleanup_firewall >/dev/null
    cleanup_firewall >/dev/null
    assert_equal $'-A PREROUTING -j DOCKER\n-A PREROUTING -m comment --comment "faure-tproxy-dns-other" -j ACCEPT' "$(cat "$TEST_DIR/rules")"
    assert_calls 'comment=<faure-tproxy-dns>' 2
    assert_calls "ip rule del priority $PRIO_TPROXY" 2
)

test_firewall_errors() (
    mock_firewall
    LIST_STATUS=1
    assert_status 1 delete_rules iptables nat PREROUTING REDIRECT
    LIST_STATUS=0 DELETE_STATUS=1
    printf '%s\n' '-A PREROUTING -m comment --comment remove -j REDIRECT' >"$TEST_DIR/rules"
    assert_status 1 delete_rules iptables nat PREROUTING REDIRECT
    DELETE_STATUS=0
    printf '%s\n' '-A PREROUTING -m comment --comment "unterminated -j REDIRECT' >"$TEST_DIR/rules"
    assert_status 1 delete_rules iptables nat PREROUTING REDIRECT
)

test_optional_ipv6_cleanup() (
    mock_firewall
    ip6tables() { return 1; }
    assert_status 0 clear_ttl_bypass wan0
    assert_status 0 clear_ttl_bypass --all
)

test_tproxy_chain_bypasses_dns() (
    # shellcheck source=../scripts/setup-tproxy.sh
    source "$ROOT_DIR/scripts/setup-tproxy.sh"
    iptables() {
        printf 'iptables %s\n' "$*" >>"$TEST_DIR/calls"
    }
    setup_tproxy_chain >/dev/null
    assert_calls "iptables -t mangle -A $CHAIN_NAME -p udp --dport 53 -j RETURN" 1
    assert_calls "iptables -t mangle -A $CHAIN_NAME -p tcp --dport 53 -j RETURN" 1
    assert_calls "iptables -t mangle -A $CHAIN_NAME -p tcp -j TPROXY --tproxy-mark $TPROXY_MARK --on-port $TPROXY_PORT" 1
    assert_calls "iptables -t mangle -A $CHAIN_NAME -p udp -j TPROXY --tproxy-mark $TPROXY_MARK --on-port $TPROXY_PORT" 1
)

mock_listeners() {
    ss() {
        printf 'ss %s\n' "$*" >>"$TEST_DIR/calls"
        [ "${SS_STATUS:-0}" -eq 0 ] || return 1
        [ "$*" != "${MISSING_SOCKET:-}" ] || return 0
        printf '%s\n' 'LISTEN 0 128 0.0.0.0:8848 0.0.0.0:*'
    }
}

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
    assert_status 1 needs_restore wan0 100
    ADDRESS=192.0.2.3
    assert_status 0 needs_restore wan0 100
    ROUTE=""
    assert_status 0 needs_restore wan0 100
    ADDRESS=""
    assert_status 1 needs_restore wan0 100
    ADDRESS=192.0.2.2
    ROUTE="default via 192.0.2.1 dev wan0 src 192.0.2.2"
    GATEWAY_STATUS=1
    assert_status 0 needs_restore wan0 100
    GATEWAY_STATUS=0 GATEWAY=192.0.2.254
    assert_status 0 needs_restore wan0 100
)

mock_systemd() {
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
    mock_firewall
    ip() {
        printf 'ip %s\n' "$*" >>"$TEST_DIR/calls"
        [[ $* == "route flush table "* ]]
    }
    printf '%s\n' \
        '-A PREROUTING -j DOCKER' \
        '-A PREROUTING -i wan0 -m comment --comment "faure-tproxy-dns" -j REDIRECT' >"$TEST_DIR/rules"
    disable_tproxy >/dev/null
    assert_equal '-A PREROUTING -j DOCKER' "$(cat "$TEST_DIR/rules")"
    assert_calls "iptables -t mangle -F $CHAIN_NAME" 1
    assert_calls "iptables -t mangle -X $CHAIN_NAME" 1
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

    iptables() {
        printf 'iptables %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "-t mangle -S PREROUTING")
                printf '%s\n' '-P PREROUTING ACCEPT' '-A PREROUTING -j MULTIPATH_MARK'
                ;;
            "-t nat -S POSTROUTING")
                printf '%s\n' '-P POSTROUTING ACCEPT' \
                    '-A POSTROUTING -s 172.17.0.0/16 ! -o docker0 -j MASQUERADE' \
                    '-A POSTROUTING -o wan0 -m comment --comment faure-multipath-masq -j MASQUERADE'
                ;;
            "-t mangle -S POSTROUTING")
                printf '%s\n' '-P POSTROUTING ACCEPT' \
                    '-A POSTROUTING -o wan0 -j TTL --ttl-set 65'
                ;;
            "-t mangle -D OUTPUT "* | "-t nat -D POSTROUTING -o wan0 -j MASQUERADE" | "-t nat -D POSTROUTING -o wan1 -j MASQUERADE")
                return 1
                ;;
            *) return 0 ;;
        esac
    }
    ip6tables() {
        printf 'ip6tables %s\n' "$*" >>"$TEST_DIR/calls"
        case "$*" in
            "-t mangle -S POSTROUTING")
                printf '%s\n' '-P POSTROUTING ACCEPT' \
                    '-A POSTROUTING -o wan0 -j HL --hl-set 65'
                ;;
            *) return 0 ;;
        esac
    }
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
    assert_calls "iptables -t mangle -D PREROUTING -j MULTIPATH_MARK" 1
    assert_calls "iptables -t mangle -F MULTIPATH_MARK" 1
    assert_calls "iptables -t mangle -X MULTIPATH_MARK" 1
    assert_calls "iptables -t nat -D POSTROUTING -o wan0 -m comment --comment faure-multipath-masq -j MASQUERADE" 1
    assert_calls "docker0" 0
    assert_calls "iptables -t mangle -D POSTROUTING -o wan0 -j TTL --ttl-set 65" 1
    assert_calls "ip6tables -t mangle -D POSTROUTING -o wan0 -j HL --hl-set 65" 1
    assert_calls "ip route flush table $TABLE1" 1
    assert_calls "ip route flush table $TABLE2" 1
    assert_calls "netplan apply" 1
    assert_calls "ip -4 route replace default" 0
    [ ! -e "$UPLINK_STATE_FILE" ]
    rm -rf "$netplan_dir"
)

test_disable_multipath_fallback_and_single_nic() (
    # shellcheck source=../scripts/disable-multipath.sh
    source "$ROOT_DIR/scripts/disable-multipath.sh"
    UPLINK_STATE_FILE="$TEST_DIR/uplink_status"

    iptables() {
        case "$3" in
            -S) printf '%s\n' "-P $4 ACCEPT" ;;
            -D) return 1 ;;
            *) return 0 ;;
        esac
    }
    ip6tables() {
        case "$3" in
            -S) printf '%s\n' "-P $4 ACCEPT" ;;
            *) return 0 ;;
        esac
    }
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

    # No IPs/gateways at all: still succeeds without error.
    : >"$TEST_DIR/calls"
    IP1_ADDR="" IP2_ADDR="" GW1_MAIN="" GW2_TBL="" MAIN_DEFAULTS=""
    assert_status 0 disable_multipath 0
)

test_disable_network_services_and_blocks() (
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

    # Traffic-limit FORWARD DROP cleanup (IPv4 + IPv6, respecting one-NIC mode).
    : >"$TEST_DIR/calls"
    iptables() {
        printf 'iptables %s\n' "$*" >>"$TEST_DIR/calls"
        return 1
    }
    ip6tables() {
        printf 'ip6tables %s\n' "$*" >>"$TEST_DIR/calls"
        return 1
    }
    clear_uplink_traffic_blocks >/dev/null
    assert_calls "iptables -D FORWARD -i wan0 -j DROP" 1
    assert_calls "iptables -D FORWARD -o wan0 -j DROP" 1
    assert_calls "iptables -D FORWARD -i wan1 -j DROP" 1
    assert_calls "ip6tables -D FORWARD -o wan1 -j DROP" 1

    : >"$TEST_DIR/calls"
    IF2=""
    clear_uplink_traffic_blocks >/dev/null
    assert_calls "iptables -D FORWARD -i wan0 -j DROP" 1
    assert_calls "wan1" 0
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
    test_delete_quoted_rules
    test_delete_preserves_concurrent_inserts
    test_dns_cleanup_idempotent
    test_firewall_errors
    test_optional_ipv6_cleanup
    test_tproxy_chain_bypasses_dns
    test_all_listener_protocols
    test_listener_query_failure
    test_listener_deadline
    test_tproxy_config_validation
    test_monitor_address_changes
    test_tproxy_retry
    test_tproxy_disabled_or_active
    test_routing_restart_failures
    test_systemd_path_escaping
    test_delete_managed_default_routes
    test_disable_tproxy
    test_disable_multipath_with_netplan
    test_disable_multipath_fallback_and_single_nic
    test_disable_network_services_and_blocks
)

for test in "${tests[@]}"; do
    : >"$FAURE_CONFIG"
    : >"$TEST_DIR/calls"
    : >"$TEST_DIR/rules"
    "$test"
    printf '[PASS] %s\n' "$test"
done
printf 'Passed %s regression tests (mock commands only).\n' "${#tests[@]}"
