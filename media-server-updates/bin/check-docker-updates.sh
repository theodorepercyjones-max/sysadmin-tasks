#!/bin/bash
# Check for Docker image updates (Transmission) inside media-server container
# Outputs JSON to stdout

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

# Read current images from docker-compose.yml
IMAGES=$(container_exec "grep 'image:' ${COMPOSE_PATH} | sed 's/#.*//' | sed 's/.*image: *//' | sed 's/[[:space:]]*$//' | tr -d '\"'" 2>/dev/null || true)

UPDATES="[]"

while IFS= read -r image_line; do
    [[ -z "$image_line" ]] && continue

    # Parse image:tag
    if [[ "$image_line" == *":"* ]]; then
        image_name="${image_line%%:*}"
        current_tag="${image_line##*:}"
    else
        image_name="$image_line"
        current_tag="latest"
    fi

    # Query Docker Hub for latest tags
    # Determine namespace/repo
    if [[ "$image_name" == *"/"* ]]; then
        namespace="${image_name%%/*}"
        repo="${image_name##*/}"
    else
        namespace="library"
        repo="$image_name"
    fi

    hub_url="https://hub.docker.com/v2/repositories/${namespace}/${repo}/tags?page_size=50&ordering=last_updated"
    tags_json=$(curl -sf "$hub_url" 2>/dev/null || echo '{"results":[]}')

    # Determine tag style (e.g., -alpine suffix)
    tag_suffix=""
    if [[ "$current_tag" == *"-"* ]]; then
        tag_suffix=$(echo "$current_tag" | grep -oP '-[a-zA-Z].*$' || true)
    fi

    # Find latest matching tag
    latest_tag="$current_tag"
    update_available=false

    if [[ -n "$tag_suffix" ]]; then
        # Match same suffix style
        latest_tag=$(echo "$tags_json" | jq -r --arg suffix "$tag_suffix" \
            '[.results[].name | select(endswith($suffix)) | select(test("^[0-9]"))] | first // empty' 2>/dev/null || true)
    else
        # For tags like "latest" or bare versions
        if [[ "$current_tag" == "latest" ]]; then
            # Compare local image creation time vs Docker Hub last_updated
            local_created=$(container_exec "docker inspect ${image_name}:latest --format '{{.Created}}'" 2>/dev/null || echo "")
            remote_updated=$(echo "$tags_json" | jq -r '.results[] | select(.name == "latest") | .last_updated' 2>/dev/null || echo "")
            if [[ -n "$remote_updated" && -n "$local_created" ]]; then
                local_epoch=$(date -d "$local_created" +%s 2>/dev/null || echo "0")
                remote_epoch=$(date -d "$remote_updated" +%s 2>/dev/null || echo "0")
                if [[ "$remote_epoch" -gt "$local_epoch" ]]; then
                    update_available=true
                    latest_tag="latest (newer image available)"
                fi
            fi
        else
            latest_tag=$(echo "$tags_json" | jq -r \
                '[.results[].name | select(test("^[0-9]+\\.[0-9]+[0-9.]*$"))] | first // empty' 2>/dev/null || true)
        fi
    fi

    if [[ -n "$latest_tag" && "$latest_tag" != "$current_tag" ]]; then
        update_available=true
    fi
    [[ -z "$latest_tag" ]] && latest_tag="$current_tag"

    # Check for major version bump
    major_bump=false
    if [[ "$update_available" == "true" ]]; then
        current_major=$(echo "$current_tag" | grep -oP '^\d+' || true)
        latest_major=$(echo "$latest_tag" | grep -oP '^\d+' || true)
        if [[ -n "$current_major" && -n "$latest_major" && "$current_major" != "$latest_major" ]]; then
            major_bump=true
        fi
    fi

    UPDATES=$(echo "$UPDATES" | jq \
        --arg image "$image_name" \
        --arg current "$current_tag" \
        --arg latest "$latest_tag" \
        --argjson update "$update_available" \
        --argjson major "$major_bump" \
        '. + [{"image": $image, "current": $current, "latest": $latest, "update_available": $update, "major_version_bump": $major}]')

done <<< "$IMAGES"

jq -n --argjson updates "$UPDATES" '{updates: $updates}'
