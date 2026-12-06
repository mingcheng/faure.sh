#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# Disable multipath routing, connection marking, NAT masquerading, and TTL
# bypass rules installed by setup-multipath.sh, then restore default routing.
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: disable-multipath.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2026-12-05 23:00:00
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-05 23:00:00
##
#
# Docker compatibility notes:
#  * Never flushes builtin iptables chains.
#  * Removes only MULTIPATH_MARK, the mangle/OUTPUT CONNMARK restore rule,
#    faure-tagged/uplink MASQUERADE rules, and WAN TTL/HL rewrite rules.
#  * Does not disable net.ipv4.ip_forward so Docker bridge networking stays up.

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

usage() {
    cat <<'EOF'
Usage: disable-multipath.sh [--no-netplan] [-h|--help]

Remove multipath routing tables, policy rules, MULTIPATH_MARK/NAT/TTL rules,
and restore the default IPv4 main routing table.

Options:
  --no-netplan   Skip running 'netplan apply' when restoring default routes
  -h, --help     Show this help message
EOF
}

has_netplan_config() {
    local dir=${NETPLAN_DIR:-/etc/netplan}
    local -a files=()
    command -v netplan >/dev/null 2>&1 || return 1
    shopt -s nullglob
    files=("$dir"/*.yaml "$dir"/*.yml)
    shopt -u nullglob
    [ "${#files[@]}" -gt 0 ]
}

# Return 0 if main has a multipath route or a non-DHCP/non-static default
# route on any of the given managed interfaces.
has_managed_non_os_default() {
    local iface managed_re="" managed_dev_re route
    for iface in "$@"; do
        [ -n "$iface" ] || continue
        [ -z "$managed_re" ] || managed_re+="|"
        managed_re+="${iface//./\\.}"
    done
    [ -n "$managed_re" ] || return 1

    managed_dev_re="(^|[[:space:]])dev[[:space:]]+(${managed_re})([[:space:]]|$)"
    while IFS= read -r route; do
        [[ $route =~ $managed_dev_re ]] || continue
        if [[ $route == *nexthop* ]] || ! [[ $route =~ [[:space:]]proto[[:space:]]+(dhcp|static)([[:space:]]|$) ]]; then
            return 0
        fi
    done < <(ip -o -4 route show default 2>/dev/null || true)
    return 1
}

# Remove the extra proto-boot /32 gateway host route added by
# setup-multipath.sh when the gateway is already reachable on-link.
cleanup_gateway_host_route() {
    local iface=$1 gw=$2 ip_addr=$3
    [ -n "$iface" ] && [ -n "$gw" ] || return 0
    if ip -4 route del "$gw/32" dev "$iface" proto boot scope link 2>/dev/null; then
        if [ -n "$ip_addr" ] && ! ip -4 route get "$gw" dev "$iface" >/dev/null 2>&1; then
            ip -4 route replace "$gw" dev "$iface" src "$ip_addr" 2>/dev/null || true
        fi
    fi
}

install_fallback_default_route() {
    local iface=$1 gw=$2 ip_addr=$3 metric=$4
    [ -n "$iface" ] && [ -n "$gw" ] && [ -n "$ip_addr" ] || return 1
    if ! ip -4 route get "$gw" dev "$iface" >/dev/null 2>&1; then
        ip -4 route replace "$gw" dev "$iface" src "$ip_addr" 2>/dev/null || true
    fi
    ip -4 route replace default via "$gw" dev "$iface" src "$ip_addr" metric "$metric"
}

cleanup_multipath_rules() {
    local -a uplinks=("$@")
    local prio tbl iface

    log_info "Removing MULTIPATH_MARK and CONNMARK iptables rules..."
    delete_rules iptables mangle PREROUTING '-j MULTIPATH_MARK( |$)'
    iptables -t mangle -F MULTIPATH_MARK 2>/dev/null || true
    iptables -t mangle -X MULTIPATH_MARK 2>/dev/null || true
    while iptables -t mangle -D OUTPUT -j CONNMARK --restore-mark 2>/dev/null; do :; done
    while iptables -t mangle -D OUTPUT -m connmark ! --mark 0 -j CONNMARK --restore-mark 2>/dev/null; do :; done

    log_info "Removing multipath policy routing rules and tables..."
    for prio in "$PRIO_MARK1" "$PRIO_MARK2" "$PRIO_SRC1" "$PRIO_SRC2"; do
        while ip rule del priority "$prio" 2>/dev/null; do :; done
    done
    for tbl in "$TABLE1" "$TABLE2"; do
        while ip rule del lookup "$tbl" 2>/dev/null; do :; done
        ip route flush table "$tbl" 2>/dev/null || true
    done

    log_info "Removing faure.sh NAT MASQUERADE rules..."
    delete_rules iptables nat POSTROUTING "--comment \"?${FAURE_MULTIPATH_MASQ_TAG}\"?( |$)"
    for iface in "${uplinks[@]}"; do
        while iptables -t nat -D POSTROUTING -o "$iface" -j MASQUERADE 2>/dev/null; do :; done
    done

    log_info "Clearing TTL/Hop-Limit bypass rules..."
    clear_ttl_bypass --all

    if [ -n "${UPLINK_STATE_FILE:-}" ] && [ -f "$UPLINK_STATE_FILE" ]; then
        rm -f "$UPLINK_STATE_FILE"
        log_info "Removed uplink state file: $UPLINK_STATE_FILE"
    fi
}

restore_default_routes() {
    local use_netplan=$1 ip1=$2 gw1=$3 ip2=$4 gw2=$5
    shift 5
    local -a uplinks=("$@")
    local restored=0

    if [ "$use_netplan" -eq 1 ] && has_netplan_config; then
        log_info "Restoring default routing via netplan..."
        delete_managed_default_routes "${uplinks[@]}"
        cleanup_gateway_host_route "$IF1" "$gw1" "$ip1"
        if secondary_uplink_configured; then
            cleanup_gateway_host_route "$IF2" "$gw2" "$ip2"
        fi
        if netplan apply; then
            if ip -4 route show default 2>/dev/null | grep -q '^default'; then
                log_info "Default routing restored via netplan."
                return 0
            fi
            log_warn "netplan apply completed without an IPv4 default route; installing fallback route."
        else
            log_warn "netplan apply failed; installing fallback default route."
        fi
    elif ! has_managed_non_os_default "${uplinks[@]}" \
        && ip -4 route show default 2>/dev/null | grep -q '^default'; then
        log_info "Existing OS-managed default route detected; keeping it unchanged."
        return 0
    else
        delete_managed_default_routes "${uplinks[@]}"
        cleanup_gateway_host_route "$IF1" "$gw1" "$ip1"
        if secondary_uplink_configured; then
            cleanup_gateway_host_route "$IF2" "$gw2" "$ip2"
        fi
    fi

    if [ -n "$ip1" ] && [ -n "$gw1" ]; then
        if install_fallback_default_route "$IF1" "$gw1" "$ip1" 100; then
            log_info "Installed fallback default route via $IF1 ($gw1, metric 100)."
            restored=1
        fi
    fi
    if secondary_uplink_configured && [ -n "$ip2" ] && [ -n "$gw2" ]; then
        if install_fallback_default_route "$IF2" "$gw2" "$ip2" 200; then
            log_info "Installed fallback default route via $IF2 ($gw2, metric 200)."
            restored=1
        fi
    fi
    if [ "$restored" -eq 0 ] && ! ip -4 route show default 2>/dev/null | grep -q '^default'; then
        log_warn "No usable uplink gateway found to install a fallback default route."
    fi
}

disable_multipath() {
    local use_netplan=${1:-1}
    local -a configured_uplinks=("$IF1")
    local ip1="" gw1="" ip2="" gw2=""

    if secondary_uplink_configured; then
        configured_uplinks+=("$IF2")
    fi

    # Snapshot live uplink addresses and gateways before flushing tables so
    # fallback default route restoration does not lose non-.1 DHCP gateways.
    ip1=$(get_ip "$IF1")
    if [ -n "$ip1" ]; then
        gw1=$(get_gateway "$IF1" "$TABLE1")
    fi
    if secondary_uplink_configured; then
        ip2=$(get_ip "$IF2")
        if [ -n "$ip2" ]; then
            gw2=$(get_gateway "$IF2" "$TABLE2")
        fi
    fi

    cleanup_multipath_rules "${configured_uplinks[@]}"
    restore_default_routes "$use_netplan" "$ip1" "$gw1" "$ip2" "$gw2" "${configured_uplinks[@]}"
}

main() {
    local use_netplan=1

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --no-netplan)
                use_netplan=0
                ;;
            -h | --help)
                usage
                return 0
                ;;
            *)
                log_error "Unknown option: $1"
                usage >&2
                return 1
                ;;
        esac
        shift
    done

    if [ "$(id -u)" -ne 0 ]; then
        log_error "This script must be run as root."
        return 1
    fi

    local cmd
    for cmd in iptables ip; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Command '$cmd' is required but not found."
            return 1
        fi
    done

    log_info "Disabling multipath routing..."
    disable_multipath "$use_netplan"
    log_info "Multipath routing disabled and default network routing restored."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
