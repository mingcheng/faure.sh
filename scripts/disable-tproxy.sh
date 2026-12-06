#!/usr/bin/env bash
# Copyright (c) 2026 mingcheng <mingcheng@apache.org>
#
# Disable TPROXY firewall rules and policy routing installed by setup-tproxy.sh.
#
# This source code is licensed under the MIT License,
# which is located in the LICENSE file in the source tree's root directory.
#
# File: disable-tproxy.sh
# Author: mingcheng <mingcheng@apache.org>
# File Created: 2026-12-05 23:00:00
#
# Modified By: mingcheng <mingcheng@apache.org>
# Last Modified: 2026-12-05 23:00:00
##
#
# Docker compatibility notes:
#  * Never flushes builtin iptables chains.
#  * Removes only the namespaced $CHAIN_NAME chain, our PREROUTING jump, the
#    tagged/scoped LAN DNS REDIRECT rules, and the $TPROXY_TABLE policy rules.

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

usage() {
    cat <<'EOF'
Usage: disable-tproxy.sh [-h|--help]

Remove TPROXY iptables chains, DNS redirect rules, policy routing rules, and
the TPROXY routing table installed by setup-tproxy.sh.
EOF
}

disable_tproxy() {
    cleanup_tproxy_firewall
}

main() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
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

    log_info "Disabling TPROXY firewall and routing rules..."
    disable_tproxy
    log_info "TPROXY disabled successfully."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
