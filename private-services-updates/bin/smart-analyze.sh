#!/bin/bash
# Use Claude Code to analyze update criticality for private services
# Args: $1 = ubuntu updates JSON file, $2 = docker updates JSON file
# Outputs analysis JSON to stdout, logs to stderr

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/etc/config.sh"

UBUNTU_JSON="$1"
DOCKER_JSON="$2"
TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')

UBUNTU_DATA=$(cat "$UBUNTU_JSON")
DOCKER_DATA=$(cat "$DOCKER_JSON")

# Only analyze if there are actual updates
UBUNTU_COUNT=$(echo "$UBUNTU_DATA" | jq '.total')
DOCKER_COUNT=$(echo "$DOCKER_DATA" | jq '[.updates[] | select(.update_available == true)] | length')

if [[ "$UBUNTU_COUNT" == "0" && "$DOCKER_COUNT" == "0" ]]; then
    echo '{"ubuntu": [], "docker": [], "summary": "No updates available"}'
    exit 0
fi

# Build the prompt
PROMPT_CONTENT="You are analyzing pending updates for a container running multiple Docker services (Ubuntu 24.04 in Incus).
Services: Filebrowser (file management), Navidrome (music server), Booklore (book manager with MariaDB), Immich (photo management with PostgreSQL/Valkey), Snowflake (Tor bridge proxy).

UBUNTU PACKAGES PENDING UPDATE:
${UBUNTU_DATA}

DOCKER IMAGE UPDATES AVAILABLE:
${DOCKER_DATA}

INSTRUCTIONS:
1. For each update, determine: Is it a CRITICAL security fix? Does it require a service restart?
2. For Immich: check release notes for breaking changes, database migrations, or ML model changes.
3. For database images (MariaDB, PostgreSQL): be cautious about major version bumps.
4. For Snowflake/Tor: check for security fixes.
5. Major version bumps should always be flagged for human review.
6. If unsure, search the web for release notes or CVE information.

Respond with ONLY valid JSON (no markdown, no code fences, no explanation):
{\"ubuntu\": [{\"package\": \"name\", \"critical\": true, \"restart_needed\": false, \"reason\": \"brief explanation\"}], \"docker\": [{\"image\": \"name\", \"critical\": false, \"restart_needed\": true, \"reason\": \"brief explanation\"}], \"summary\": \"one-line summary of findings\"}"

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
    echo "$RESULT"
    exit 0
fi

log "Claude analysis failed - no valid JSON produced" >&2
exit 1
