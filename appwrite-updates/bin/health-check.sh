#!/bin/bash
# Health check for Appwrite container and services
# Runs alongside update checks and also independently
# Notifies via ntfy if anything is wrong

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

STATE_FILE="${STATE_DIR}/health-state.json"
ISSUES=()
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

# 1. Check if Incus container is running
CONTAINER_STATUS=$(incus info "${CONTAINER_NAME}" 2>/dev/null | grep "^Status:" | awk '{print $2}' || echo "UNKNOWN")
if [[ "$CONTAINER_STATUS" != "RUNNING" ]]; then
    ISSUES+=("Container ${CONTAINER_NAME} is NOT running")

    # Try to start it
    log "Container not running, attempting to start..."
    if incus start "${CONTAINER_NAME}" 2>/dev/null; then
        sleep 30
        RETRY_STATUS=$(incus info "${CONTAINER_NAME}" 2>/dev/null | grep "^Status:" | awk '{print $2}' || echo "UNKNOWN")
        if [[ "$RETRY_STATUS" == "RUNNING" ]]; then
            ISSUES+=("Container was stopped but auto-started successfully")
        else
            ISSUES+=("Container failed to start")
        fi
    else
        ISSUES+=("Failed to start container")
    fi
fi

# 2. Check if Docker daemon is running inside container
if container_healthy; then
    DOCKER_STATUS=$(container_exec "systemctl is-active docker 2>/dev/null || echo 'inactive'")
    if [[ "$DOCKER_STATUS" != "active" ]]; then
        ISSUES+=("Docker daemon is ${DOCKER_STATUS} inside container")
        # Try to restart Docker
        container_exec "systemctl start docker 2>/dev/null" || true
        sleep 10
        DOCKER_STATUS=$(container_exec "systemctl is-active docker 2>/dev/null || echo 'inactive'")
        if [[ "$DOCKER_STATUS" == "active" ]]; then
            ISSUES+=("Docker was restarted successfully")
        else
            ISSUES+=("Docker failed to restart")
        fi
    fi

    # 3. Check Appwrite containers are running (one JSON object per line)
    COMPOSE_STATUS=$(container_exec "cd ${COMPOSE_DIR} && docker compose ps --format json 2>/dev/null" || echo "")
    if [[ -n "$COMPOSE_STATUS" ]]; then
        STOPPED=$(echo "$COMPOSE_STATUS" | jq -r 'select(.State != "running") | .Name' 2>/dev/null | tr '\n' ' ' | xargs)
        if [[ -n "$STOPPED" ]]; then
            ISSUES+=("Stopped Appwrite containers: ${STOPPED}")
            # Try to bring them back up
            container_exec "cd ${COMPOSE_DIR} && docker compose up -d 2>/dev/null" || true
            sleep 15
        fi
    else
        ISSUES+=("Could not query Docker Compose services")
    fi

    # 4. Check Appwrite HTTP endpoint (any HTTP response means it's running)
    # The /v1/health endpoint returns 401 without auth, which still confirms Appwrite is up
    HTTP_CODE=$(container_exec "curl -so /dev/null -w '%{http_code}' http://localhost/v1/health 2>/dev/null" || echo "000")
    if [[ "$HTTP_CODE" == "000" ]]; then
        ISSUES+=("Appwrite HTTP endpoint is not responding (no connection)")
    fi

    # 5. Check disk space inside container
    DISK_USAGE=$(container_exec "df / --output=pcent | tail -1 | tr -d ' %'")
    if [[ "$DISK_USAGE" -gt 90 ]]; then
        ISSUES+=("Disk usage at ${DISK_USAGE}% inside container")
    fi

    # 6. Check Docker disk space
    DOCKER_DISK=$(container_exec "docker system df --format '{{.Size}}' 2>/dev/null | head -1" || echo "unknown")
    # Just log this, don't alert unless we can parse it reliably
fi

# Determine if state changed from last check
PREV_HEALTHY=true
if [[ -f "$STATE_FILE" ]]; then
    PREV_HEALTHY=$(jq -r '.healthy' "$STATE_FILE" 2>/dev/null || echo "true")
fi

CURRENT_HEALTHY=true
if [[ ${#ISSUES[@]} -gt 0 ]]; then
    CURRENT_HEALTHY=false
fi

# Save current state
jq -n --argjson healthy "$CURRENT_HEALTHY" --arg ts "$TIMESTAMP" \
    --argjson issues "$(printf '%s\n' "${ISSUES[@]:-}" | jq -R . | jq -s .)" \
    '{healthy: $healthy, timestamp: $ts, issues: $issues}' > "$STATE_FILE"

# Only notify on state change or if there are issues
if [[ "$CURRENT_HEALTHY" == "false" ]]; then
    ISSUE_TEXT=$(printf '%s\n' "${ISSUES[@]}")
    notify "Appwrite Health Issue" "${ISSUE_TEXT}" "high" "warning,server"
    log "Health issues detected: ${ISSUE_TEXT}"
elif [[ "$PREV_HEALTHY" == "false" && "$CURRENT_HEALTHY" == "true" ]]; then
    notify "Appwrite Recovered" "All health checks passing again." "default" "white_check_mark"
    log "Health recovered"
fi

# Output for use by other scripts
echo "$CURRENT_HEALTHY"
