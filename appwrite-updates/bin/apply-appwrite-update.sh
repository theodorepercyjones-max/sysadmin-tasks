#!/bin/bash
# Apply Appwrite Docker stack updates
# Auto-applies safe tag re-pulls (same pinned tag, no manual intervention).
# Notifies only for major version bumps, coupled images, and manual-intervention updates.
#
# Args: $1 = analysis JSON file path

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

ANALYSIS_FILE="$1"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

# Read Appwrite-specific analysis
APPWRITE_UPDATES=$(jq '.appwrite' "$ANALYSIS_FILE")
UPDATE_COUNT=$(echo "$APPWRITE_UPDATES" | jq 'length')

if [[ "$UPDATE_COUNT" == "0" ]]; then
    log "No Appwrite updates to process"
    exit 0
fi

# Process each image update
echo "$APPWRITE_UPDATES" | jq -c '.[]' | while read -r update; do
    image=$(echo "$update" | jq -r '.image')
    manual=$(echo "$update" | jq -r '.manual_intervention')
    critical=$(echo "$update" | jq -r '.critical')
    reason=$(echo "$update" | jq -r '.reason')
    migration=$(echo "$update" | jq -r '.migration_notes')

    if [[ "$manual" == "true" ]]; then
        log "Appwrite update for ${image} requires manual intervention - notifying only"
        notify "Appwrite Update Needs Manual Action" \
            "Image: ${image}\nReason: ${reason}\nMigration notes: ${migration}\n\nDo NOT auto-update. Review the changelog and migration guide before proceeding." \
            "high" "warning"

        jq -n --arg ts "$TIMESTAMP" --arg img "$image" --arg reason "$reason" --arg migration "$migration" \
            '{timestamp: $ts, image: $img, action: "notify_only", reason: $reason, migration_notes: $migration}' \
            > "${ACTIONS_DIR}/appwrite-manual-${TIMESTAMP}-${image//\//_}.json"
        continue
    fi

    # Auto-apply safe tag re-pulls: migration_notes has docker pull commands,
    # no manual intervention needed. These are patch updates within a pinned tag
    # (e.g., traefik:2.11 getting security backports, redis:7.2-alpine, mariadb:10.11).
    if [[ "$manual" == "false" && -n "$migration" && "$migration" != "null" ]]; then
        log "Auto-applying tag re-pull for ${image}: ${reason}"

        APPLY_OK=true

        # Pull the image inside the container
        # Extract the docker pull target from migration_notes (e.g., "docker pull traefik:2.11")
        pull_target=$(echo "$migration" | grep -oP 'docker pull \K[^ ]+' | head -1)
        if [[ -n "$pull_target" ]]; then
            log "Pulling ${pull_target}..."
            if ! container_exec "docker pull ${pull_target}" >/dev/null 2>&1; then
                log "Failed to pull ${pull_target}"
                APPLY_OK=false
            fi
        fi

        # Extract the service name from migration_notes (e.g., "docker compose up -d redis")
        service_name=$(echo "$migration" | grep -oP 'docker compose up -d \K[^ ]+' | head -1)
        if [[ "$APPLY_OK" == "true" && -n "$service_name" ]]; then
            log "Recreating ${service_name}..."
            if ! container_exec "cd ${COMPOSE_DIR} && docker compose up -d ${service_name}" >/dev/null 2>&1; then
                log "Failed to recreate ${service_name}"
                APPLY_OK=false
            fi
        fi

        if [[ "$APPLY_OK" == "true" && -n "$pull_target" ]]; then
            log "Successfully applied tag re-pull for ${image}"

            # Verify health after update
            sleep 5
            if container_healthy; then
                log "Health check passed after updating ${image}"
            else
                log "WARNING: Health check failed after updating ${image}"
                notify "Appwrite Health Issue After Update" \
                    "Image ${image} was updated but health check is failing.\nPlease investigate." \
                    "urgent" "rotating_light"
            fi

            if [[ "$critical" == "true" ]]; then
                notify "Critical Appwrite Update Applied" \
                    "Image: ${image}\nAction: Auto-applied tag re-pull\nReason: ${reason}" \
                    "high" "white_check_mark"
            fi

            jq -n --arg ts "$TIMESTAMP" --arg img "$image" --arg reason "$reason" \
                --argjson critical "$critical" --arg pull "$pull_target" \
                '{timestamp: $ts, image: $img, action: "auto_applied", critical: $critical, pull_target: $pull, reason: $reason}' \
                > "${ACTIONS_DIR}/appwrite-applied-${TIMESTAMP}-${image//\//_}.json"
            continue
        fi

        # If auto-apply failed, fall through to notification
        log "Auto-apply failed for ${image}, falling back to notification"
    fi

    # Notify-only for everything else (coupled images, no migration notes, or failed auto-apply)
    if [[ "$critical" == "true" ]]; then
        notify "CRITICAL Appwrite Update Available" \
            "Image: ${image}\nReason: ${reason}\n\nAuto-apply was not possible. Please update manually." \
            "urgent" "rotating_light"
    elif [[ -n "$reason" && "$reason" != "null" ]]; then
        # Only notify if there's something actionable (skip coupled/held-back images with empty migration notes)
        if [[ -n "$migration" && "$migration" != "null" ]]; then
            notify "Appwrite Update Available" \
                "Image: ${image}\nReason: ${reason}\n\nReview and update manually when convenient." \
                "default" "package"
        fi
    fi

    jq -n --arg ts "$TIMESTAMP" --arg img "$image" --arg reason "$reason" --argjson critical "$critical" \
        '{timestamp: $ts, image: $img, action: "notify_only", critical: $critical, reason: $reason}' \
        > "${ACTIONS_DIR}/appwrite-notify-${TIMESTAMP}-${image//\//_}.json"
done
