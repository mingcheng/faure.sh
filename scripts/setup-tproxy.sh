#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# Set up nftables TPROXY and DNS redirection for Mihomo/Clash.
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: setup-tproxy.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2025-03-19 14:32:47
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-06
##
#
# Owns only table ip faure_tproxy. Multipath marking runs first; its WAN
# marks must be skipped explicitly because nft accept ends only one base chain.
# DNS NAT runs after Docker's dstnat hook; router-local destinations bypass
# TPROXY so published container ports remain reachable.

set -o errexit -o nounset -o pipefail

# --- Load shared configuration & utilities ---------------------------------
# utils.sh sources config.sh (and any /etc/faure/config.sh override).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

validate_tproxy_config() {
    validate_nft_config || return 1
    if ! [[ $CHAIN_NAME =~ ^[A-Za-z_][A-Za-z0-9_-]{0,63}$ ]] \
        || [[ $CHAIN_NAME == prerouting || $CHAIN_NAME == dstnat || $CHAIN_NAME == bypass_ipv4 ]]; then
        log_error "CHAIN_NAME must be a distinct nftables identifier (1..64 letters, digits, underscores or hyphens)."
        return 1
    fi
    validate_uint TPROXY_PORT "$TPROXY_PORT" 1 65535 || return 1
    validate_uint TPROXY_DNS_PORT "$TPROXY_DNS_PORT" 1 65535 || return 1
    validate_uint TPROXY_WAIT_TIMEOUT "$TPROXY_WAIT_TIMEOUT" 0 999999999 || return 1
    validate_uint TPROXY_WAIT_INTERVAL "$TPROXY_WAIT_INTERVAL" 1 999999999
}

# Ensure Mihomo/TProxy listeners exist; otherwise adding redirect rules will
# blackhole TCP/UDP traffic.
check_listeners() {
    local started=$SECONDS elapsed remaining delay next_log=0
    local proto port listeners
    local -a missing=()

    log_info "Waiting up to ${TPROXY_WAIT_TIMEOUT}s for TCP/UDP listeners on TProxy:$TPROXY_PORT and DNS:$TPROXY_DNS_PORT..."

    while :; do
        missing=()
        for proto in tcp udp; do
            for port in "$TPROXY_PORT" "$TPROXY_DNS_PORT"; do
                if ! listeners=$(ss -H -ln"${proto:0:1}" "sport = :$port"); then
                    log_error "Could not inspect $proto/$port listeners."
                    return 1
                fi
                [ -n "$listeners" ] || missing+=("$proto/$port")
            done
        done

        if [ "${#missing[@]}" -eq 0 ]; then
            log_info "Required TProxy and DNS TCP/UDP listeners detected."
            return 0
        fi

        elapsed=$((SECONDS - started))
        remaining=$((TPROXY_WAIT_TIMEOUT - elapsed))
        [ "$remaining" -gt 0 ] || break
        if [ "$elapsed" -ge "$next_log" ]; then
            log_info "Still waiting for ${missing[*]}... (${elapsed}s elapsed, ${remaining}s remaining)"
            next_log=$((elapsed + 10))
        fi

        delay="$TPROXY_WAIT_INTERVAL"
        [ "$delay" -le "$remaining" ] || delay="$remaining"
        sleep "$delay"
    done

    log_error "Missing listeners after ${TPROXY_WAIT_TIMEOUT}s: ${missing[*]}."
    return 1
}

render_tproxy_nft() {
    validate_tproxy_config || return 1
    cat <<EOF
table ip faure_tproxy
delete table ip faure_tproxy
table ip faure_tproxy {
    set bypass_ipv4 {
        type ipv4_addr
        flags interval
        auto-merge
        elements = {
            0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16,
            172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4
        }
    }

    chain $CHAIN_NAME {
        meta mark { $MARK1, $MARK2 } return
        fib daddr type local return
        ip daddr @bypass_ipv4 return
        meta l4proto { tcp, udp } th dport 53 return
        meta l4proto { tcp, udp } tproxy to :$TPROXY_PORT meta mark set $TPROXY_MARK accept
    }

    chain prerouting {
        type filter hook prerouting priority mangle + 20; policy accept;
        iifname "$LAN_IF" ip saddr $LAN_NET jump $CHAIN_NAME
    }

    chain dstnat {
        type nat hook prerouting priority dstnat + 10; policy accept;
        meta mark { $MARK1, $MARK2 } return
        ct status dnat return
        iifname "$LAN_IF" ip saddr $LAN_NET meta l4proto { tcp, udp } th dport 53 redirect to :$TPROXY_DNS_PORT
    }
}
EOF
}

setup_routing() {
    validate_routing_config || return 1
    log_info "Setting up routing rules (table $TPROXY_TABLE, prio $PRIO_TPROXY)..."
    ip route replace local 0.0.0.0/0 dev lo table "$TPROXY_TABLE" || return 1
    clear_tproxy_policy_rules
    ip rule add fwmark "$TPROXY_MARK" lookup "$TPROXY_TABLE" priority "$PRIO_TPROXY"
}

configure_tproxy() {
    local rules
    rules=$(render_tproxy_nft) || return 1
    if ! check_listeners; then
        log_error "Required listeners are not ready; firewall and routing state are unchanged."
        return 1
    fi
    nft_transaction --check <<<"$rules" || return 1
    setup_routing || return 1
    nft_transaction <<<"$rules"
}

# --- Main ------------------------------------------------------------------
main() {
    require_root || return 1
    require_commands nft ip ss || return 1

    log_info "Starting TPROXY setup..."
    log_info "Configuration:"
    echo "  LAN Network:    $LAN_NET"
    echo "  LAN Interface:  $LAN_IF"
    echo "  TProxy Port:    $TPROXY_PORT"
    echo "  DNS Port:       $TPROXY_DNS_PORT"
    echo "  Routing Table:  $TPROXY_TABLE (prio $PRIO_TPROXY)"
    echo "  Firewall Mark:  $TPROXY_MARK"

    configure_tproxy || return 1
    log_info "TPROXY nftables rules configured successfully."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main
fi
