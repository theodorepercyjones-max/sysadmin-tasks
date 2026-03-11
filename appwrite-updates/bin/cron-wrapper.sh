#!/bin/bash
# Wrapper for cron execution
# Ensures proper PATH and environment for Claude CLI and incus

export HOME="/home/theo"
export PATH="/home/theo/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
export LANG="en_US.UTF-8"

# Ensure Claude CLI can run (it refuses inside another claude session)
unset CLAUDECODE 2>/dev/null || true

# Lockfile to prevent concurrent runs
LOCKFILE="/tmp/appwrite-update-check.lock"
if [[ -f "$LOCKFILE" ]]; then
    PID=$(cat "$LOCKFILE" 2>/dev/null)
    if kill -0 "$PID" 2>/dev/null; then
        echo "Another update check is still running (PID ${PID}), skipping"
        exit 0
    fi
    # Stale lockfile
    rm -f "$LOCKFILE"
fi
echo $$ > "$LOCKFILE"
trap "rm -f '$LOCKFILE'" EXIT

# Run the requested script
exec "$@"
