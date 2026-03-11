#!/bin/bash
# Check Jellyfin for active video playback sessions
# Outputs JSON: {"active_sessions": N, "non_theo_sessions": N, "theo_only": bool, "details": [...]}

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

SESSIONS=$(container_exec "curl -sf '${JELLYFIN_URL}/Sessions?api_key=${JELLYFIN_API_KEY}'" 2>/dev/null || echo "[]")

# Filter to sessions with active video playback (NowPlayingItem present and media type is Video)
ACTIVE_VIDEO=$(echo "$SESSIONS" | jq '[.[] | select(.NowPlayingItem != null) | select(.NowPlayingItem.MediaType == "Video")]')
ACTIVE_COUNT=$(echo "$ACTIVE_VIDEO" | jq 'length')

# Count non-theo sessions
NON_THEO=$(echo "$ACTIVE_VIDEO" | jq '[.[] | select(.UserName != "theo")] | length')
THEO_ONLY=false
if [[ "$ACTIVE_COUNT" -gt 0 && "$NON_THEO" -eq 0 ]]; then
    THEO_ONLY=true
fi

# Build details
DETAILS=$(echo "$ACTIVE_VIDEO" | jq '[.[] | {user: .UserName, playing: .NowPlayingItem.Name, client: .Client, device: .DeviceName}]')

jq -n --argjson active "$ACTIVE_COUNT" \
    --argjson non_theo "$NON_THEO" \
    --argjson theo_only "$THEO_ONLY" \
    --argjson details "$DETAILS" \
    '{active_sessions: $active, non_theo_sessions: $non_theo, theo_only: $theo_only, details: $details}'
