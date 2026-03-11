#!/bin/bash
# Migrate remaining containers from ssdpool (dir) to ssd-btrfs (btrfs)
# Intended to run at 4 AM via: at 4:00 AM
#
# Containers to migrate: media-server-new, appwrite-server
# Already migrated: forgejo, opencode, ubuntu-template

set -euo pipefail

LOG="/home/theo/sysadmin-tasks/logs/btrfs-migration-$(date +%Y%m%d_%H%M%S).log"
mkdir -p "$(dirname "$LOG")"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }

NTFY_URL="${NTFY_URL:-https://ntfy.sh/YOUR_CHANNEL}"  # Set NTFY_URL env var before running
notify() {
    curl -sf -H "Title: $1" -H "Priority: ${3:-default}" -H "Tags: ${4:-}" -d "$2" "$NTFY_URL" >/dev/null 2>&1 || true
}

# Clean up any leftover partial move containers
log "Cleaning up any leftover partial move containers..."
for c in $(incus list --format csv -c n | grep '^move-of-'); do
    log "Deleting leftover: $c"
    incus delete "$c" --force 2>/dev/null || log "Failed to delete $c, continuing..."
done

migrate_container() {
    local name="$1"
    local pool_check
    pool_check=$(incus config device get "$name" root pool 2>/dev/null || echo "unknown")

    if [[ "$pool_check" == "ssd-btrfs" ]]; then
        log "$name already on ssd-btrfs, skipping"
        return 0
    fi

    log "=== Migrating $name ==="
    notify "BTRFS Migration" "Starting migration of $name" "low" "wrench"

    log "Stopping $name..."
    incus stop "$name" --timeout 60 2>/dev/null || {
        log "Graceful stop failed, forcing..."
        incus stop "$name" --force
    }

    log "Moving $name to ssd-btrfs pool..."
    if incus move "$name" "$name" --storage ssd-btrfs; then
        log "Move complete for $name"
    else
        log "ERROR: Move failed for $name!"
        notify "BTRFS Migration FAILED" "Failed to migrate $name. Check logs: $LOG" "urgent" "skull"
        # Try to start it back on old pool
        incus start "$name" 2>/dev/null || true
        return 1
    fi

    log "Starting $name..."
    incus start "$name"

    # Verify it's running
    sleep 10
    local status
    status=$(incus info "$name" 2>/dev/null | grep "^Status:" | awk '{print $2}')
    if [[ "$status" == "RUNNING" ]]; then
        log "$name is running on ssd-btrfs"
        notify "BTRFS Migration" "$name migrated successfully to btrfs pool" "default" "white_check_mark"
    else
        log "WARNING: $name not running after migration (status: $status)"
        notify "BTRFS Migration WARNING" "$name migrated but not running (status: $status)" "high" "warning"
    fi
}

log "=== Starting BTRFS storage migration ==="
notify "BTRFS Migration" "Starting migration of remaining containers to btrfs pool" "default" "wrench"

migrate_container "media-server-new"
migrate_container "appwrite-server"

# After all migrations, check if ssdpool is empty and can be removed
log "=== Migration complete ==="
log "Checking if old ssdpool can be removed..."
REMAINING=$(incus storage info ssdpool 2>/dev/null | grep "used by:" -A 100 | tail -n +2 || echo "")
if [[ -z "$REMAINING" || "$REMAINING" == "{}" ]]; then
    log "ssdpool is empty, safe to delete"
    log "Run manually: incus storage delete ssdpool"
else
    log "ssdpool still has users: $REMAINING"
fi

notify "BTRFS Migration Complete" "All container migrations finished. Check logs: $LOG" "default" "white_check_mark"
log "=== Done ==="
