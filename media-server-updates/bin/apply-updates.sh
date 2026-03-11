#!/bin/bash
# Apply updates to media server with session awareness
# Args: $1 = analysis JSON file
# Checks Jellyfin sessions before applying non-critical restart-needed updates

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

ANALYSIS_FILE="$1"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

# Categorize Ubuntu packages
IMMEDIATE_PKGS=""
CRITICAL_RESTART_PKGS=""
SESSION_CHECK_PKGS=""

while IFS= read -r pkg_info; do
    [[ -z "$pkg_info" ]] && continue
    pkg_name=$(echo "$pkg_info" | jq -r '.package')
    critical=$(echo "$pkg_info" | jq -r '.critical')
    restart=$(echo "$pkg_info" | jq -r '.restart_needed')

    if [[ "$restart" == "true" ]]; then
        if [[ "$critical" == "true" ]]; then
            CRITICAL_RESTART_PKGS="${CRITICAL_RESTART_PKGS} ${pkg_name}"
        else
            SESSION_CHECK_PKGS="${SESSION_CHECK_PKGS} ${pkg_name}"
        fi
    else
        IMMEDIATE_PKGS="${IMMEDIATE_PKGS} ${pkg_name}"
    fi
done < <(jq -c '.ubuntu[]' "$ANALYSIS_FILE" 2>/dev/null)

# Categorize Docker images
CRITICAL_DOCKER=""
SESSION_CHECK_DOCKER=""

while IFS= read -r img_info; do
    [[ -z "$img_info" ]] && continue
    img_name=$(echo "$img_info" | jq -r '.image')
    critical=$(echo "$img_info" | jq -r '.critical')
    restart=$(echo "$img_info" | jq -r '.restart_needed')

    if [[ "$critical" == "true" ]]; then
        CRITICAL_DOCKER="${CRITICAL_DOCKER} ${img_name}"
    else
        SESSION_CHECK_DOCKER="${SESSION_CHECK_DOCKER} ${img_name}"
    fi
done < <(jq -c '.docker[]' "$ANALYSIS_FILE" 2>/dev/null)

IMMEDIATE_PKGS=$(echo "$IMMEDIATE_PKGS" | xargs)
CRITICAL_RESTART_PKGS=$(echo "$CRITICAL_RESTART_PKGS" | xargs)
SESSION_CHECK_PKGS=$(echo "$SESSION_CHECK_PKGS" | xargs)
CRITICAL_DOCKER=$(echo "$CRITICAL_DOCKER" | xargs)
SESSION_CHECK_DOCKER=$(echo "$SESSION_CHECK_DOCKER" | xargs)

# Function: install Ubuntu packages without restart
install_packages() {
    local pkgs="$1"
    local label="$2"
    log "Installing ${label}: ${pkgs}"
    if container_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y ${pkgs}" >/dev/null 2>&1; then
        log "Successfully installed: ${pkgs}"
        echo "{\"timestamp\": \"${TIMESTAMP}\", \"action\": \"${label}\", \"packages\": \"${pkgs}\", \"result\": \"success\"}" \
            > "${ACTIONS_DIR}/${TIMESTAMP}-${label}.json"
        notify "Media Server: ${label}" "Installed: ${pkgs}" "default" "package"
        return 0
    else
        log "Failed to install: ${pkgs}"
        notify "Media Server: Install Failed" "Failed to install ${label}: ${pkgs}" "high" "warning"
        return 1
    fi
}

# Function: install packages and restart container
install_and_restart() {
    local pkgs="$1"
    local label="$2"
    log "Installing ${label} with restart: ${pkgs}"
    container_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y ${pkgs}" >/dev/null 2>&1 || true
    log "Restarting container..."
    incus restart "${CONTAINER_NAME}"

    # Wait for container to come back
    local attempts=0
    while [[ $attempts -lt 12 ]]; do
        sleep 10
        if container_healthy; then
            # Check Jellyfin is responding
            local http_code
            http_code=$(container_exec "curl -so /dev/null -w '%{http_code}' '${JELLYFIN_URL}/System/Info?api_key=${JELLYFIN_API_KEY}'" 2>/dev/null || echo "000")
            if [[ "$http_code" != "000" ]]; then
                log "Container healthy after restart, Jellyfin responding (HTTP ${http_code})"
                echo "{\"timestamp\": \"${TIMESTAMP}\", \"action\": \"${label}\", \"packages\": \"${pkgs}\", \"result\": \"success\", \"restarted\": true}" \
                    > "${ACTIONS_DIR}/${TIMESTAMP}-${label}.json"
                notify "Media Server: ${label}" "Installed and restarted: ${pkgs}\nJellyfin back up (HTTP ${http_code})" "default" "package"
                return 0
            fi
        fi
        attempts=$((attempts + 1))
    done
    log "Container did not recover after restart"
    notify "Media Server: Restart Problem" "Container restarted for ${pkgs} but Jellyfin not responding after 2 minutes" "urgent" "warning"
    return 1
}

# Function: pull and restart Docker images
update_docker_image() {
    local image="$1"
    local label="$2"
    log "Pulling latest image: ${image}"
    container_exec "docker pull ${image}" >/dev/null 2>&1 || {
        notify "Media Server: Docker Pull Failed" "Failed to pull ${image}" "high" "warning"
        return 1
    }
    log "Recreating container with new image..."
    container_exec "cd /opt && docker compose up -d" >/dev/null 2>&1 || {
        notify "Media Server: Docker Compose Failed" "Failed to recreate containers after pulling ${image}" "high" "warning"
        return 1
    }
    echo "{\"timestamp\": \"${TIMESTAMP}\", \"action\": \"${label}\", \"image\": \"${image}\", \"result\": \"success\"}" \
        > "${ACTIONS_DIR}/${TIMESTAMP}-docker-${label}.json"
    notify "Media Server: Docker Updated" "Updated: ${image}" "default" "package"
}

# ---- Apply immediate (no restart) packages ----
if [[ -n "$IMMEDIATE_PKGS" ]]; then
    install_packages "$IMMEDIATE_PKGS" "immediate"
fi

# ---- Apply critical restart packages immediately ----
if [[ -n "$CRITICAL_RESTART_PKGS" ]]; then
    install_and_restart "$CRITICAL_RESTART_PKGS" "critical-restart"
fi

# ---- Apply critical Docker updates immediately ----
if [[ -n "$CRITICAL_DOCKER" ]]; then
    for img in $CRITICAL_DOCKER; do
        update_docker_image "$img" "critical"
    done
fi

# ---- Session-aware updates (non-critical, need restart) ----
if [[ -n "$SESSION_CHECK_PKGS" || -n "$SESSION_CHECK_DOCKER" ]]; then
    log "Checking Jellyfin sessions before non-critical restart updates..."
    SESSION_INFO=$("${SCRIPT_DIR}/bin/check-jellyfin-sessions.sh" 2>/dev/null || echo '{"active_sessions": 0, "non_theo_sessions": 0, "theo_only": false}')

    ACTIVE=$(echo "$SESSION_INFO" | jq '.active_sessions')
    NON_THEO=$(echo "$SESSION_INFO" | jq '.non_theo_sessions')
    THEO_ONLY=$(echo "$SESSION_INFO" | jq '.theo_only')

    ALL_SESSION_ITEMS=""
    [[ -n "$SESSION_CHECK_PKGS" ]] && ALL_SESSION_ITEMS="Packages: ${SESSION_CHECK_PKGS}"
    [[ -n "$SESSION_CHECK_DOCKER" ]] && ALL_SESSION_ITEMS="${ALL_SESSION_ITEMS:+${ALL_SESSION_ITEMS}\n}Docker: ${SESSION_CHECK_DOCKER}"

    if [[ "$ACTIVE" -eq 0 ]]; then
        # Nobody watching - update immediately
        log "No active sessions - applying non-critical restart updates"
        if [[ -n "$SESSION_CHECK_PKGS" ]]; then
            install_and_restart "$SESSION_CHECK_PKGS" "non-critical-restart"
        fi
        if [[ -n "$SESSION_CHECK_DOCKER" ]]; then
            for img in $SESSION_CHECK_DOCKER; do
                update_docker_image "$img" "non-critical"
            done
        fi
    elif [[ "$NON_THEO" -gt 0 ]]; then
        # Non-theo users watching - postpone
        VIEWERS=$(echo "$SESSION_INFO" | jq -r '.details[] | "\(.user) watching \(.playing) on \(.device)"' | tr '\n' '; ')
        log "Non-theo sessions active - postponing updates: ${VIEWERS}"
        # Save to pending file for next run
        jq -n --arg pkgs "$SESSION_CHECK_PKGS" \
            --arg docker "$SESSION_CHECK_DOCKER" \
            --arg reason "Non-theo viewers active: ${VIEWERS}" \
            --arg ts "$TIMESTAMP" \
            '{timestamp: $ts, packages: $pkgs, docker: $docker, reason: $reason}' \
            > "${STATE_DIR}/pending-session-updates.json"
        notify "Media Server: Updates Postponed" \
            "Non-theo viewers active, postponing updates:\n${ALL_SESSION_ITEMS}\nViewers: ${VIEWERS}" \
            "low" "hourglass_flowing_sand"
    elif [[ "$THEO_ONLY" == "true" ]]; then
        # Only theo watching - warn 5 min before, then update
        THEO_WATCHING=$(echo "$SESSION_INFO" | jq -r '.details[] | "\(.playing) on \(.device)"' | tr '\n' '; ')
        log "Only theo watching - sending 5-minute warning"
        notify "Media Server: Restarting in 5 min" \
            "Updates need a restart. You're watching: ${THEO_WATCHING}\nUpdates: ${ALL_SESSION_ITEMS}\nRestarting in 5 minutes." \
            "high" "warning"
        sleep 300
        if [[ -n "$SESSION_CHECK_PKGS" ]]; then
            install_and_restart "$SESSION_CHECK_PKGS" "non-critical-restart-after-warning"
        fi
        if [[ -n "$SESSION_CHECK_DOCKER" ]]; then
            for img in $SESSION_CHECK_DOCKER; do
                update_docker_image "$img" "non-critical-after-warning"
            done
        fi
    fi
fi

log "Update application complete"
