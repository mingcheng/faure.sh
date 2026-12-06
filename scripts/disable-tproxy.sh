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
# Last Modified: 2026-12-06
##
#
# Removes only table ip faure_tproxy and the TPROXY_TABLE policy routing.

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=utils.sh
source "$SCRIPT_DIR/utils.sh"

usage() {
    cat <<'EOF'
Usage: disable-tproxy.sh [-h|--help]

Remove the TPROXY nftables table, DNS redirects, policy routing rules, and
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

    require_root || return 1
    require_commands nft ip || return 1

    log_info "Disabling TPROXY firewall and routing rules..."
    disable_tproxy || return 1
    log_info "TPROXY disabled successfully."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
