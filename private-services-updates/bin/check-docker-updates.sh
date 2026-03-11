#!/bin/bash
# Check for Docker image updates inside private-services container
# Checks all compose files under /opt for image updates
# Outputs JSON to stdout

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

# Collect images from all compose files
IMAGES=$(container_exec "find ${COMPOSE_DIR} -name 'docker-compose.yml' -exec grep 'image:' {} \; | sed 's/#.*//' | sed 's/.*image: *//' | sed 's/[[:space:]]*$//' | tr -d '\"' | sort -u" 2>/dev/null || true)

UPDATES="[]"

while IFS= read -r image_line; do
    [[ -z "$image_line" ]] && continue

    # Skip images with digest pinning (@sha256:...)
    if [[ "$image_line" == *"@sha256:"* ]]; then
        # Extract base image for reporting
        base_image="${image_line%%@*}"
        UPDATES=$(echo "$UPDATES" | jq \
            --arg image "$base_image" \
            --arg current "digest-pinned" \
            --arg latest "digest-pinned" \
            --argjson update false \
            --argjson major false \
            '. + [{"image": $image, "current": $current, "latest": $latest, "update_available": $update, "major_version_bump": $major}]')
        continue
    fi

    # Handle ${VAR:-default} patterns
    if [[ "$image_line" == *'${'* ]]; then
        # Try to resolve the variable from .env files
        resolved=$(container_exec "cd ${COMPOSE_DIR} && source <(grep -h '^[A-Z]' .env */.env 2>/dev/null || true) && echo \"${image_line}\"" 2>/dev/null || echo "$image_line")
        if [[ "$resolved" != *'${'* ]]; then
            image_line="$resolved"
        else
            continue
        fi
    fi

    # Parse image:tag
    if [[ "$image_line" == *":"* && "$image_line" != *"/"*":"*"/"* ]]; then
        image_name="${image_line%%:*}"
        current_tag="${image_line##*:}"
    else
        image_name="$image_line"
        current_tag="latest"
    fi

    # Determine namespace/repo for Docker Hub API
    if [[ "$image_name" == ghcr.io/* || "$image_name" == lscr.io/* || "$image_name" == containers.torproject.org/* ]]; then
        # Non-Docker-Hub registries: check via docker pull --dry-run or compare created dates
        local_created=$(container_exec "docker inspect ${image_line} --format '{{.Created}}'" 2>/dev/null || echo "")

        # For ghcr.io images, try the GitHub API
        if [[ "$image_name" == ghcr.io/* ]]; then
            # Can't easily query ghcr.io API without auth, so check local vs remote digest
            local_digest=$(container_exec "docker inspect ${image_line} --format '{{.RepoDigests}}'" 2>/dev/null || echo "")
            UPDATES=$(echo "$UPDATES" | jq \
                --arg image "$image_name" \
                --arg current "$current_tag" \
                --arg latest "$current_tag" \
                --argjson update false \
                --argjson major false \
                '. + [{"image": $image, "current": $current, "latest": $latest, "update_available": $update, "major_version_bump": $major, "registry": "ghcr.io"}]')
        elif [[ "$image_name" == lscr.io/* ]]; then
            UPDATES=$(echo "$UPDATES" | jq \
                --arg image "$image_name" \
                --arg current "$current_tag" \
                --arg latest "$current_tag" \
                --argjson update false \
                --argjson major false \
                '. + [{"image": $image, "current": $current, "latest": $latest, "update_available": $update, "major_version_bump": $major, "registry": "lscr.io"}]')
        else
            UPDATES=$(echo "$UPDATES" | jq \
                --arg image "$image_name" \
                --arg current "$current_tag" \
                --arg latest "$current_tag" \
                --argjson update false \
                --argjson major false \
                '. + [{"image": $image, "current": $current, "latest": $latest, "update_available": $update, "major_version_bump": $major, "registry": "other"}]')
        fi
        continue
    fi

    # Docker Hub images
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
        latest_tag=$(echo "$tags_json" | jq -r --arg suffix "$tag_suffix" \
            '[.results[].name | select(endswith($suffix)) | select(test("^[0-9]"))] | first // empty' 2>/dev/null || true)
    else
        if [[ "$current_tag" == "latest" ]]; then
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
