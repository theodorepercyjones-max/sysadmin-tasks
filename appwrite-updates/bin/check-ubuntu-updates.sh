#!/bin/bash
# Check for available Ubuntu package updates inside the container
# Outputs JSON to stdout

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

if ! container_healthy; then
    echo '{"error": "container unreachable", "packages": [], "total": 0}'
    exit 1
fi

# Refresh package lists
container_exec "apt-get update -qq 2>/dev/null" >/dev/null 2>&1

# Get simulated upgrade output
UPGRADE_SIM=$(container_exec "apt-get -s dist-upgrade 2>/dev/null" || true)

# Parse Inst lines: "Inst package [old] (new repo)"
PACKAGES_JSON="[]"
TOTAL=0
SECURITY_COUNT=0

while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    # Parse: Inst package_name [current_ver] (new_ver repository)
    # or: Inst package_name (new_ver repository) - for new installs
    pkg=$(echo "$line" | awk '{print $2}')

    # Extract new version and full repo string
    # Format: Inst pkg [old] (new_ver RepoInfo [arch]) []
    # Example: Inst libfoo [1.0] (1.1 Ubuntu:24.04/noble-security [amd64]) []
    new_ver=$(echo "$line" | grep -oP '\(\K[^ ]+' || echo "unknown")
    repo=$(echo "$line" | grep -oP '\([^ ]+ \K[^)]+' || echo "unknown")

    is_security="false"
    if echo "$line" | grep -qi "security"; then
        is_security="true"
        ((SECURITY_COUNT++)) || true
    fi

    reboot_likely="false"
    for rpkg in ${REBOOT_PACKAGES}; do
        if [[ "$pkg" == "$rpkg" || "$pkg" == lib"$rpkg"* ]]; then
            reboot_likely="true"
            break
        fi
    done

    PACKAGES_JSON=$(echo "$PACKAGES_JSON" | jq --arg name "$pkg" --arg new "$new_ver" \
        --arg repo "$repo" --argjson sec "$is_security" --argjson reboot "$reboot_likely" \
        '. + [{"name": $name, "new_version": $new, "repo": $repo, "security": $sec, "reboot_likely": $reboot}]')
    ((TOTAL++)) || true

done < <(echo "$UPGRADE_SIM" | grep "^Inst ")

# Check if reboot is already required from previous installs
REBOOT_REQUIRED=$(container_exec "test -f /var/run/reboot-required && echo true || echo false")

jq -n \
    --argjson packages "$PACKAGES_JSON" \
    --argjson total "$TOTAL" \
    --argjson security_count "$SECURITY_COUNT" \
    --argjson reboot_already_required "$REBOOT_REQUIRED" \
    '{packages: $packages, total: $total, security_count: $security_count, reboot_already_required: $reboot_already_required}'
