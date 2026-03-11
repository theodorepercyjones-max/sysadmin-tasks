#!/bin/bash
# Media Server Update Manager - Shared Configuration

CONTAINER_NAME="media-server-new"
source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"
COMPOSE_PATH="/opt/docker-compose.yml"
BASE_DIR="/home/theo/sysadmin-tasks/media-server-updates"
LOG_DIR="${BASE_DIR}/logs"
STATE_DIR="${BASE_DIR}/state"
ANALYSIS_DIR="${LOG_DIR}/analysis"
ACTIONS_DIR="${LOG_DIR}/actions"
CLAUDE_BIN="/home/theo/.local/bin/claude"
JELLYFIN_URL="http://localhost:8096"

# Packages that typically require a container restart
REBOOT_PACKAGES="libc6 libsystemd0 systemd dbus libdbus-1-3 libgnutls30 openssl libssl3 jellyfin-server jellyfin-web tailscale"

# Auth: Uses Claude Max subscription via OAuth (no API key billing)
CLAUDE_MAX_BUDGET="0.50"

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
