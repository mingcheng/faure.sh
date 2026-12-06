#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# Monitor uplink status and update multipath routing.
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: monitor-uplink.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2025-12-27 22:40:47
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-06
##

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

# 0 = repair needed, 1 = healthy, 2 = inspection failed.
routing_needs_restore() {
    local has_secondary=$1 status routes
    if nft_table_exists inet faure_multipath; then
        :
    else
        status=$?
        [ "$status" -eq 1 ] || return 2
        log_warn "Table inet faure_multipath is missing."
        return 0
    fi

    if uplink_needs_restore "$IF1" "$TABLE1" \
        || { [ "$has_secondary" -eq 1 ] && uplink_needs_restore "$IF2" "$TABLE2"; }; then
        return 0
    fi
    if ! routes=$(ip -4 route show default); then
        log_error "Cannot inspect the main default route."
        return 2
    fi
    if ! grep -q '^default' <<<"$routes"; then
        log_warn "The main IPv4 default route is missing."
        return 0
    fi
    return 1
}

ensure_tproxy_started() {
    local enabled status action=start
    if ! enabled=$(systemctl is-enabled tproxy-routing.service); then
        case "$enabled" in
            disabled | masked | masked-runtime)
                log_info "TProxy is $enabled; leaving it unchanged."
                return 0
                ;;
            *)
                log_error "Cannot determine whether tproxy-routing.service is enabled."
                return 1
                ;;
        esac
    fi
    if systemctl is-active --quiet tproxy-routing.service; then
        # RemainAfterExit can stay active after a firewall reload erased our table.
        if nft_table_exists ip faure_tproxy; then
            return 0
        else
            status=$?
            [ "$status" -eq 1 ] || return 1
            action=restart
        fi
    fi
    log_warn "TProxy needs recovery; running systemctl $action tproxy-routing.service..."
    if ! systemctl "$action" tproxy-routing.service; then
        log_error "tproxy-routing.service failed to $action; the next monitor run will retry."
        return 1
    fi
}

# Reapply routing once; retry TProxy independently of the persisted uplink
# state, which may already have been updated by a successful multipath setup.
trigger_restart() {
    log_warn "Reapplying routing (reason: $1)..."
    if ! systemctl restart multipath-routing.service; then
        log_error "multipath-routing.service failed; see journalctl -u multipath-routing.service."
        return 1
    fi
    ensure_tproxy_started
}

# --- Main ------------------------------------------------------------------
main() {
    require_root || return 1
    require_commands nft ip ping timeout systemctl || return 1
    validate_nft_config || return 1

    local RESTART_REASON="" HAS_SECONDARY_UPLINK=0
    local GW1 GW2="" STATUS1=0 STATUS2=0 NEW_STATE OLD_STATE="" status
    if secondary_uplink_enabled; then
        HAS_SECONDARY_UPLINK=1
    fi

    if routing_needs_restore "$HAS_SECONDARY_UPLINK"; then
        RESTART_REASON="missing/broken routing or nftables state"
    else
        status=$?
        [ "$status" -eq 1 ] || return 1
    fi

    GW1=$(get_gateway "$IF1" "$TABLE1")
    if [ -n "$(get_ip "$IF1")" ] && [ -n "$GW1" ] && check_connectivity "$IF1" "$GW1"; then
        STATUS1=1
    fi
    log_info "Interface $IF1 (GW: ${GW1:-?}): $([ "$STATUS1" -eq 1 ] && echo UP || echo DOWN)"

    if [ "$HAS_SECONDARY_UPLINK" -eq 1 ]; then
        GW2=$(get_gateway "$IF2" "$TABLE2")
        if [ -n "$GW2" ] && check_connectivity "$IF2" "$GW2"; then
            STATUS2=1
        fi
        log_info "Interface $IF2 (GW: ${GW2:-?}): $([ "$STATUS2" -eq 1 ] && echo UP || echo DOWN)"
    fi

    NEW_STATE=$(uplink_state "$STATUS1" "$STATUS2")
    if [ -f "$UPLINK_STATE_FILE" ]; then
        OLD_STATE=$(cat "$UPLINK_STATE_FILE")
    fi

    # Only setup-multipath.sh records state, after applying routing.
    if [ "$NEW_STATE" != "$OLD_STATE" ] && [ -z "$RESTART_REASON" ]; then
        RESTART_REASON="state ${OLD_STATE:-<none>} -> $NEW_STATE"
    fi

    if [ -n "$RESTART_REASON" ]; then
        trigger_restart "$RESTART_REASON"
    else
        log_info "State unchanged ($NEW_STATE); checking TProxy service."
        ensure_tproxy_started
    fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main
fi
