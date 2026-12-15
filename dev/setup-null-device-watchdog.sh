#!/usr/bin/env bash
# Kind nodes share one kernel. Each SBR agent needs a watchdog it can open concurrently.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

CLUSTER_NAME="${MEDIK8S_CLUSTER_NAME:-medik8s-dev}"

nodes=$(KIND_EXPERIMENTAL_PROVIDER="$CONTAINER_TOOL" kind get nodes --name "$CLUSTER_NAME")
for node in $nodes; do
    echo "Setting up the simulated watchdog on $node"
    # A restart loses /dev and the sysfs mount. Restore both before any agent Pod starts.
    "$CONTAINER_TOOL" exec -i "$node" sh -ec '
        helper=/usr/local/sbin/medik8s-null-watchdog
        cat > "$helper"
        chmod 0755 "$helper"
        printf "[Service]\nExecStartPre=%s\n" "$helper" > /etc/systemd/system/kubelet.service.d/20-medik8s-watchdog.conf
        systemctl daemon-reload
        "$helper"
    ' < "$SCRIPT_DIR/kind-null-watchdog.sh"
done
