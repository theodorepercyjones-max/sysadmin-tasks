#!/bin/bash
# Health check for media-server container
# Checks: container running, Jellyfin responding, Docker/Transmission running, disk usage
# Runs every 30 minutes via cron

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

HEALTH_STATE="${STATE_DIR}/health-state.json"
HEALTH_LOG="${LOG_DIR}/health.log"
ALL_HEALTHY=true
ISSUES=""

# Load previous state to avoid notification spam
PREV_STATE=""
if [[ -f "$HEALTH_STATE" ]]; then
    PREV_STATE=$(cat "$HEALTH_STATE")
fi

check_changed() {
    local key="$1"
    local current="$2"
    local prev
    prev=$(echo "$PREV_STATE" | jq -r --arg k "$key" '.[$k] // "unknown"' 2>/dev/null || echo "unknown")
    [[ "$prev" != "$current" ]]
}

# ---- Check 1: Container running ----
CONTAINER_STATUS=$(incus info "${CONTAINER_NAME}" 2>/dev/null | grep "^Status:" | awk '{print $2}' || echo "UNKNOWN")
if [[ "$CONTAINER_STATUS" != "RUNNING" ]]; then
    ALL_HEALTHY=false
    ISSUES="${ISSUES}Container not running (${CONTAINER_STATUS}). "
    # Try to start it
    log "Container not running - attempting start" >> "$HEALTH_LOG"
    incus start "${CONTAINER_NAME}" 2>/dev/null || true
    sleep 5
    CONTAINER_STATUS=$(incus info "${CONTAINER_NAME}" 2>/dev/null | grep "^Status:" | awk '{print $2}' || echo "UNKNOWN")
    if [[ "$CONTAINER_STATUS" == "RUNNING" ]]; then
        ISSUES="${ISSUES}Auto-started successfully. "
    fi
fi

if [[ "$CONTAINER_STATUS" == "RUNNING" ]]; then
    # ---- Check 2: Jellyfin responding ----
    JF_STATUS=$(container_exec "curl -so /dev/null -w '%{http_code}' '${JELLYFIN_URL}/System/Info?api_key=${JELLYFIN_API_KEY}'" 2>/dev/null || echo "000")
    if [[ "$JF_STATUS" == "000" ]]; then
        ALL_HEALTHY=false
        ISSUES="${ISSUES}Jellyfin not responding. "
        # Try to restart Jellyfin
        log "Jellyfin not responding - attempting restart" >> "$HEALTH_LOG"
        container_exec "systemctl restart jellyfin" 2>/dev/null || true
    fi

    # ---- Check 3: Docker running ----
    DOCKER_STATUS=$(container_exec "systemctl is-active docker" 2>/dev/null || echo "inactive")
    if [[ "$DOCKER_STATUS" != "active" ]]; then
        ALL_HEALTHY=false
        ISSUES="${ISSUES}Docker not running. "
        container_exec "systemctl start docker" 2>/dev/null || true
    fi

    # ---- Check 4: Transmission container ----
    TRANSMISSION_STATUS=$(container_exec "docker ps --filter name=transmission-vpn --format '{{.Status}}'" 2>/dev/null || echo "")
    if [[ -z "$TRANSMISSION_STATUS" || "$TRANSMISSION_STATUS" != *"Up"* ]]; then
        ALL_HEALTHY=false
        ISSUES="${ISSUES}Transmission container not running. "
        container_exec "cd /opt && docker compose up -d" 2>/dev/null || true
    fi

    # ---- Check 5: Tailscale ----
    TS_STATUS=$(container_exec "tailscale status --json 2>/dev/null" | jq -r '.BackendState' 2>/dev/null || echo "unknown")
    if [[ "$TS_STATUS" != "Running" ]]; then
        ALL_HEALTHY=false
        ISSUES="${ISSUES}Tailscale not running (${TS_STATUS}). "
    fi

    # ---- Check 6: Disk usage ----
    DISK_PCT=$(container_exec "df / --output=pcent | tail -1 | tr -d ' %'" 2>/dev/null || echo "0")
    if [[ "$DISK_PCT" -gt 90 ]]; then
        ALL_HEALTHY=false
        ISSUES="${ISSUES}Disk usage at ${DISK_PCT}%. "
    fi
fi

# Save current state
CURRENT_STATE=$(jq -n \
    --arg container "$CONTAINER_STATUS" \
    --arg jellyfin "${JF_STATUS:-000}" \
    --arg docker "${DOCKER_STATUS:-unknown}" \
    --arg transmission "${TRANSMISSION_STATUS:-unknown}" \
    --arg tailscale "${TS_STATUS:-unknown}" \
    --arg disk "${DISK_PCT:-0}" \
    --argjson healthy "$ALL_HEALTHY" \
    --arg issues "$ISSUES" \
    '{container: $container, jellyfin: $jellyfin, docker: $docker, transmission: $transmission, tailscale: $tailscale, disk: $disk, healthy: $healthy, issues: $issues}')

echo "$CURRENT_STATE" > "$HEALTH_STATE"

# Only notify on state change
PREV_HEALTHY=$(echo "$PREV_STATE" | jq -r '.healthy // "true"' 2>/dev/null || echo "true")

if [[ "$ALL_HEALTHY" == "false" && "$PREV_HEALTHY" != "false" ]]; then
    notify "Media Server: Health Issue" "$ISSUES" "high" "warning"
    log "Health issue detected: ${ISSUES}" >> "$HEALTH_LOG"
elif [[ "$ALL_HEALTHY" == "true" && "$PREV_HEALTHY" == "false" ]]; then
    notify "Media Server: Recovered" "All services healthy again" "default" "white_check_mark"
    log "Health recovered" >> "$HEALTH_LOG"
fi

echo "$ALL_HEALTHY"
