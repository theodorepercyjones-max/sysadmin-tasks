#!/bin/bash
# Private Services Backup - Main backup script
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../etc/config.sh"

mkdir -p "$LOG_DIR" "$STATE_DIR"

LOGFILE="${LOG_DIR}/backup-$(date '+%Y%m%d-%H%M%S').log"
exec > >(tee -a "$LOGFILE") 2>&1

BACKUP_STATUS="success"
BACKUP_ERRORS=()
START_TIME=$(date +%s)

cleanup() {
    container_exec "rm -f /tmp/booklore-dump.sql /tmp/immich-dump.sql" 2>/dev/null || true
}
trap cleanup EXIT

# --- Health gate ---
log "Checking container health..."
if ! container_healthy; then
    log "ERROR: Container ${CONTAINER_NAME} is not running, skipping backup"
    notify "Backup Failed: ${CONTAINER_NAME}" "Container is not running - backup skipped" "high" "warning"
    echo '{"status":"skipped","reason":"container_unhealthy","timestamp":"'$(date -Iseconds)'"}' > "${STATE_DIR}/last-backup.json"
    exit 1
fi
log "Container healthy."

# --- Booklore MariaDB dump ---
log "Dumping Booklore MariaDB..."
if container_exec "docker exec mariadb-booklore mariadb-dump -u booklore -p'${BOOKLORE_DB_PASSWORD}' booklore --single-transaction > /tmp/booklore-dump.sql"; then
    DUMP_SIZE=$(container_exec "stat -c%s /tmp/booklore-dump.sql 2>/dev/null || echo 0")
    log "Booklore dump complete (${DUMP_SIZE} bytes)"
else
    log "WARNING: Booklore MariaDB dump failed, continuing without it"
    BACKUP_ERRORS+=("booklore_dump_failed")
fi

# --- Immich PostgreSQL dump ---
log "Dumping Immich PostgreSQL..."
if container_exec "docker exec immich_postgres pg_dump -U postgres -d immich > /tmp/immich-dump.sql"; then
    DUMP_SIZE=$(container_exec "stat -c%s /tmp/immich-dump.sql 2>/dev/null || echo 0")
    log "Immich dump complete (${DUMP_SIZE} bytes)"
else
    log "WARNING: Immich PostgreSQL dump failed, continuing without it"
    BACKUP_ERRORS+=("immich_dump_failed")
fi

# --- Restic backup ---
log "Running restic backup..."
BACKUP_OUTPUT=$(container_exec '
    source /root/.restic-env
    restic backup \
        /tmp/booklore-dump.sql \
        /tmp/immich-dump.sql \
        /opt/filebrowser/data/ \
        /opt/filebrowser/files/ \
        /opt/navidrome/data/ \
        /opt/booklore/data/ \
        /opt/booklore/books/ \
        /opt/booklore/bookdrop/ \
        /opt/booklore/mariadb/config/ \
        /opt/immich/library/ \
        /opt/immich/postgres/ \
        /opt/docker-compose.yml \
        /opt/immich/.env \
        --json 2>&1
' 2>&1) || {
    log "ERROR: Restic backup failed"
    log "$BACKUP_OUTPUT"
    notify "Backup FAILED: ${CONTAINER_NAME}" "Restic backup failed. Check logs." "urgent" "rotating_light"
    echo '{"status":"failed","reason":"restic_backup_failed","timestamp":"'$(date -Iseconds)'"}' > "${STATE_DIR}/last-backup.json"
    exit 1
}
log "Restic backup complete."

# --- Retention ---
log "Applying retention policy..."
if ! container_exec '
    source /root/.restic-env
    restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune 2>&1
'; then
    log "WARNING: Retention/prune failed"
    BACKUP_ERRORS+=("prune_failed")
fi

# --- Weekly integrity check (Sundays) ---
if [[ "$(date +%u)" == "7" ]]; then
    log "Running weekly integrity check..."
    if ! container_exec '
        source /root/.restic-env
        restic check 2>&1
    '; then
        log "WARNING: Integrity check failed"
        BACKUP_ERRORS+=("check_failed")
        notify "Backup Warning: ${CONTAINER_NAME}" "Weekly integrity check failed" "high" "warning"
    else
        log "Integrity check passed."
    fi
fi

# --- Clean old logs (90 days) ---
find "$LOG_DIR" -name "backup-*.log" -mtime +90 -delete 2>/dev/null || true

# --- State + notify ---
END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

if [[ ${#BACKUP_ERRORS[@]} -gt 0 ]]; then
    BACKUP_STATUS="partial"
    ERROR_LIST=$(IFS=,; echo "${BACKUP_ERRORS[*]}")
else
    ERROR_LIST=""
fi

SNAPSHOT_ID=$(container_exec '
    source /root/.restic-env
    restic snapshots --json --latest 1 2>/dev/null | grep -o "\"short_id\":\"[^\"]*\"" | head -1 | cut -d\" -f4
' 2>/dev/null || echo "unknown")

cat > "${STATE_DIR}/last-backup.json" << EOF
{
    "status": "${BACKUP_STATUS}",
    "timestamp": "$(date -Iseconds)",
    "duration_seconds": ${DURATION},
    "snapshot_id": "${SNAPSHOT_ID}",
    "errors": "${ERROR_LIST}",
    "log_file": "${LOGFILE}"
}
EOF

if [[ "$BACKUP_STATUS" == "success" ]]; then
    notify "Backup OK: ${CONTAINER_NAME}" "Completed in ${DURATION}s. Snapshot: ${SNAPSHOT_ID}" "default" "white_check_mark"
else
    notify "Backup Partial: ${CONTAINER_NAME}" "Completed with warnings: ${ERROR_LIST}. Duration: ${DURATION}s" "high" "warning"
fi

log "Backup finished (status: ${BACKUP_STATUS}, duration: ${DURATION}s)"
