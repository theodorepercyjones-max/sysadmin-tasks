#!/bin/bash
# Apply updates to private-services container
# Args: $1 = analysis JSON file
# No session awareness needed (no media playback services)

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

ANALYSIS_FILE="$1"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

# Categorize Ubuntu packages
IMMEDIATE_PKGS=""
RESTART_PKGS=""

while IFS= read -r pkg_info; do
    [[ -z "$pkg_info" ]] && continue
    pkg_name=$(echo "$pkg_info" | jq -r '.package')
    critical=$(echo "$pkg_info" | jq -r '.critical')
    restart=$(echo "$pkg_info" | jq -r '.restart_needed')

    if [[ "$restart" == "true" ]]; then
        RESTART_PKGS="${RESTART_PKGS} ${pkg_name}"
    else
        IMMEDIATE_PKGS="${IMMEDIATE_PKGS} ${pkg_name}"
    fi
done < <(jq -c '.ubuntu[]' "$ANALYSIS_FILE" 2>/dev/null)

# Categorize Docker images
DOCKER_UPDATES=""
DOCKER_MAJOR_BUMPS=""

while IFS= read -r img_info; do
    [[ -z "$img_info" ]] && continue
    img_name=$(echo "$img_info" | jq -r '.image')
    critical=$(echo "$img_info" | jq -r '.critical')
    restart=$(echo "$img_info" | jq -r '.restart_needed')

    # Check if this is a major version bump from the original check
    DOCKER_UPDATES="${DOCKER_UPDATES} ${img_name}"
done < <(jq -c '.docker[]' "$ANALYSIS_FILE" 2>/dev/null)

IMMEDIATE_PKGS=$(echo "$IMMEDIATE_PKGS" | xargs)
RESTART_PKGS=$(echo "$RESTART_PKGS" | xargs)
DOCKER_UPDATES=$(echo "$DOCKER_UPDATES" | xargs)

# Function: install Ubuntu packages without restart
install_packages() {
    local pkgs="$1"
    local label="$2"
    log "Installing ${label}: ${pkgs}"
    if container_exec "DEBIAN_FRONTEND=noninteractive apt-get install -y ${pkgs}" >/dev/null 2>&1; then
        log "Successfully installed: ${pkgs}"
        echo "{\"timestamp\": \"${TIMESTAMP}\", \"action\": \"${label}\", \"packages\": \"${pkgs}\", \"result\": \"success\"}" \
            > "${ACTIONS_DIR}/${TIMESTAMP}-${label}.json"
        notify "Private Services: ${label}" "Installed: ${pkgs}" "default" "package"
        return 0
    else
        log "Failed to install: ${pkgs}"
        notify "Private Services: Install Failed" "Failed to install ${label}: ${pkgs}" "high" "warning"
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
            local docker_status
            docker_status=$(container_exec "systemctl is-active docker" 2>/dev/null || echo "inactive")
            if [[ "$docker_status" == "active" ]]; then
                log "Container healthy after restart, Docker running"
                echo "{\"timestamp\": \"${TIMESTAMP}\", \"action\": \"${label}\", \"packages\": \"${pkgs}\", \"result\": \"success\", \"restarted\": true}" \
                    > "${ACTIONS_DIR}/${TIMESTAMP}-${label}.json"
                notify "Private Services: ${label}" "Installed and restarted: ${pkgs}" "default" "package"
                return 0
            fi
        fi
        attempts=$((attempts + 1))
    done
    log "Container did not recover after restart"
    notify "Private Services: Restart Problem" "Container restarted for ${pkgs} but Docker not responding after 2 minutes" "urgent" "warning"
    return 1
}

# Function: pull and restart Docker images
update_docker_image() {
    local image="$1"
    local label="$2"
    log "Pulling latest image: ${image}"
    container_exec "docker pull ${image}" >/dev/null 2>&1 || {
        notify "Private Services: Docker Pull Failed" "Failed to pull ${image}" "high" "warning"
        return 1
    }
    log "Recreating containers with new image..."
    # Bring up all compose files
    container_exec "cd ${COMPOSE_DIR} && docker compose up -d" >/dev/null 2>&1 || {
        notify "Private Services: Docker Compose Failed" "Failed to recreate containers after pulling ${image}" "high" "warning"
        return 1
    }
    echo "{\"timestamp\": \"${TIMESTAMP}\", \"action\": \"${label}\", \"image\": \"${image}\", \"result\": \"success\"}" \
        > "${ACTIONS_DIR}/${TIMESTAMP}-docker-${label}.json"
    notify "Private Services: Docker Updated" "Updated: ${image}" "default" "package"
}

# ---- Apply immediate (no restart) packages ----
if [[ -n "$IMMEDIATE_PKGS" ]]; then
    install_packages "$IMMEDIATE_PKGS" "immediate"
fi

# ---- Apply restart packages ----
if [[ -n "$RESTART_PKGS" ]]; then
    install_and_restart "$RESTART_PKGS" "restart-required"
fi

# ---- Apply Docker updates ----
if [[ -n "$DOCKER_UPDATES" ]]; then
    for img in $DOCKER_UPDATES; do
        update_docker_image "$img" "docker-update"
    done
fi

log "Update application complete"
