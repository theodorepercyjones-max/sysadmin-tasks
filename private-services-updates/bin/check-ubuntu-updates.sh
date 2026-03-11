#!/bin/bash
# Check for Ubuntu package updates inside private-services container
# Outputs JSON to stdout

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

# Update package lists
container_exec "apt-get update -qq" >/dev/null 2>&1 || true

# Get simulated upgrade output
UPGRADE_OUTPUT=$(container_exec "apt-get -s dist-upgrade 2>/dev/null" || true)

# Parse into JSON
PACKAGES="[]"
while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    # Format: Inst package (new_version repo [arch])
    pkg_name=$(echo "$line" | awk '{print $2}')
    pkg_version=$(echo "$line" | grep -oP '\((\S+)' | tr -d '(')
    pkg_repo=$(echo "$line" | grep -oP '\([^ ]+ \K[^)]+' || echo "unknown")

    # Check if security update
    is_security=false
    if echo "$line" | grep -qi "security"; then
        is_security=true
    fi

    # Check if reboot-likely
    reboot_likely=false
    for rp in $REBOOT_PACKAGES; do
        if [[ "$pkg_name" == "$rp" ]]; then
            reboot_likely=true
            break
        fi
    done

    PACKAGES=$(echo "$PACKAGES" | jq \
        --arg name "$pkg_name" \
        --arg version "$pkg_version" \
        --arg repo "$pkg_repo" \
        --argjson security "$is_security" \
        --argjson reboot "$reboot_likely" \
        '. + [{"name": $name, "version": $version, "repo": $repo, "security": $security, "reboot_likely": $reboot}]')
done < <(echo "$UPGRADE_OUTPUT" | grep "^Inst ")

TOTAL=$(echo "$PACKAGES" | jq 'length')
SECURITY_COUNT=$(echo "$PACKAGES" | jq '[.[] | select(.security == true)] | length')

jq -n --argjson packages "$PACKAGES" \
    --argjson total "$TOTAL" \
    --argjson security_count "$SECURITY_COUNT" \
    '{packages: $packages, total: $total, security_count: $security_count}'
