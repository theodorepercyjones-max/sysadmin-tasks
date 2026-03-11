#!/bin/bash
# Main orchestrator for media server update management
# Runs daily at ~5 AM EST via cron

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')
RUN_LOG="${LOG_DIR}/run-${TIMESTAMP}.log"

# Redirect all output to log file AND stdout
exec > >(tee -a "$RUN_LOG") 2>&1

log "=== Media server update check starting ==="

# Clean old logs (>90 days)
find "${LOG_DIR}" -name "run-*.log" -mtime +90 -delete 2>/dev/null || true
find "${ANALYSIS_DIR}" -name "*.json" -mtime +180 -delete 2>/dev/null || true

# ---- Step 0: Health check ----
log "Running health check..."
HEALTH=$("${SCRIPT_DIR}/bin/health-check.sh") || true
if [[ "$HEALTH" != "true" ]]; then
    log "Health check reported issues - continuing with update check anyway"
fi

# ---- Step 0.5: Check for previously postponed updates ----
PENDING_FILE="${STATE_DIR}/pending-session-updates.json"
if [[ -f "$PENDING_FILE" ]]; then
    log "Found previously postponed updates - will re-evaluate after fresh check"
    # The pending file will be superseded by the new analysis
    mv "$PENDING_FILE" "${ACTIONS_DIR}/${TIMESTAMP}-superseded-pending.json" 2>/dev/null || true
fi

# ---- Step 1: Check Ubuntu updates ----
log "Checking Ubuntu package updates..."
UBUNTU_TMP=$(mktemp)
"${SCRIPT_DIR}/bin/check-ubuntu-updates.sh" > "$UBUNTU_TMP" 2>/dev/null || {
    log "Ubuntu update check failed"
    echo '{"packages": [], "total": 0, "error": "check failed"}' > "$UBUNTU_TMP"
}
UBUNTU_TOTAL=$(jq '.total' "$UBUNTU_TMP")
log "Found ${UBUNTU_TOTAL} Ubuntu package updates"

# ---- Step 2: Check Docker updates ----
log "Checking Docker image updates..."
DOCKER_TMP=$(mktemp)
"${SCRIPT_DIR}/bin/check-docker-updates.sh" > "$DOCKER_TMP" 2>/dev/null || {
    log "Docker update check failed"
    echo '{"updates": []}' > "$DOCKER_TMP"
}
DOCKER_UPDATES=$(jq '[.updates[] | select(.update_available == true)] | length' "$DOCKER_TMP")
log "Found ${DOCKER_UPDATES} Docker image updates available"

# ---- Step 3: If updates found, analyze with Claude ----
if [[ "$UBUNTU_TOTAL" -gt 0 || "$DOCKER_UPDATES" -gt 0 ]]; then
    log "Running smart analysis..."
    ANALYSIS_TMP=$(mktemp)
    ANALYSIS_OK=false

    if "${SCRIPT_DIR}/bin/smart-analyze.sh" "$UBUNTU_TMP" "$DOCKER_TMP" > "$ANALYSIS_TMP"; then
        if jq . "$ANALYSIS_TMP" >/dev/null 2>&1; then
            ANALYSIS_OK=true
            log "Analysis complete: $(jq -r '.summary // "unknown"' "$ANALYSIS_TMP" 2>/dev/null)"
        fi
    fi

    if [[ "$ANALYSIS_OK" != "true" ]]; then
        # Analysis failed - notify user, skip automated actions
        log "Smart analysis failed - notifying user, skipping automated actions"

        UBUNTU_SUMMARY=""
        if [[ "$UBUNTU_TOTAL" -gt 0 ]]; then
            UBUNTU_SUMMARY="Ubuntu: ${UBUNTU_TOTAL} packages pending"
            SECURITY_COUNT=$(jq '.security_count' "$UBUNTU_TMP")
            if [[ "$SECURITY_COUNT" -gt 0 ]]; then
                UBUNTU_SUMMARY="${UBUNTU_SUMMARY} (${SECURITY_COUNT} security)"
            fi
        fi

        DOCKER_SUMMARY=""
        if [[ "$DOCKER_UPDATES" -gt 0 ]]; then
            DOCKER_IMGS=$(jq -r '[.updates[] | select(.update_available == true) | .image + " " + .current + "->" + .latest] | join(", ")' "$DOCKER_TMP")
            DOCKER_SUMMARY="Docker images: ${DOCKER_IMGS}"
        fi

        notify "Media Server: Analysis Failed" \
            "Updates found but Claude analysis failed. No automated actions taken.\n\n${UBUNTU_SUMMARY}\n${DOCKER_SUMMARY}\n\nCheck logs: ${RUN_LOG}" \
            "high" "warning"

        rm -f "$UBUNTU_TMP" "$DOCKER_TMP" "$ANALYSIS_TMP"

        jq -n --arg ts "$TIMESTAMP" --argjson ubuntu "$UBUNTU_TOTAL" --argjson docker "$DOCKER_UPDATES" \
            '{last_run: $ts, ubuntu_updates: $ubuntu, docker_updates: $docker, analysis_failed: true}' \
            > "${STATE_DIR}/last-check.json"

        log "=== Update check complete (analysis failed, user notified) ==="
        exit 0
    fi

    # ---- Step 4: Apply updates with session awareness ----
    log "Applying updates..."
    "${SCRIPT_DIR}/bin/apply-updates.sh" "$ANALYSIS_TMP" || true

    rm -f "$UBUNTU_TMP" "$DOCKER_TMP" "$ANALYSIS_TMP"
else
    log "No updates available"
    rm -f "$UBUNTU_TMP" "$DOCKER_TMP"
fi

# ---- Step 5: Save run state ----
jq -n --arg ts "$TIMESTAMP" --argjson ubuntu "$UBUNTU_TOTAL" --argjson docker "${DOCKER_UPDATES:-0}" \
    '{last_run: $ts, ubuntu_updates: $ubuntu, docker_updates: $docker}' \
    > "${STATE_DIR}/last-check.json"

log "=== Media server update check complete ==="
