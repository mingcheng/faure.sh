#!/usr/bin/env bash
# Copyright (c) 2025 mingcheng <mingcheng@apache.org>
#
# Shared utility functions for faure.sh scripts
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: utils.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2025-12-31 10:33:40
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-06
##

# Source configuration (defaults + optional /etc/faure override).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$SCRIPT_DIR/config.sh"

# --- Logging Functions ---

# Colorize only on a terminal (and honor NO_COLOR) so the systemd journal does
# not fill up with raw escape sequences.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    COLOR_GREEN='\033[0;32m'
    COLOR_YELLOW='\033[1;33m'
    COLOR_RED='\033[0;31m'
    COLOR_CYAN='\033[0;36m'
    COLOR_NC='\033[0m'
else
    COLOR_GREEN='' COLOR_YELLOW='' COLOR_RED='' COLOR_CYAN='' COLOR_NC=''
fi

# Usage: _log <color> <label> <message...>
_log() {
    local color=$1 label=$2
    shift 2
    printf '%b[%s] %s%b %s\n' "$color" "$label" "$(date '+%Y-%m-%d %H:%M:%S')" "$COLOR_NC" "$*"
}

log_info() { _log "$COLOR_GREEN" INFO "$@"; }
log_warn() { _log "$COLOR_YELLOW" WARN "$@"; }
log_error() { _log "$COLOR_RED" ERROR "$@" >&2; }

# Switch to the timestamp-less [PASS]/[FAIL]/[WARN] style used by the
# verify-*.sh reports. Call once, right after sourcing this file.
# shellcheck disable=SC2317  # functions are defined when this is called
use_report_logging() {
    log_pass() { printf '%b[PASS]%b %s\n' "$COLOR_GREEN" "$COLOR_NC" "$*"; }
    log_fail() { printf '%b[FAIL]%b %s\n' "$COLOR_RED" "$COLOR_NC" "$*"; }
    log_warn() { printf '%b[WARN]%b %s\n' "$COLOR_YELLOW" "$COLOR_NC" "$*"; }
    log_info() { printf '       %s\n' "$*"; }
    log_head() { printf '%b%s%b\n' "$COLOR_CYAN" "$*" "$COLOR_NC"; }
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        log_error "This script must be run as root."
        return 1
    fi
}

require_commands() {
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Command '$cmd' is required but not found."
            return 1
        fi
    done
}

# Validate before arithmetic: leading zeroes imply octal in Bash, and long
# decimal inputs can overflow before a range comparison rejects them.
validate_uint() {
    local name=$1 value=$2 minimum=$3 maximum=$4
    if ! [[ $value =~ ^(0|[1-9][0-9]{0,9})$ ]] \
        || [ "$value" -lt "$minimum" ] || [ "$value" -gt "$maximum" ]; then
        log_error "$name must be a decimal integer in $minimum..$maximum (got '$value')."
        return 1
    fi
}

# --- Network Helper Functions ---
# All getters print an empty string (and exit 0) when nothing is found, so
# they are safe to call from scripts running with errexit + pipefail.

# Print the first IPv4 address of an interface.
# Usage: get_ip <interface>
get_ip() {
    ip -4 -o addr show dev "$1" 2>/dev/null \
        | awk '{ split($4, a, "/"); print a[1]; exit }' || true
}

# Return success when IF2 is set and distinct from IF1 (it may still lack an
# address). Setting IF2 empty or equal to IF1 selects one-NIC mode.
secondary_uplink_configured() {
    [ -n "${IF2:-}" ] && [ "${IF2:-}" != "${IF1:-}" ]
}

# Return success when the secondary uplink is configured AND currently has
# IPv4. A configured but inactive IF2 (e.g. unplugged USB tether) keeps the
# scripts in single-uplink mode; monitor-uplink picks it up on a later run
# once the NIC appears and receives an address.
secondary_uplink_enabled() {
    secondary_uplink_configured && [ -n "$(get_ip "$IF2")" ]
}

# Print the first on-link (scope link, not linkdown) IPv4 CIDR subnet of an
# interface, ignoring /32 host routes that lack a prefix length.
# Usage: get_subnet <interface>
get_subnet() {
    ip -4 route show dev "$1" scope link 2>/dev/null \
        | awk '!/linkdown/ && $1 ~ /\// { print $1; exit }' || true
}

# Print the gateway for an interface. Sources, in order of preference:
#   1. the main table's "default via" route (prefer DHCP / netplan updates,
#      falling back to a matching multipath "nexthop via ... dev <iface>")
#   2. the default route already installed in <table_id> (if still reachable)
#   3. heuristic: the ".1" host of the on-link subnet (typical /24 tethering)
#   4. IF1_GW_FALLBACK, only for $IF1 (empty disables)
# Usage: get_gateway <interface> [table_id]
get_gateway() {
    local iface=$1 table=${2:-} gw="" subnet

    gw=$(ip -4 route show default dev "$iface" 2>/dev/null \
        | awk -v dev="$iface" '
            $1 == "default" && $2 == "via" && !/linkdown/ {
                if ($0 ~ / proto (dhcp|static)( |$)/) { preferred = $3; exit }
                if (gateway == "") gateway = $3
            }
            $1 == "nexthop" && $2 == "via" && !/linkdown/ {
                for (i = 1; i < NF; i++) {
                    if ($i == "dev" && $(i + 1) == dev && nexthop == "") nexthop = $3
                }
            }
            END {
                if (preferred != "") print preferred
                else if (gateway != "") print gateway
                else if (nexthop != "") print nexthop
            }' || true)

    if [ -z "$gw" ] && [ -n "$table" ]; then
        gw=$(ip -4 route show table "$table" default dev "$iface" 2>/dev/null \
            | awk '$2 == "via" { print $3; exit }' || true)
        # Drop a stale gateway that is no longer on-link for $iface.
        if [ -n "$gw" ] && ! ip route get "$gw" dev "$iface" >/dev/null 2>&1; then
            gw=""
        fi
    fi

    if [ -z "$gw" ]; then
        subnet=$(get_subnet "$iface")
        # "192.168.66.0/24" -> "192.168.66.1"
        if [ -n "$subnet" ]; then
            gw="${subnet%.*}.1"
        fi
    fi

    if [ -z "$gw" ] && [ -n "${IF1_GW_FALLBACK:-}" ] && [ "$iface" = "${IF1:-}" ]; then
        gw="$IF1_GW_FALLBACK"
    fi

    echo "$gw"
}

# Return 0 when an addressed uplink needs repair, 1 when current or unaddressed.
# Shared by monitoring and verification so both detect DHCP changes identically.
uplink_needs_restore() {
    local iface=$1 table=$2 gw current_ip route detected_gw

    current_ip=$(get_ip "$iface")
    [ -n "$current_ip" ] || return 1

    if ! route=$(ip -4 route show table "$table" default 2>/dev/null) || [ -z "$route" ]; then
        log_warn "Interface $iface has IPv4, but table $table has no default route."
        return 0
    fi
    if [[ " $route " != *" dev $iface "* || " $route " != *" src $current_ip "* ]]; then
        log_warn "Table $table no longer matches $iface ($current_ip)."
        return 0
    fi

    gw=$(awk '$2 == "via" { print $3; exit }' <<<"$route")
    detected_gw=$(get_gateway "$iface" "$table")
    if [ -n "$detected_gw" ] && [ "$gw" != "$detected_gw" ]; then
        log_warn "Gateway for $iface changed from ${gw:-<none>} to $detected_gw."
        return 0
    fi
    if [ -n "$gw" ] && ! ip route get "$gw" dev "$iface" >/dev/null 2>&1; then
        log_warn "Gateway $gw in table $table is unreachable from $iface."
        return 0
    fi
    return 1
}

# Probe Internet reachability through a specific uplink.
# Usage: check_connectivity <interface> <gateway> [timeout]
#
# Probe routes are added, never replaced, and only routes we created are
# removed. A subshell keeps the cleanup traps local to this probe.
check_connectivity() (
    local iface=$1 gw=${2:-} timeout=${3:-2}
    local targets=("223.5.5.5" "119.29.29.29")
    local target pinned=""

    cleanup_probe_route() {
        [ -n "$pinned" ] || return 0
        if ! ip -4 route del "$pinned/32" via "$gw" dev "$iface" metric 0; then
            log_warn "Failed to remove probe route for $pinned on $iface."
            return 1
        fi
        pinned=""
    }

    trap 'cleanup_probe_route || exit 1' EXIT
    trap 'exit 1' HUP INT TERM

    ip link show "$iface" >/dev/null 2>&1 || return 1

    for target in "${targets[@]}"; do
        if [ -n "$gw" ]; then
            if ip -4 route add "$target/32" via "$gw" dev "$iface" metric 0 2>/dev/null; then
                pinned="$target"
            else
                log_warn "Cannot add probe route for $target on $iface; using interface-bound ICMP only."
            fi
        fi

        if ping -I "$iface" -c 1 -W "$timeout" "$target" >/dev/null 2>&1; then
            return 0
        # /dev/tcp cannot bind to a device; only trust it when the pinned
        # route above guarantees the SYN leaves via $iface.
        elif [ -n "$pinned" ] && timeout "$timeout" bash -c 'exec 9<>/dev/tcp/$1/443' bash "$target" 2>/dev/null; then
            return 0
        fi

        cleanup_probe_route || return 1
    done
    return 1
)

# Block until ANY of the given interfaces has an IPv4 address.
# Usage: wait_for_ip <max_retries> <retry_delay> <interface>...
wait_for_ip() {
    local max_retries=$1 retry_delay=$2 count iface
    shift 2

    for ((count = 0; count < max_retries; count++)); do
        for iface in "$@"; do
            if [ -n "$(get_ip "$iface")" ]; then
                return 0
            fi
        done
        # Log every 5th attempt to keep the journal quiet.
        if ((count % 5 == 0)); then
            log_info "Waiting for $* to obtain an IP address... ($((count + 1))/$max_retries)"
        fi
        sleep "$retry_delay"
    done
    return 1
}

# Map per-uplink health flags (1 = UP) to the state string persisted in
# $UPLINK_STATE_FILE and compared by monitor-uplink.sh.
# Usage: uplink_state <if1_up> <if2_up>
uplink_state() {
    case "$1$2" in
        11) echo "BOTH" ;;
        10) echo "IF1_ONLY" ;;
        01) echo "IF2_ONLY" ;;
        *) echo "NONE" ;;
    esac
}

# Delete IPv4 main-table default routes that egress through any of the given
# interfaces (directly or as a multipath nexthop), preserving default routes
# on unmanaged interfaces.
# Usage: delete_managed_default_routes <iface>...
delete_managed_default_routes() {
    local iface managed_re="" managed_dev_re metric_re dev_re route
    local -a del_spec=()
    for iface in "$@"; do
        [ -n "$iface" ] || continue
        [ -z "$managed_re" ] || managed_re+="|"
        managed_re+="${iface//./\\.}"
    done
    [ -n "$managed_re" ] || return 0

    managed_dev_re="(^|[[:space:]])dev[[:space:]]+(${managed_re})([[:space:]]|$)"
    metric_re="metric[[:space:]]+([0-9]+)"
    dev_re="dev[[:space:]]+([^[:space:]]+)"

    # `ip -o` folds multipath nexthops onto one line. Delete by a minimal
    # selector (prefix + dev + metric) since the full line is not valid input.
    while IFS= read -r route; do
        [[ $route =~ $managed_dev_re ]] || continue
        del_spec=(default)
        if [[ $route != *nexthop* && $route =~ $dev_re ]]; then
            del_spec+=(dev "${BASH_REMATCH[1]}")
        fi
        if [[ $route =~ $metric_re ]]; then
            del_spec+=(metric "${BASH_REMATCH[1]}")
        fi
        ip -4 route del "${del_spec[@]}" 2>/dev/null || true
    done < <(ip -o -4 route show default 2>/dev/null || true)
}

# --- nftables helpers -------------------------------------------------------

validate_interface_name() {
    if ! [[ $1 =~ ^[A-Za-z0-9_.:@-]{1,15}$ ]] || [ "$1" = "." ] || [ "$1" = ".." ]; then
        log_error "Invalid interface name '$1' (expected 1..15 letters, digits, _, ., :, @ or -)."
        return 1
    fi
}

validate_uplink_interfaces() {
    validate_interface_name "$IF1" || return 1
    if [ -n "${IF2:-}" ]; then
        validate_interface_name "$IF2" || return 1
    fi
}

validate_routing_config() {
    local table prio seen=" "
    # Setup and teardown flush these tables and delete rules by priority.
    # Reject kernel-reserved IDs and collisions before either operation.
    for table in "$TABLE1" "$TABLE2" "$TPROXY_TABLE"; do
        validate_uint "Routing table ID" "$table" 1 4294967295 || return 1
        case "$table" in
            253 | 254 | 255)
                log_error "Routing table $table is reserved for the system."
                return 1
                ;;
        esac
    done
    if ((TABLE1 == TABLE2 || TABLE1 == TPROXY_TABLE || TABLE2 == TPROXY_TABLE)); then
        log_error "TABLE1, TABLE2 and TPROXY_TABLE must be distinct."
        return 1
    fi
    for prio in "$PRIO_MARK1" "$PRIO_MARK2" "$PRIO_TPROXY" "$PRIO_SRC1" "$PRIO_SRC2"; do
        validate_uint "Policy rule priority" "$prio" 1 32765 || return 1
        if [[ $seen == *" $prio "* ]]; then
            log_error "Policy rule priorities must be distinct (duplicate $prio)."
            return 1
        fi
        seen+="$prio "
    done
    for prio in "$PRIO_MARK1" "$PRIO_MARK2" "$PRIO_TPROXY"; do
        if [ "$prio" -ge "$PRIO_SRC1" ] || [ "$prio" -ge "$PRIO_SRC2" ]; then
            log_error "Fwmark priorities must precede both source-rule priorities."
            return 1
        fi
    done
}

validate_nft_config() {
    local mark a b c d prefix octet='(0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])'
    validate_routing_config || return 1
    validate_uplink_interfaces || return 1
    validate_interface_name "$LAN_IF" || return 1
    if ! [[ $LAN_NET =~ ^$octet(\.$octet){3}/(0|[1-9]|[12][0-9]|3[0-2])$ ]]; then
        log_error "LAN_NET must be an IPv4 CIDR subnet."
        return 1
    fi
    IFS=./ read -r a b c d prefix <<<"$LAN_NET"
    if ((((a << 24) | (b << 16) | (c << 8) | d) & ((1 << (32 - prefix)) - 1))); then
        log_error "LAN_NET must use the network address, not an address with host bits set."
        return 1
    fi
    for mark in "$MARK1" "$MARK2" "$TPROXY_MARK"; do
        if ! [[ $mark =~ ^(0x[[:xdigit:]]{1,8}|[1-9][0-9]{0,9})$ ]] \
            || ((mark < 1 || mark > 4294967295)); then
            log_error "Firewall marks must be non-zero 32-bit decimal or hexadecimal integers (got '$mark')."
            return 1
        fi
    done
    if ((MARK1 == MARK2 || MARK1 == TPROXY_MARK || MARK2 == TPROXY_MARK)); then
        log_error "MARK1, MARK2 and TPROXY_MARK must be distinct."
        return 1
    fi
}

validate_ttl_config() {
    case "${TTL_BYPASS_ENABLED:-1}" in
        1 | true | TRUE | yes | on | 0 | false | FALSE | no | off) ;;
        *)
            log_error "TTL_BYPASS_ENABLED must be 1/0, true/false, yes/no or on/off."
            return 1
            ;;
    esac
    if ttl_bypass_enabled; then
        validate_uint TTL_BYPASS_VALUE "$TTL_BYPASS_VALUE" 1 255 || return 1
    fi
}

# Read a complete batch on stdin; --check validates without applying it.
# shellcheck disable=SC2120 # Setup scripts pass --check; cleanup uses no options.
nft_transaction() {
    if ! nft "$@" -f -; then
        log_error "nftables transaction failed; existing nftables state was preserved."
        return 1
    fi
}

# Creating and deleting in the same transaction also works when absent.
nft_delete_table() {
    nft_transaction <<EOF
table $1 $2
delete table $1 $2
EOF
}

# 0 = present, 1 = absent, 2 = query failure. Permission/tool errors must not
# masquerade as missing tables and trigger unnecessary service restarts.
nft_table_exists() {
    local tables
    if ! tables=$(nft list tables); then
        log_error "Cannot query nftables tables."
        return 2
    fi
    grep -qxF "table $1 $2" <<<"$tables"
}

clear_tproxy_policy_rules() {
    while ip rule del priority "$PRIO_TPROXY" 2>/dev/null; do :; done
    while ip rule del lookup "$TPROXY_TABLE" 2>/dev/null; do :; done
}

cleanup_tproxy_firewall() {
    validate_routing_config || return 1
    log_info "Removing TPROXY nftables and policy routing..."
    nft_delete_table ip faure_tproxy || return 1
    clear_tproxy_policy_rules
    ip route flush table "$TPROXY_TABLE" 2>/dev/null || true
}

# Preserve blocks on other interfaces, including concurrent monitor runs.
clear_traffic_limit_block() {
    local iface=${1:-}
    validate_interface_name "$iface" || return 1
    nft_transaction <<EOF
table inet faure_traffic {
    set blocked_ifaces {
        type ifname
    }
}
add element inet faure_traffic blocked_ifaces { "$iface" }
delete element inet faure_traffic blocked_ifaces { "$iface" }
EOF
}

# Return success when TTL_BYPASS_ENABLED is set to a truthy value.
ttl_bypass_enabled() {
    case "${TTL_BYPASS_ENABLED:-1}" in
        1 | true | TRUE | yes | on) return 0 ;;
        *) return 1 ;;
    esac
}
