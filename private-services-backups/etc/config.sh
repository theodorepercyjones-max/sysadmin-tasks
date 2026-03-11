#!/bin/bash
# Private Services Backup - Shared Configuration

CONTAINER_NAME="private-services"
source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"
BASE_DIR="/home/theo/sysadmin-tasks/private-services-backups"
LOG_DIR="${BASE_DIR}/logs"
STATE_DIR="${BASE_DIR}/state"

# Notification helper
notify() {
    local title="$1"
    local message="$2"
    local priority="${3:-default}"
    local tags="${4:-}"

    curl -sf \
        -H "Title: ${title}" \
        -H "Priority: ${priority}" \
        -H "Tags: ${tags}" \
        -d "${message}" \
        "${NTFY_URL}" >/dev/null 2>&1
}

# Run command inside the container
container_exec() {
    incus exec "${CONTAINER_NAME}" -- bash -c "$1"
}

# Check if container is running
container_healthy() {
    incus exec "${CONTAINER_NAME}" -- true 2>/dev/null
}

# Timestamp for logs
timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log() {
    echo "[$(timestamp)] $*"
}
