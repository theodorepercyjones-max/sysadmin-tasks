#!/bin/bash
# Apply Ubuntu package updates inside the container
# Args: $1 = mode (immediate | immediate-with-restart | schedule)
#        $2 = space-separated package names

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

MODE="$1"
shift
PACKAGES="$*"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

if [[ -z "$PACKAGES" ]]; then
    log "No packages specified"
    exit 0
fi

case "$MODE" in
    immediate)
        log "Installing packages immediately (no restart): ${PACKAGES}"
        OUTPUT=$(container_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade ${PACKAGES} 2>&1") || {
            log "Package install failed: ${OUTPUT}"
            notify "Update Failed" "Failed to install packages: ${PACKAGES}\n${OUTPUT}" "high" "warning"
            exit 1
        }

        # Record action
        jq -n --arg ts "$TIMESTAMP" --arg mode "$MODE" --arg pkgs "$PACKAGES" --arg out "$OUTPUT" \
            '{timestamp: $ts, mode: $mode, packages: ($pkgs | split(" ")), result: "success", output: $out}' \
            > "${ACTIONS_DIR}/ubuntu-${TIMESTAMP}.json"

        notify "Updates Installed" "Installed Ubuntu packages: ${PACKAGES}" "default" "white_check_mark"
        log "Packages installed successfully"
        ;;

    immediate-with-restart)
        log "Installing critical packages with container restart: ${PACKAGES}"
        OUTPUT=$(container_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade ${PACKAGES} 2>&1") || {
            log "Package install failed: ${OUTPUT}"
            notify "Update Failed" "Failed to install critical packages: ${PACKAGES}\n${OUTPUT}" "high" "warning"
            exit 1
        }

        notify "Critical Updates Installed" "Installed critical packages: ${PACKAGES}. Restarting container..." "high" "rotating_light"

        log "Restarting container..."
        incus restart "${CONTAINER_NAME}"

        # Wait for container and Docker services to come back
        log "Waiting for services to recover..."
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

        if $HEALTHY; then
            notify "Container Restarted" "Container restarted successfully after critical updates. Appwrite health check passed." "default" "white_check_mark"
            log "Container restarted, health check passed"
        else
            notify "HEALTH CHECK FAILED" "Container restarted after critical updates but Appwrite health check is failing! Manual intervention may be needed." "urgent" "skull"
            log "WARNING: Health check failed after restart"
        fi

        jq -n --arg ts "$TIMESTAMP" --arg mode "$MODE" --arg pkgs "$PACKAGES" --argjson healthy "$HEALTHY" \
            '{timestamp: $ts, mode: $mode, packages: ($pkgs | split(" ")), result: (if $healthy then "success" else "health_check_failed" end), restarted: true}' \
            > "${ACTIONS_DIR}/ubuntu-${TIMESTAMP}.json"
        ;;

    schedule)
        log "Scheduling packages for 5 AM install: ${PACKAGES}"

        # Read existing pending or create new
        PENDING_FILE="${STATE_DIR}/pending-reboot.json"
        if [[ -f "$PENDING_FILE" ]]; then
            EXISTING=$(cat "$PENDING_FILE")
            NEW_PKGS=$(echo "$EXISTING" | jq --arg pkgs "$PACKAGES" '.packages += ($pkgs | split(" ")) | .packages |= unique')
            echo "$NEW_PKGS" > "$PENDING_FILE"
        else
            jq -n --arg ts "$TIMESTAMP" --arg pkgs "$PACKAGES" \
                '{scheduled_time: "05:00", packages: ($pkgs | split(" ")), scheduled_at: $ts}' \
                > "$PENDING_FILE"
        fi

        notify "Updates Scheduled" "Non-critical reboot-needed packages scheduled for 5:00 AM: ${PACKAGES}" "default" "clock3"
        log "Packages added to pending-reboot.json"
        ;;

    *)
        log "Unknown mode: ${MODE}"
        exit 1
        ;;
esac
