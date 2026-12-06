#!/usr/bin/env bash
# Copyright (c) 2025 mingcheng <mingcheng@apache.org>
#
# Setup multipath routing for load balancing between two interfaces
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: setup-multipath.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2025-12-27 23:13:18
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-06
##

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

render_multipath_nft() {
    local iface val=${TTL_BYPASS_VALUE:-}
    validate_nft_config || return 1
    validate_ttl_config || return 1
    cat <<EOF
table inet faure_multipath
delete table inet faure_multipath
table inet faure_multipath {
    chain prerouting {
        type filter hook prerouting priority mangle - 10; policy accept;
        meta nfproto != ipv4 return
        iifname "lo" return
        ct mark != 0 meta mark set ct mark
        meta mark { $MARK1, $MARK2 } return
        iifname "$LAN_IF" udp sport . udp dport { 67 . 68, 68 . 67 } return
        iifname "$LAN_IF" ip saddr $LAN_NET return
EOF
    if [ "${HAS_IF1:-0}" -eq 1 ]; then
        printf '        iifname "%s" ct state new meta mark set %s\n' "$IF1" "$MARK1"
    fi
    if [ "${HAS_IF2:-0}" -eq 1 ]; then
        printf '        iifname "%s" ct state new meta mark set %s\n' "$IF2" "$MARK2"
    fi
    cat <<EOF
        meta mark { $MARK1, $MARK2 } ct mark set meta mark
    }

    chain output {
        type route hook output priority mangle - 10; policy accept;
        meta nfproto ipv4 ct mark != 0 meta mark set ct mark
    }

    chain postrouting_nat {
        type nat hook postrouting priority srcnat + 10; policy accept;
        ip daddr { 224.0.0.0/4, 255.255.255.255 } return
EOF
    for iface in "${CONFIGURED_UPLINKS[@]}"; do
        printf '        meta nfproto ipv4 oifname "%s" masquerade\n' "$iface"
    done
    cat <<EOF
    }

    chain postrouting_ttl {
        type filter hook postrouting priority mangle; policy accept;
EOF
    if ttl_bypass_enabled; then
        for iface in "${CONFIGURED_UPLINKS[@]}"; do
            printf '        oifname "%s" ip ttl set %s\n' "$iface" "$val"
            printf '        oifname "%s" ip6 hoplimit set %s\n' "$iface" "$val"
        done
    fi
    printf '    }\n}\n'
}

configure_default_route() {
    local mode=${MULTIPATH_MODE:-balance}
    local -a route=(default)

    # Build and validate the replacement before deleting any existing default.
    # Mode-specific settings are intentionally ignored for a single uplink.
    if [ "$IF1_UP" -eq 1 ] && [ "$IF2_UP" -eq 1 ]; then
        case "$mode" in
            balance)
                validate_uint WEIGHT1 "$WEIGHT1" 1 256 || return 1
                validate_uint WEIGHT2 "$WEIGHT2" 1 256 || return 1
                route+=(scope global
                    nexthop via "$GW1" dev "$IF1" weight "$WEIGHT1"
                    nexthop via "$GW2" dev "$IF2" weight "$WEIGHT2")
                ;;
            failover)
                case "$PRIMARY_IF" in
                    IF1) route+=(via "$GW1" dev "$IF1" src "$IP1") ;;
                    IF2) route+=(via "$GW2" dev "$IF2" src "$IP2") ;;
                    *)
                        log_error "PRIMARY_IF must be IF1 or IF2 in failover mode."
                        return 1
                        ;;
                esac
                ;;
            *)
                log_error "MULTIPATH_MODE must be balance or failover (got '$mode')."
                return 1
                ;;
        esac
    elif [ "$IF1_UP" -eq 1 ]; then
        route+=(via "$GW1" dev "$IF1" src "$IP1")
    elif [ "$IF2_UP" -eq 1 ]; then
        route+=(via "$GW2" dev "$IF2" src "$IP2")
    elif [ "$HAS_IF1" -eq 1 ]; then
        log_warn "No uplink passed the connectivity check; keeping default route via $IF1."
        route+=(via "$GW1" dev "$IF1" src "$IP1")
    elif [ "$HAS_IF2" -eq 1 ]; then
        log_warn "No uplink passed the connectivity check; keeping default route via $IF2."
        route+=(via "$GW2" dev "$IF2" src "$IP2")
    else
        log_error "No usable gateway; leaving the main default route unchanged."
        return 1
    fi

    log_info "Installing IPv4 route: ${route[*]}"
    delete_managed_default_routes "${CONFIGURED_UPLINKS[@]}"
    ip route replace "${route[@]}"
}

main() {
    require_root || return 1
    require_commands nft ip sysctl ping timeout || return 1
    validate_nft_config || return 1
    validate_ttl_config || return 1
    local rules

    log_info "Configuring multipath routing..."

    # IF2 is "configured" when set and distinct from IF1; it is only *used* when
    # it also has an IPv4 address (see secondary_uplink_enabled).
    IF2_CONFIGURED=0
    CONFIGURED_UPLINKS=("$IF1")
    if secondary_uplink_configured; then
        IF2_CONFIGURED=1
        CONFIGURED_UPLINKS+=("$IF2")
    fi

    # Wait up to 60s for DHCP so a slow boot does not abort the setup.
    wait_for_ip 30 2 "${CONFIGURED_UPLINKS[@]}" || true

    # --- Uplink discovery ------------------------------------------------------
    HAS_IF1=0
    HAS_IF2=0
    IP1=$(get_ip "$IF1")
    IP2=""

    if [ -n "$IP1" ]; then
        log_info "$IF1 IP: $IP1"
        HAS_IF1=1
    else
        log_warn "No IP for $IF1. Skipping $IF1 configuration."
    fi

    if secondary_uplink_enabled; then
        IP2=$(get_ip "$IF2")
        log_info "$IF2 IP: $IP2"
        HAS_IF2=1
    elif [ "$IF2_CONFIGURED" -eq 1 ]; then
        log_warn "No IP for $IF2. Running in single-uplink mode."
    else
        log_info "Single-uplink mode: secondary uplink is disabled."
    fi

    if [ "$HAS_IF1" -eq 0 ] && [ "$HAS_IF2" -eq 0 ]; then
        log_error "No uplink has an IPv4 address. Exiting."
        return 1
    fi

    SUBNET1=""
    SUBNET2=""
    GW1=""
    GW2=""
    if [ "$HAS_IF1" -eq 1 ]; then
        SUBNET1=$(get_subnet "$IF1")
        GW1=$(get_gateway "$IF1" "$TABLE1")
        if [ -n "$GW1" ]; then
            log_info "$IF1 subnet: ${SUBNET1:-?}, gateway: $GW1"
        else
            log_error "No gateway for $IF1"
            HAS_IF1=0
        fi
    fi
    if [ "$HAS_IF2" -eq 1 ]; then
        SUBNET2=$(get_subnet "$IF2")
        GW2=$(get_gateway "$IF2" "$TABLE2")
        if [ -n "$GW2" ]; then
            log_info "$IF2 subnet: ${SUBNET2:-?}, gateway: $GW2"
        else
            log_error "No gateway for $IF2"
            HAS_IF2=0
        fi
    fi

    if [ "$HAS_IF1" -eq 0 ] && [ "$HAS_IF2" -eq 0 ]; then
        log_error "No uplink has a usable gateway. Leaving routing unchanged."
        return 1
    fi

    LAN_SUBNET=""
    if [ -n "${LAN_IF:-}" ] && [ "$LAN_IF" != "$IF1" ] && [ "$LAN_IF" != "${IF2:-}" ]; then
        LAN_SUBNET=$(get_subnet "$LAN_IF")
    fi

    rules=$(render_multipath_nft) || return 1
    nft_transaction --check <<<"$rules" || return 1

    # --- Per-uplink routing tables ---------------------------------------------
    # Configure per-uplink tables and policy rules BEFORE running connectivity
    # probes so that interface/source-bound probes never hit a stale gateway left
    # in $TABLE1 / $TABLE2 from an earlier DHCP lease.
    log_info "Flushing old routing tables..."
    ip route flush table "$TABLE1" 2>/dev/null || true
    ip route flush table "$TABLE2" 2>/dev/null || true

    # Host routes to the gateways, required when a gateway lies outside the
    # on-link CIDR (e.g. /32 leases or IF1_GW_FALLBACK) and by nexthops below.
    if [ "$HAS_IF1" -eq 1 ]; then
        ip route replace "$GW1" dev "$IF1" src "$IP1" 2>/dev/null || true
    fi
    if [ "$HAS_IF2" -eq 1 ]; then
        ip route replace "$GW2" dev "$IF2" src "$IP2" 2>/dev/null || true
    fi

    # Each table holds the on-link subnets (so local peers stay reachable) plus a
    # default route via its own uplink; src pins the correct source address.
    if [ "$HAS_IF1" -eq 1 ]; then
        log_info "Configuring route table $TABLE1..."
        ip route replace "$GW1" dev "$IF1" src "$IP1" table "$TABLE1" 2>/dev/null || true
        [ -n "$SUBNET1" ] && ip route replace "$SUBNET1" dev "$IF1" src "$IP1" table "$TABLE1"
        [ -n "$SUBNET2" ] && { ip route replace "$SUBNET2" dev "$IF2" table "$TABLE1" 2>/dev/null || true; }
        [ -n "$LAN_SUBNET" ] && { ip route replace "$LAN_SUBNET" dev "$LAN_IF" table "$TABLE1" 2>/dev/null || true; }
        ip route replace default via "$GW1" dev "$IF1" src "$IP1" table "$TABLE1"
    fi
    if [ "$HAS_IF2" -eq 1 ]; then
        log_info "Configuring route table $TABLE2..."
        ip route replace "$GW2" dev "$IF2" src "$IP2" table "$TABLE2" 2>/dev/null || true
        [ -n "$SUBNET1" ] && { ip route replace "$SUBNET1" dev "$IF1" table "$TABLE2" 2>/dev/null || true; }
        [ -n "$SUBNET2" ] && ip route replace "$SUBNET2" dev "$IF2" src "$IP2" table "$TABLE2"
        [ -n "$LAN_SUBNET" ] && { ip route replace "$LAN_SUBNET" dev "$LAN_IF" table "$TABLE2" 2>/dev/null || true; }
        ip route replace default via "$GW2" dev "$IF2" src "$IP2" table "$TABLE2"
    fi

    # --- Source & fwmark policy rules ------------------------------------------
    log_info "Refreshing policy routing rules..."
    # Delete by priority AND by target table so changing IP, subnet, or PRIO_* in
    # /etc/faure/config.sh never leaves stale rules behind.
    for prio in "$PRIO_MARK1" "$PRIO_MARK2" "$PRIO_SRC1" "$PRIO_SRC2"; do
        while ip rule del priority "$prio" 2>/dev/null; do :; done
    done
    for tbl in "$TABLE1" "$TABLE2"; do
        while ip rule del lookup "$tbl" 2>/dev/null; do :; done
    done

    if [ "$HAS_IF1" -eq 1 ]; then
        ip rule add from "$IP1" table "$TABLE1" priority "$PRIO_SRC1"
    fi
    if [ "$HAS_IF2" -eq 1 ]; then
        ip rule add from "$IP2" table "$TABLE2" priority "$PRIO_SRC2"
        # Anything sourced from a dedicated $IF2 subnet must also leave via $IF2,
        # unless $SUBNET2 shares the LAN or primary uplink subnet.
        if [ -n "$SUBNET2" ] && [ "$SUBNET2" != "${SUBNET1:-}" ] && [ "$SUBNET2" != "${LAN_NET:-}" ]; then
            ip rule add from "$SUBNET2" table "$TABLE2" priority "$PRIO_SRC2"
        fi
    fi

    ip rule add fwmark "$MARK1" table "$TABLE1" priority "$PRIO_MARK1"
    if [ "$HAS_IF2" -eq 1 ]; then
        ip rule add fwmark "$MARK2" table "$TABLE2" priority "$PRIO_MARK2"
    fi

    log_info "Applying nftables connection marking, NAT and TTL/Hop-Limit rules..."
    nft_transaction <<<"$rules" || return 1

    # --- Connectivity check ----------------------------------------------------
    # An uplink that fails the probe keeps its own table/rules (so it stays
    # reachable for debugging) but is excluded from the main default route.
    IF1_UP=0
    IF2_UP=0
    if [ "$HAS_IF1" -eq 1 ]; then
        log_info "Verifying connectivity for $IF1 via $GW1..."
        if check_connectivity "$IF1" "$GW1"; then
            log_info "$IF1 is UP"
            IF1_UP=1
        else
            log_warn "$IF1 failed connectivity check; excluding it from the default route."
        fi
    fi
    if [ "$HAS_IF2" -eq 1 ]; then
        log_info "Verifying connectivity for $IF2 via $GW2..."
        if check_connectivity "$IF2" "$GW2"; then
            log_info "$IF2 is UP"
            IF2_UP=1
        else
            log_warn "$IF2 failed connectivity check; excluding it from the default route."
        fi
    fi

    configure_default_route || return 1

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || log_warn "Failed to enable IP forwarding via sysctl"
    sysctl -w net.ipv4.fib_multipath_hash_policy=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true
    for iface in "${CONFIGURED_UPLINKS[@]}"; do
        [ -d "/proc/sys/net/ipv4/conf/$iface" ] \
            && sysctl -w "net.ipv4.conf.$iface.rp_filter=2" >/dev/null 2>&1 || true
    done

    log_info "Multipath routing configured successfully"

    # Persist the uplink state so monitor-uplink.sh can detect transitions.
    if [ -n "${UPLINK_STATE_FILE:-}" ]; then
        uplink_state "$IF1_UP" "$IF2_UP" >"$UPLINK_STATE_FILE"
        log_info "Updated uplink state to: $(cat "$UPLINK_STATE_FILE")"
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
