#!/bin/bash
# Execute deferred reboot-needed updates (runs at 5 AM via cron)
# Also handles pending container restarts

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

PENDING_FILE="${STATE_DIR}/pending-reboot.json"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

if [[ ! -f "$PENDING_FILE" ]]; then
    exit 0
fi

PACKAGES=$(jq -r '.packages | join(" ")' "$PENDING_FILE")
if [[ -z "$PACKAGES" || "$PACKAGES" == "null" ]]; then
    rm -f "$PENDING_FILE"
    exit 0
fi

log "Executing scheduled maintenance: installing ${PACKAGES} and restarting container"
notify "Scheduled Maintenance Starting" "Installing deferred updates: ${PACKAGES}\nContainer will restart." "default" "wrench"

# Install packages
OUTPUT=$(container_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade ${PACKAGES} 2>&1") || {
    log "Scheduled package install failed: ${OUTPUT}"
    notify "Scheduled Update Failed" "Failed to install deferred packages: ${PACKAGES}\n${OUTPUT}" "high" "warning"
    # Move pending file to actions as failed
    mv "$PENDING_FILE" "${ACTIONS_DIR}/scheduled-failed-${TIMESTAMP}.json"
    exit 1
}

# Restart container
log "Restarting container..."
incus restart "${CONTAINER_NAME}"
sleep 45

# Health check
HEALTHY=false
for i in $(seq 1 12); do
    HTTP_CODE=$(container_exec "curl -so /dev/null -w '%{http_code}' http://localhost/v1/health 2>/dev/null" || echo "000")
    if [[ "$HTTP_CODE" != "000" ]]; then
        HEALTHY=true
        break
    fi
    sleep 10
done

# Record and notify
if $HEALTHY; then
    notify "Scheduled Maintenance Complete" "Packages installed: ${PACKAGES}\nContainer restarted. Appwrite health check passed." "default" "white_check_mark"
    log "Scheduled maintenance complete, health check passed"
else
    notify "MAINTENANCE WARNING" "Packages installed: ${PACKAGES}\nContainer restarted but Appwrite health check FAILED. Manual intervention may be needed." "urgent" "skull"
    log "WARNING: Health check failed after scheduled maintenance"
fi

# Archive the pending file
jq --arg ts "$TIMESTAMP" --argjson healthy "$HEALTHY" --arg output "$OUTPUT" \
    '. + {completed_at: $ts, healthy: $healthy, install_output: $output}' \
    "$PENDING_FILE" > "${ACTIONS_DIR}/scheduled-${TIMESTAMP}.json"
rm -f "$PENDING_FILE"
