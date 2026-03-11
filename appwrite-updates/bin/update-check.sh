#!/bin/bash
# Main orchestrator for Appwrite update management
# Runs every 8 hours via cron
# Checks Ubuntu packages and Docker images, analyzes criticality,
# applies or schedules updates according to policy

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')
RUN_LOG="${LOG_DIR}/run-${TIMESTAMP}.log"

# Redirect all output to log file AND stdout
exec > >(tee -a "$RUN_LOG") 2>&1

log "=== Update check starting ==="

# Clean old logs (>90 days)
find "${LOG_DIR}" -name "run-*.log" -mtime +90 -delete 2>/dev/null || true
find "${ANALYSIS_DIR}" -name "*.json" -mtime +180 -delete 2>/dev/null || true

# ---- Step 0: Health check ----
log "Running health check..."
HEALTH=$("${SCRIPT_DIR}/bin/health-check.sh") || true
if [[ "$HEALTH" != "true" ]]; then
    log "Health check reported issues - continuing with update check anyway"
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

# ---- Step 2: Check Appwrite/Docker updates ----
log "Checking Docker image updates..."
APPWRITE_TMP=$(mktemp)
"${SCRIPT_DIR}/bin/check-appwrite-updates.sh" > "$APPWRITE_TMP" 2>/dev/null || {
    log "Appwrite update check failed"
    echo '{"updates": []}' > "$APPWRITE_TMP"
}
APPWRITE_UPDATES=$(jq '[.updates[] | select(.update_available == true)] | length' "$APPWRITE_TMP")
log "Found ${APPWRITE_UPDATES} Docker image updates available"

# ---- Step 3: If updates found, analyze with Claude ----
if [[ "$UBUNTU_TOTAL" -gt 0 || "$APPWRITE_UPDATES" -gt 0 ]]; then
    log "Running smart analysis..."
    ANALYSIS_TMP=$(mktemp)
    ANALYSIS_OK=false

    if "${SCRIPT_DIR}/bin/smart-analyze.sh" "$UBUNTU_TMP" "$APPWRITE_TMP" > "$ANALYSIS_TMP"; then
        # Verify output is valid JSON
        if jq . "$ANALYSIS_TMP" >/dev/null 2>&1; then
            ANALYSIS_OK=true
            log "Analysis complete: $(jq -r '.summary // "unknown"' "$ANALYSIS_TMP" 2>/dev/null)"
        fi
    fi

    if [[ "$ANALYSIS_OK" != "true" ]]; then
        # Analysis failed - notify user and skip all automated actions
        log "Smart analysis failed - notifying user, skipping automated actions"

        # Build a summary of what was found
        UBUNTU_SUMMARY=""
        if [[ "$UBUNTU_TOTAL" -gt 0 ]]; then
            UBUNTU_SUMMARY="Ubuntu: ${UBUNTU_TOTAL} packages pending"
            SECURITY_COUNT=$(jq '.security_count' "$UBUNTU_TMP")
            if [[ "$SECURITY_COUNT" -gt 0 ]]; then
                UBUNTU_SUMMARY="${UBUNTU_SUMMARY} (${SECURITY_COUNT} security)"
            fi
        fi

        APPWRITE_SUMMARY=""
        if [[ "$APPWRITE_UPDATES" -gt 0 ]]; then
            APPWRITE_IMGS=$(jq -r '[.updates[] | select(.update_available == true) | .image + " " + .current + "->" + .latest] | join(", ")' "$APPWRITE_TMP")
            APPWRITE_SUMMARY="Docker images: ${APPWRITE_IMGS}"
        fi

        notify "Update Analysis Failed" \
            "Updates were found but Claude analysis failed. No automated actions taken.\n\n${UBUNTU_SUMMARY}\n${APPWRITE_SUMMARY}\n\nPlease review manually or check logs at ${RUN_LOG}" \
            "high" "warning"

        rm -f "$UBUNTU_TMP" "$APPWRITE_TMP" "$ANALYSIS_TMP"

        jq -n --arg ts "$TIMESTAMP" --argjson ubuntu "$UBUNTU_TOTAL" --argjson appwrite "$APPWRITE_UPDATES" \
            '{last_run: $ts, ubuntu_updates: $ubuntu, appwrite_updates: $appwrite, analysis_failed: true}' \
            > "${STATE_DIR}/last-check.json"

        log "=== Update check complete (analysis failed, user notified) ==="
        exit 0
    fi

    # ---- Step 4: Process Ubuntu updates based on analysis ----
    if [[ "$UBUNTU_TOTAL" -gt 0 ]]; then
        # Categorize packages into three buckets
        IMMEDIATE_PKGS=""
        CRITICAL_RESTART_PKGS=""
        SCHEDULED_PKGS=""

        # Read analysis results for each package
        while IFS= read -r pkg_info; do
            [[ -z "$pkg_info" ]] && continue
            pkg_name=$(echo "$pkg_info" | jq -r '.package')
            critical=$(echo "$pkg_info" | jq -r '.critical')
            reboot=$(echo "$pkg_info" | jq -r '.reboot_needed')

            if [[ "$reboot" == "true" ]]; then
                if [[ "$critical" == "true" ]]; then
                    CRITICAL_RESTART_PKGS="${CRITICAL_RESTART_PKGS} ${pkg_name}"
                else
                    SCHEDULED_PKGS="${SCHEDULED_PKGS} ${pkg_name}"
                fi
            else
                IMMEDIATE_PKGS="${IMMEDIATE_PKGS} ${pkg_name}"
            fi
        done < <(jq -c '.ubuntu[]' "$ANALYSIS_TMP" 2>/dev/null)

        # If analysis returned empty ubuntu array but we have packages,
        # notify instead of silently skipping
        ANALYSIS_COUNT=$(jq '.ubuntu | length' "$ANALYSIS_TMP")
        if [[ "$ANALYSIS_COUNT" == "0" && "$UBUNTU_TOTAL" -gt 0 ]]; then
            log "Analysis returned no Ubuntu package details - notifying"
            PKG_LIST=$(jq -r '.packages[].name' "$UBUNTU_TMP" | tr '\n' ', ')
            notify "Ubuntu Updates Need Review" \
                "Claude analysis did not classify these packages: ${PKG_LIST}\nPlease review manually." \
                "default" "package"
        fi

        # Apply each category
        IMMEDIATE_PKGS=$(echo "$IMMEDIATE_PKGS" | xargs)
        CRITICAL_RESTART_PKGS=$(echo "$CRITICAL_RESTART_PKGS" | xargs)
        SCHEDULED_PKGS=$(echo "$SCHEDULED_PKGS" | xargs)

        if [[ -n "$IMMEDIATE_PKGS" ]]; then
            log "Installing immediately (no restart): ${IMMEDIATE_PKGS}"
            "${SCRIPT_DIR}/bin/apply-ubuntu-updates.sh" immediate ${IMMEDIATE_PKGS} || true
        fi

        if [[ -n "$CRITICAL_RESTART_PKGS" ]]; then
            log "Installing critical packages with restart: ${CRITICAL_RESTART_PKGS}"
            "${SCRIPT_DIR}/bin/apply-ubuntu-updates.sh" immediate-with-restart ${CRITICAL_RESTART_PKGS} || true
        fi

        if [[ -n "$SCHEDULED_PKGS" ]]; then
            log "Scheduling non-critical reboot packages for 5 AM EST: ${SCHEDULED_PKGS}"
            "${SCRIPT_DIR}/bin/apply-ubuntu-updates.sh" schedule ${SCHEDULED_PKGS} || true
        fi
    fi

    # ---- Step 5: Process Appwrite updates ----
    if [[ "$APPWRITE_UPDATES" -gt 0 ]]; then
        log "Processing Appwrite update notifications..."
        "${SCRIPT_DIR}/bin/apply-appwrite-update.sh" "$ANALYSIS_TMP" || true
    fi

    # Cleanup temp files
    rm -f "$UBUNTU_TMP" "$APPWRITE_TMP" "$ANALYSIS_TMP"
else
    log "No updates available"
    rm -f "$UBUNTU_TMP" "$APPWRITE_TMP"
fi

# ---- Step 6: Save run state ----
jq -n --arg ts "$TIMESTAMP" --argjson ubuntu "$UBUNTU_TOTAL" --argjson appwrite "$APPWRITE_UPDATES" \
    '{last_run: $ts, ubuntu_updates: $ubuntu, appwrite_updates: $appwrite}' \
    > "${STATE_DIR}/last-check.json"

log "=== Update check complete ==="
