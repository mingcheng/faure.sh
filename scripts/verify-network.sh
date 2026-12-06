#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# Verify network configuration for multipath routing and TProxy
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: verify-network.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2025-12-27 23:53:23
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-07
##
#
# Read-only report of the live multipath / TProxy / TTL state. Exits 1 when
# any check FAILs, so it can be used from scripts or monitoring.

# Source shared configuration & utilities (config.sh is required).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"
use_report_logging

FAIL_COUNT=0
# FAIL and count it towards the exit status.
fail() {
    log_fail "$*"
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

check_rule() {
    local prio=$1 table=$2 selector=$3 desc=$4
    # A priority alone does not identify a rule; stale marks/sources can route
    # to the wrong table while still occupying the expected priority.
    check_pattern "$RULES" "^${prio}:[[:space:]]+${selector}[[:space:]]+lookup[[:space:]]+${table}([[:space:]]|$)" "$desc"
}

check_mark_rule() {
    local prio=$1 mark=$2 table=$3 mark_re
    printf -v mark_re '(0x0*%x|%u)' "$mark" "$mark"
    check_rule "$prio" "$table" "from[[:space:]]+all[[:space:]]+fwmark[[:space:]]+$mark_re" \
        "Priority $prio: fwmark $mark -> table $table."
}

check_table_default() {
    local table=$1 iface=$2
    if [ -n "$(get_ip "$iface")" ] && ! uplink_needs_restore "$iface" "$table"; then
        log_pass "Table $table matches $iface's current IPv4 address and gateway."
    else
        fail "Table $table is missing or stale for $iface."
    fi
}

# Extract only one chain from an nft listing, so a rule in a different hook
# cannot make a missing rule pass verification.
nft_chain_body() {
    awk -v name="$1" '
        $1 == "chain" && $2 == name { inside = 1; next }
        inside && $1 == "}" { exit }
        inside { print }
    '
}

check_pattern() {
    if grep -qE -- "$2" <<<"$1"; then
        log_pass "$3"
    else
        fail "$3 MISSING or inconsistent with configuration."
    fi
}

# Called independently by the isolated nftables tests; no connectivity probes.
check_nftables() {
    local tables multipath tproxy prerouting output nat ttl proxy dns iface iface_re
    local mark1 mark2 proxy_mark wan_marks lan_net_re
    local -a uplinks=("$IF1")
    if ! tables=$(nft list tables); then
        fail "Cannot query nftables; check root privileges and kernel support."
        return 1
    fi
    if ! multipath=$(nft -y list table inet faure_multipath); then
        fail "Cannot read table inet faure_multipath."
        return 1
    fi
    printf -v mark1 '(0x0*%x|%u)' "$MARK1" "$MARK1"
    printf -v mark2 '(0x0*%x|%u)' "$MARK2" "$MARK2"
    printf -v proxy_mark '(0x0*%x|%u)' "$TPROXY_MARK" "$TPROXY_MARK"
    wan_marks="\\{ ($mark1, $mark2|$mark2, $mark1) \\}"
    lan_net_re=${LAN_NET//./\\.}
    # nft renders a /32 selector as a host address without the prefix length.
    if [[ $LAN_NET == */32 ]]; then
        lan_net_re="${lan_net_re%/32}(/32)?"
    fi
    prerouting=$(nft_chain_body prerouting <<<"$multipath")
    output=$(nft_chain_body output <<<"$multipath")
    nat=$(nft_chain_body postrouting_nat <<<"$multipath")
    ttl=$(nft_chain_body postrouting_ttl <<<"$multipath")

    check_pattern "$prerouting" 'type filter hook prerouting priority -160;' "Multipath prerouting hook (-160)."
    check_pattern "$prerouting" 'ct mark != (0|0x0+) meta mark set ct mark' "Prerouting connmark restoration."
    check_pattern "$prerouting" "iifname \"${LAN_IF//./\\.}\" ip saddr $lan_net_re return" "LAN bypass before WAN marking."
    check_pattern "$prerouting" "meta mark $wan_marks ct mark set meta mark" "WAN connmark persistence."
    if [ -n "$(get_ip "$IF1")" ]; then
        check_pattern "$prerouting" "iifname \"${IF1//./\\.}\" ct state new meta mark set $mark1([[:space:]]|$)" "Inbound $IF1 marking."
    fi
    if secondary_uplink_enabled; then
        check_pattern "$prerouting" "iifname \"${IF2//./\\.}\" ct state new meta mark set $mark2([[:space:]]|$)" "Inbound $IF2 marking."
    fi
    check_pattern "$output" 'type route hook output priority -160;' "Multipath route/output hook (-160)."
    check_pattern "$output" 'ct mark != (0|0x0+) meta mark set ct mark' "Output connmark restoration (preserving untracked socket marks)."
    check_pattern "$nat" 'type nat hook postrouting priority 110;' "Masquerade after Docker srcnat (110)."
    check_pattern "$ttl" 'type filter hook postrouting priority -150;' "TTL/Hop-Limit postrouting hook (-150)."

    if secondary_uplink_configured; then
        uplinks+=("$IF2")
    fi
    for iface in "${uplinks[@]}"; do
        iface_re=${iface//./\\.}
        check_pattern "$nat" "oifname \"$iface_re\" masquerade" "IPv4 masquerade on $iface."
        if ttl_bypass_enabled; then
            check_pattern "$ttl" "oifname \"$iface_re\" ip ttl set $TTL_BYPASS_VALUE([[:space:]]|$)" "IPv4 TTL $TTL_BYPASS_VALUE on $iface."
            check_pattern "$ttl" "oifname \"$iface_re\" ip6 hoplimit set $TTL_BYPASS_VALUE([[:space:]]|$)" "IPv6 Hop-Limit $TTL_BYPASS_VALUE on $iface."
        fi
    done
    if ! ttl_bypass_enabled; then
        if grep -qE 'ip ttl set|ip6 hoplimit set' <<<"$ttl"; then
            fail "TTL bypass is disabled but rewrite rules remain; re-run setup-multipath.sh."
        else
            log_pass "TTL/Hop-Limit rewrites disabled."
        fi
    fi

    if ! grep -qxF 'table ip faure_tproxy' <<<"$tables"; then
        if grep -qE "^$PRIO_TPROXY:| lookup $TPROXY_TABLE([[:space:]]|$)" <<<"${RULES:-}"; then
            fail "TProxy policy routing exists but table ip faure_tproxy is missing."
        else
            log_warn "Table ip faure_tproxy absent (TProxy not running); skipping TProxy checks."
        fi
        return 0
    fi
    if ! tproxy=$(nft -y list table ip faure_tproxy); then
        fail "Cannot read table ip faure_tproxy."
        return 1
    fi
    prerouting=$(nft_chain_body prerouting <<<"$tproxy")
    proxy=$(nft_chain_body "$CHAIN_NAME" <<<"$tproxy")
    dns=$(nft_chain_body dstnat <<<"$tproxy")
    check_pattern "$prerouting" 'type filter hook prerouting priority -130;' "TProxy prerouting hook after WAN marking (-130)."
    check_pattern "$prerouting" "iifname \"${LAN_IF//./\\.}\" ip saddr $lan_net_re jump $CHAIN_NAME([[:space:]]|$)" "LAN-scoped TProxy jump."
    check_pattern "$proxy" "meta mark $wan_marks return" "TProxy bypass for WAN-marked replies."
    check_pattern "$proxy" 'fib daddr type local return' "TProxy bypass for router-local destinations."
    check_pattern "$proxy" 'ip daddr @bypass_ipv4 return' "TProxy destination bypass set."
    check_pattern "$proxy" 'meta l4proto \{ tcp, udp \} th dport 53 return' "TCP/UDP DNS bypass before TProxy."
    check_pattern "$proxy" "meta l4proto \\{ tcp, udp \\} tproxy to :$TPROXY_PORT meta mark set $proxy_mark accept" "TCP/UDP TProxy port and mark."
    check_pattern "$dns" 'type nat hook prerouting priority -90;' "DNS redirect after Docker dstnat (-90)."
    check_pattern "$dns" "meta mark $wan_marks return" "DNS bypass for WAN-marked replies."
    check_pattern "$dns" 'ct status dnat return' "DNS bypass for already DNATed connections."
    check_pattern "$dns" "iifname \"${LAN_IF//./\\.}\" ip saddr $lan_net_re meta l4proto \\{ tcp, udp \\} th dport 53 redirect to :$TPROXY_DNS_PORT([[:space:]]|$)" "LAN TCP/UDP DNS redirect to $TPROXY_DNS_PORT."
    check_mark_rule "$PRIO_TPROXY" "$TPROXY_MARK" "$TPROXY_TABLE"
    # Consume the full listing when this report is sourced under pipefail.
    if ip route show table "$TPROXY_TABLE" | grep -E '^local (default|0\.0\.0\.0/0) dev lo([[:space:]]|$)' >/dev/null; then
        log_pass "Table $TPROXY_TABLE has the local delivery route."
    else
        fail "Table $TPROXY_TABLE is missing 'local 0.0.0.0/0 dev lo'."
    fi
}

check_iface() {
    local iface=$1 ip_addr ext_ip
    local TEST_URL="http://connect.rom.miui.com/generate_204" IP_API="http://myip.ipip.net"

    if ! ip link show "$iface" >/dev/null 2>&1; then
        log_warn "Interface $iface does not exist. Skipping."
        return
    fi

    ip_addr=$(get_ip "$iface")
    if [ -z "$ip_addr" ]; then
        log_warn "Interface $iface has no IP address."
        return
    fi

    echo "Testing interface: $iface ($ip_addr)..."

    if curl --interface "$iface" --connect-timeout 3 --max-time 5 -s -o /dev/null "$TEST_URL"; then
        log_pass "$iface can reach Internet."

        ext_ip=$(curl --interface "$iface" --connect-timeout 5 --max-time 8 -s "$IP_API")
        if [ -n "$ext_ip" ]; then
            log_info "External IP via $iface: $ext_ip"
        else
            log_warn "Could not fetch external IP via $iface."
        fi
    else
        fail "$iface CANNOT reach Internet."
    fi
}

main() {
    FAIL_COUNT=0
    require_commands ip nft || return 1
    validate_nft_config || return 1
    validate_ttl_config || return 1
    validate_uint TPROXY_PORT "$TPROXY_PORT" 1 65535 || return 1
    validate_uint TPROXY_DNS_PORT "$TPROXY_DNS_PORT" 1 65535 || return 1
    echo "=============================================="
    echo "Network Configuration Verification"
    echo "=============================================="
    if [ "$(id -u)" -ne 0 ]; then
        log_warn "Not running as root: nftables checks require root privileges."
    fi
    HAS_SECONDARY_UPLINK=0
    if secondary_uplink_enabled; then
        HAS_SECONDARY_UPLINK=1
    fi

    echo ""
    echo "--- 1. Default Route ---"
    local ROUTE_OUTPUT line ip_addr
    if ! ROUTE_OUTPUT=$(ip -4 route show default); then
        fail "Cannot inspect the main IPv4 default route."
    elif [[ $ROUTE_OUTPUT == *nexthop* ]]; then
        log_pass "Multipath default route detected."
    elif [ -n "$ROUTE_OUTPUT" ]; then
        log_pass "Single/failover default route detected."
    else
        fail "No usable default route found."
    fi
    while IFS= read -r line; do
        [ -n "$line" ] && log_info "$line"
    done <<<"$ROUTE_OUTPUT"

    echo ""
    echo "--- 2. Policy Routing Rules ---"
    # Numeric table IDs remain comparable even when rt_tables defines aliases.
    if ! RULES=$(ip -4 -N rule show); then
        fail "Cannot inspect IPv4 policy routing rules."
    fi
    check_mark_rule "$PRIO_MARK1" "$MARK1" "$TABLE1"
    ip_addr=$(get_ip "$IF1")
    if [ -n "$ip_addr" ]; then
        check_rule "$PRIO_SRC1" "$TABLE1" "from[[:space:]]+${ip_addr//./\\.}(/32)?" "Source $ip_addr -> table $TABLE1."
        check_table_default "$TABLE1" "$IF1"
    else
        log_info "Primary uplink has no IPv4 address; skipping its source rule and table $TABLE1 checks."
    fi
    if [ "$HAS_SECONDARY_UPLINK" -eq 1 ]; then
        check_mark_rule "$PRIO_MARK2" "$MARK2" "$TABLE2"
        ip_addr=$(get_ip "$IF2")
        check_rule "$PRIO_SRC2" "$TABLE2" "from[[:space:]]+${ip_addr//./\\.}(/32)?" "Source $ip_addr -> table $TABLE2."
        check_table_default "$TABLE2" "$IF2"
    else
        log_info "Secondary uplink disabled; skipping $MARK2 / table $TABLE2 rule checks."
    fi

    echo ""
    echo "--- 3. Nftables Multipath, TProxy and TTL/Hop-Limit ---"
    check_nftables

    echo ""
    echo "--- 4. Connectivity Test ---"
    if command -v curl >/dev/null 2>&1; then
        check_iface "$IF1"
        if [ "$HAS_SECONDARY_UPLINK" -eq 1 ]; then
            check_iface "$IF2"
        else
            log_info "Secondary uplink disabled; skipping IF2 connectivity test."
        fi
    else
        log_warn "curl not found; skipping connectivity tests."
    fi

    echo ""
    echo "=============================================="
    if [ "$FAIL_COUNT" -gt 0 ]; then
        log_fail "Verification finished with $FAIL_COUNT failure(s)."
        return 1
    fi
    log_pass "Verification finished."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
