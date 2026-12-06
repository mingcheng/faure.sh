#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# Disable all faure.sh network customizations (systemd units, TPROXY,
# multipath routing, TTL bypass, and traffic-limit blocks) and restore the
# default network configuration.
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: disable-network.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2026-12-05 23:00:00
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-05 23:00:00
##

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

usage() {
    cat <<'EOF'
Usage: disable-network.sh [options]

Disable faure.sh routing and firewall rules and restore the default network
configuration without removing installed files or /etc/faure/config.sh.

Options:
  --keep-enabled   Stop active faure.sh systemd units without disabling them at boot
  --no-systemd     Do not stop or disable systemd units
  --no-netplan     Skip running 'netplan apply' when restoring default routes
  -h, --help       Show this help message
EOF
}

# Stop (and optionally disable) faure.sh systemd units so monitor-uplink.timer
# or a reboot does not re-apply custom routing/firewall rules.
# Usage: stop_faure_services <disable_units: 0|1>
stop_faure_services() {
    local disable_units=${1:-1}
    local unit state
    # Stop the timer first so it cannot launch monitor-uplink while tearing down.
    local -a stop_units=(
        "monitor-uplink.timer"
        "monitor-uplink.service"
        "tproxy-routing.service"
        "multipath-routing.service"
    )
    # monitor-uplink.service has no [Install] section, so only the units below
    # are enabled/disabled.
    local -a disable_list=(
        "monitor-uplink.timer"
        "tproxy-routing.service"
        "multipath-routing.service"
    )

    if ! command -v systemctl >/dev/null 2>&1 || ! systemctl show-environment >/dev/null 2>&1; then
        log_info "systemd is not available; skipping unit stop/disable."
        return 0
    fi

    for unit in "${stop_units[@]}"; do
        state=$(systemctl is-active "$unit" 2>/dev/null || true)
        case "$state" in
            active | activating | reloading)
                log_info "Stopping $unit..."
                systemctl stop "$unit"
                ;;
        esac
    done

    if [ "$disable_units" -eq 1 ]; then
        for unit in "${disable_list[@]}"; do
            if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
                log_info "Disabling $unit..."
                systemctl disable "$unit"
            fi
        done
    fi
}

clear_uplink_traffic_blocks() {
    clear_traffic_limit_block "$IF1"
    if secondary_uplink_configured; then
        clear_traffic_limit_block "$IF2"
    fi
}

main() {
    local manage_systemd=1 disable_units=1 use_netplan=1

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --keep-enabled)
                disable_units=0
                ;;
            --no-systemd)
                manage_systemd=0
                ;;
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

    log_info "Disabling faure.sh network configuration..."

    if [ "$manage_systemd" -eq 1 ]; then
        stop_faure_services "$disable_units"
    fi

    "$SCRIPT_DIR/disable-tproxy.sh"

    if [ "$use_netplan" -eq 0 ]; then
        "$SCRIPT_DIR/disable-multipath.sh" --no-netplan
    else
        "$SCRIPT_DIR/disable-multipath.sh"
    fi

    clear_uplink_traffic_blocks

    log_info "Default network configuration restored."
    log_info "Note: /etc/sysctl.d/ tunings and /etc/faure/config.sh were preserved."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
