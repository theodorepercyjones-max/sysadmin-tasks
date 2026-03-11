#!/bin/bash
# Check for available Docker image updates for Appwrite stack
# Outputs JSON to stdout

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

if ! container_healthy; then
    echo '{"error": "container unreachable", "updates": []}'
    exit 1
fi

# Get current images from docker-compose.yml (strip comments and whitespace)
CURRENT_IMAGES=$(container_exec "grep 'image:' ${COMPOSE_PATH}" | \
    sed 's/.*image: *//' | sed "s/['\"]//g" | sed 's/#.*//' | sed 's/[[:space:]]*$//' | sort -u | grep -v '^$')

UPDATES_JSON="[]"

while IFS= read -r full_image; do
    [[ -z "$full_image" ]] && continue

    # Split image:tag
    image="${full_image%%:*}"
    current_tag="${full_image#*:}"
    [[ "$current_tag" == "$full_image" ]] && current_tag="latest"

    # Query Docker Hub for tags
    # Handle library images (like traefik, mariadb, redis)
    if [[ "$image" == */* ]]; then
        api_path="$image"
    else
        api_path="library/$image"
    fi

    tags_json=$(curl -sf "https://hub.docker.com/v2/repositories/${api_path}/tags/?page_size=100&ordering=last_updated" 2>/dev/null || echo "")
    if [[ -z "$tags_json" ]]; then
        UPDATES_JSON=$(echo "$UPDATES_JSON" | jq --arg img "$image" --arg cur "$current_tag" \
            '. + [{"image": $img, "current": $cur, "latest": "unknown", "update_available": false, "error": "failed to query Docker Hub"}]')
        continue
    fi

    # Determine the tag "style" of the current tag to find comparable latest
    # e.g., "7.2.4-alpine" -> filter for *-alpine tags; "2.11" -> filter for bare version tags
    tag_suffix=""
    if [[ "$current_tag" == *-alpine* ]]; then
        tag_suffix="-alpine"
    fi

    # Extract version tags, filtering out RC, alpha, beta, nightly, platform-specific
    # Match only tags in the same style as current (bare vs alpine vs etc)
    if [[ -n "$tag_suffix" ]]; then
        # Match tags with same suffix (e.g., X.Y.Z-alpine)
        latest_tag=$(echo "$tags_json" | jq -r '.results[].name' | \
            grep -E "^[0-9]+\.[0-9]+.*${tag_suffix}$" | \
            grep -viE 'rc|alpha|beta|dev|nightly' | \
            sort -V | tail -1)
    else
        # Match bare version tags only (no suffix like -nanoserver, -ubi, -trixie, etc)
        latest_tag=$(echo "$tags_json" | jq -r '.results[].name' | \
            grep -E '^[0-9]+\.[0-9]+[0-9.]*$' | \
            grep -viE 'rc|alpha|beta|dev|nightly' | \
            sort -V | tail -1)
    fi

    if [[ -z "$latest_tag" ]]; then
        latest_tag="$current_tag"
    fi

    update_available="false"
    if [[ "$latest_tag" != "$current_tag" ]]; then
        # Compare versions - only flag if latest is actually newer
        if [[ "$(printf '%s\n' "$current_tag" "$latest_tag" | sort -V | tail -1)" == "$latest_tag" && "$latest_tag" != "$current_tag" ]]; then
            update_available="true"
        fi
    fi

    # Determine if this is a major version bump
    current_major="${current_tag%%.*}"
    latest_major="${latest_tag%%.*}"
    major_bump="false"
    if [[ "$current_major" != "$latest_major" ]]; then
        major_bump="true"
    fi

    UPDATES_JSON=$(echo "$UPDATES_JSON" | jq \
        --arg img "$image" \
        --arg cur "$current_tag" \
        --arg lat "$latest_tag" \
        --argjson upd "$update_available" \
        --argjson major "$major_bump" \
        '. + [{"image": $img, "current": $cur, "latest": $lat, "update_available": $upd, "major_version_bump": $major}]')

done <<< "$CURRENT_IMAGES"

# Write current versions to state file
echo "$UPDATES_JSON" | jq '{last_checked: now | todate, images: .}' > "${STATE_DIR}/appwrite-versions.json"

echo "$UPDATES_JSON" | jq '{updates: .}'
