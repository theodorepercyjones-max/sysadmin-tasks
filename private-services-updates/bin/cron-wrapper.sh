#!/bin/bash
# Cron wrapper for private-services update manager
# Sets environment and prevents concurrent runs

export PATH="/home/theo/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export HOME="/home/theo"
export LANG="en_US.UTF-8"
unset CLAUDECODE

LOCKFILE="/tmp/private-services-updates.lock"
exec 200>"$LOCKFILE"
if ! flock -n 200; then
    echo "Another instance is already running" >&2
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$1"
shift

if [[ -z "$SCRIPT" ]]; then
    echo "Usage: $0 <script> [args...]" >&2
    exit 1
fi

exec "${SCRIPT_DIR}/${SCRIPT}" "$@"
