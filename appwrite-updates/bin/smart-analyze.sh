#!/bin/bash
# Use Claude Code to analyze update criticality
# Args: $1 = ubuntu updates JSON file, $2 = appwrite updates JSON file
# Outputs analysis JSON to stdout, logs to stderr
#
# Reads known-issues.md for persistent knowledge across runs.
# After successful analysis, appends new learnings to known-issues.md.
# When the Appwrite version changes, triggers a knowledge review.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

UBUNTU_JSON="$1"
APPWRITE_JSON="$2"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')
KNOWN_ISSUES_FILE="${SCRIPT_DIR}/etc/known-issues.md"
VERSION_FILE="${STATE_DIR}/appwrite-server-version.txt"

UBUNTU_DATA=$(cat "$UBUNTU_JSON")
APPWRITE_DATA=$(cat "$APPWRITE_JSON")

# Detect current Appwrite version dynamically from docker-compose.yml
APPWRITE_VERSION=$(container_exec "grep 'image: appwrite/appwrite:' ${COMPOSE_PATH} | head -1 | sed 's/.*appwrite\/appwrite://' | tr -d ' '" 2>/dev/null || echo "unknown")
log "Detected Appwrite version: ${APPWRITE_VERSION}" >&2

# Check if version changed since last run
PREVIOUS_VERSION=""
if [[ -f "$VERSION_FILE" ]]; then
    PREVIOUS_VERSION=$(cat "$VERSION_FILE")
fi
VERSION_CHANGED=false
if [[ -n "$PREVIOUS_VERSION" && "$PREVIOUS_VERSION" != "$APPWRITE_VERSION" ]]; then
    VERSION_CHANGED=true
    log "Appwrite version changed: ${PREVIOUS_VERSION} -> ${APPWRITE_VERSION}" >&2
fi
echo "$APPWRITE_VERSION" > "$VERSION_FILE"

# Load persistent knowledge base
KNOWN_ISSUES=""
if [[ -f "$KNOWN_ISSUES_FILE" ]]; then
    KNOWN_ISSUES=$(cat "$KNOWN_ISSUES_FILE")
fi

# Only analyze if there are actual updates
UBUNTU_COUNT=$(echo "$UBUNTU_DATA" | jq '.total')
APPWRITE_COUNT=$(echo "$APPWRITE_DATA" | jq '[.updates[] | select(.update_available == true)] | length')

if [[ "$UBUNTU_COUNT" == "0" && "$APPWRITE_COUNT" == "0" && "$VERSION_CHANGED" != "true" ]]; then
    echo '{"ubuntu": [], "appwrite": [], "summary": "No updates available"}'
    exit 0
fi

# Build version-change context for the prompt
VERSION_CHANGE_CONTEXT=""
if [[ "$VERSION_CHANGED" == "true" ]]; then
    VERSION_CHANGE_CONTEXT="
IMPORTANT - VERSION CHANGE DETECTED:
Appwrite was upgraded from ${PREVIOUS_VERSION} to ${APPWRITE_VERSION}.
The known issues below were written for version ${PREVIOUS_VERSION}. You MUST:
1. Review EVERY known issue and check if it still applies to ${APPWRITE_VERSION}.
2. For any known issue that is now OUTDATED (e.g., a dependency version changed, a
   compatibility constraint was lifted), include it in \"obsolete_known_issues\" with
   a brief explanation of why it no longer applies.
3. Include any NEW constraints for ${APPWRITE_VERSION} in \"new_learnings\".
4. Check the Appwrite ${APPWRITE_VERSION} release notes and docker-compose.yml to see
   what dependency versions it now ships with (traefik, mariadb, redis, etc).
"
fi

# Build the prompt
PROMPT_CONTENT="You are analyzing pending updates for an Appwrite self-hosted server running in an Incus container (Ubuntu 24.04) with Docker nested inside. The Appwrite server version is ${APPWRITE_VERSION}.
${VERSION_CHANGE_CONTEXT}
KNOWN ISSUES AND PREVIOUS DECISIONS (apply these unless the version change context above says to re-evaluate):
${KNOWN_ISSUES}

UBUNTU PACKAGES PENDING UPDATE:
${UBUNTU_DATA}

DOCKER IMAGE UPDATES AVAILABLE:
${APPWRITE_DATA}

INSTRUCTIONS:
1. For each update, determine: Is it a CRITICAL security fix? Does it require a container restart?
2. For Docker image updates, respect the known issues UNLESS a version change invalidates them.
3. For Appwrite updates: check the Appwrite self-hosting update docs and GitHub releases for manual migration requirements.
4. For uncertain updates, search the web to understand what changed.
5. If you discover a new important finding not in the known issues, include it in \"new_learnings\".
6. For pinned-tag images (traefik:2.11, mariadb:10.11, redis:7.2-alpine, etc.) where the floating tag has newer security patches, set manual_intervention to false and include the exact commands in migration_notes: \"docker pull IMAGE:TAG && cd ${COMPOSE_DIR} && docker compose up -d SERVICE\". These will be auto-applied.

Respond with ONLY valid JSON (no markdown, no code fences, no explanation):
{\"ubuntu\": [{\"package\": \"name\", \"critical\": true, \"reboot_needed\": false, \"reason\": \"brief explanation\"}], \"appwrite\": [{\"image\": \"name\", \"critical\": false, \"manual_intervention\": true, \"migration_notes\": \"details or empty string\", \"reason\": \"brief explanation\"}], \"new_learnings\": [\"one-line finding to remember for future runs (prefix with 'Appwrite VERSION:' when version-specific)\"], \"obsolete_known_issues\": [\"heading of known-issues.md section that no longer applies, with reason\"], \"summary\": \"one-line summary of findings\"}"

# Run Claude analysis
log "Invoking Claude CLI for analysis..." >&2
ANALYSIS=$("${CLAUDE_BIN}" -p \
    --allowed-tools "WebSearch,WebFetch" \
    --dangerously-skip-permissions \
    --max-turns 8 \
    --max-budget-usd "${CLAUDE_MAX_BUDGET}" \
    --output-format text \
    "$PROMPT_CONTENT" 2>/dev/null) || true

# Try to extract JSON from response
RESULT=""
if [[ -n "$ANALYSIS" ]]; then
    if echo "$ANALYSIS" | jq . >/dev/null 2>&1; then
        RESULT="$ANALYSIS"
    else
        RESULT=$(echo "$ANALYSIS" | perl -0777 -ne 'print $1 if /(\{.*\})/s' 2>/dev/null || true)
        if [[ -n "$RESULT" ]] && ! echo "$RESULT" | jq . >/dev/null 2>&1; then
            RESULT=""
        fi
    fi
fi

if [[ -n "${RESULT}" ]] && echo "$RESULT" | jq . >/dev/null 2>&1; then
    echo "$RESULT" | jq . > "${ANALYSIS_DIR}/${TIMESTAMP}.json"
    log "Analysis saved to ${ANALYSIS_DIR}/${TIMESTAMP}.json" >&2

    # Append new learnings to known-issues.md
    NEW_LEARNINGS=$(echo "$RESULT" | jq -r '.new_learnings // [] | .[]' 2>/dev/null || true)
    if [[ -n "$NEW_LEARNINGS" ]]; then
        log "Appending new learnings to known-issues.md" >&2
        {
            echo ""
            echo "## Auto-learned: ${TIMESTAMP} (Appwrite ${APPWRITE_VERSION})"
            echo "$NEW_LEARNINGS" | while IFS= read -r learning; do
                echo "- ${learning}"
            done
        } >> "$KNOWN_ISSUES_FILE"
    fi

    # Process obsolete known issues - comment them out with reason
    OBSOLETE=$(echo "$RESULT" | jq -r '.obsolete_known_issues // [] | .[]' 2>/dev/null || true)
    if [[ -n "$OBSOLETE" ]]; then
        log "Marking obsolete known issues" >&2
        while IFS= read -r entry; do
            [[ -z "$entry" ]] && continue
            # Extract the heading part (before any comma/reason)
            heading=$(echo "$entry" | sed 's/,.*//' | sed 's/:.*//')
            if grep -q "^## .*${heading}" "$KNOWN_ISSUES_FILE" 2>/dev/null; then
                # Add an OBSOLETE marker above the section
                sed -i "/^## .*${heading}/i ## [OBSOLETE as of Appwrite ${APPWRITE_VERSION}] Reason: ${entry}" "$KNOWN_ISSUES_FILE"
                log "Marked obsolete: ${heading}" >&2
            fi
        done <<< "$OBSOLETE"
    fi

    echo "$RESULT"
    exit 0
fi

log "Claude analysis failed - no valid JSON produced" >&2
exit 1
