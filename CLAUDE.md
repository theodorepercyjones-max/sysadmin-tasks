# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

Automated update management system for three self-hosted services running in **Incus containers** (Ubuntu 24.04 with nested Docker) on a dedicated server ("bigserver"). Uses Claude Code CLI for intelligent update analysis, ntfy.sh for push notifications, and JSON-based state tracking.

Three independent subsystems share the same architecture:
- **appwrite-updates/** — Appwrite backend (Docker Compose stack: traefik, MariaDB, Redis, etc.)
- **media-server-updates/** — Jellyfin (native), Transmission (Docker), Tailscale
- **private-services-updates/** — Filebrowser, Navidrome, Booklore (MariaDB), Immich (PostgreSQL/Valkey), Snowflake (Tor proxy)

## Architecture

Each subsystem follows the same pipeline, driven by `bin/update-check.sh` (the cron entry point via `bin/cron-wrapper.sh`):

1. **Health check** (`health-check.sh`) — validates container, services, HTTP endpoints, disk usage; auto-recovery for common failures
2. **Update detection** — `check-ubuntu-updates.sh` (apt simulation), plus service-specific checks (`check-appwrite-updates.sh` or `check-docker-updates.sh`)
3. **AI analysis** (`smart-analyze.sh`) — calls Claude Code CLI with update details; returns JSON with criticality, restart requirements, migration notes
4. **Update application** — categorized into immediate / critical-restart / scheduled / notify-only based on analysis

### Appwrite-specific behavior
- Docker image updates are **notify-only** (no auto-apply) due to upgrade complexity
- `etc/known-issues.md` is a persistent knowledge base that Claude reads and appends to across runs — enforces version pins (traefik 2.x, MariaDB 10.11, Redis 7.x)
- Reboot-requiring packages are deferred to 5 AM EST maintenance window via `schedule-reboot.sh` and `state/pending-reboot.json`
- `state/appwrite-versions.json` tracks all Docker image versions and detects major bumps

### Media-server-specific behavior
- **Session-aware updates**: `check-jellyfin-sessions.sh` queries active Jellyfin viewers before applying disruptive updates
- If non-owner users are watching → postpone to `state/pending-session-updates.json`
- If only owner (theo) watching → send 5-minute warning via ntfy, then apply
- Docker updates (Transmission) are pulled and recreated automatically

### Private-services-specific behavior
- Checks multiple Docker Compose stacks under `/opt` (Filebrowser, Navidrome, Booklore, Immich, Snowflake)
- Handles images from Docker Hub, ghcr.io, lscr.io, and containers.torproject.org
- No session awareness; auto-applies based on Claude analysis
- Same health check pattern: container, Docker daemon, compose services, Tailscale, disk usage

## Directory Structure (per subsystem)

```
bin/           Shell scripts (entry points and helpers)
etc/config.sh  Shared config: container name, paths, reboot packages list, Claude budget cap, notify() and container_exec() helpers
state/         JSON persistence (last-check, health-state, pending updates, versions)
logs/          Execution logs, analysis JSON from Claude, action records
```

## Top-Level Files

```
docs/server-setup/           Server infrastructure documentation (network, firewall, container setup)
migrate-to-btrfs.sh          One-time migration script: Incus containers from ssdpool (dir) to ssd-btrfs (btrfs)
post-reboot-ipv6-setup.sh    One-time script to enable IPv6 on host and all containers after kernel reboot
```

## Key Commands

```bash
# Run a full update check cycle (what cron runs)
./appwrite-updates/bin/cron-wrapper.sh
./media-server-updates/bin/cron-wrapper.sh
./private-services-updates/bin/cron-wrapper.sh

# Run individual steps
./appwrite-updates/bin/health-check.sh
./appwrite-updates/bin/check-ubuntu-updates.sh
./appwrite-updates/bin/check-appwrite-updates.sh
./appwrite-updates/bin/smart-analyze.sh '<ubuntu_json>' '<docker_json>'

# Media server equivalents
./media-server-updates/bin/health-check.sh
./media-server-updates/bin/check-ubuntu-updates.sh
./media-server-updates/bin/check-docker-updates.sh
./media-server-updates/bin/check-jellyfin-sessions.sh

# Private services equivalents
./private-services-updates/bin/health-check.sh
./private-services-updates/bin/check-ubuntu-updates.sh
./private-services-updates/bin/check-docker-updates.sh
```

## Cron Schedule (system timezone is UTC)

| Job | Schedule (UTC) | EST Equivalent |
|---|---|---|
| Appwrite update check | `0 5,13,21 * * *` | Every 8h (midnight, 8 AM, 4 PM) |
| Appwrite scheduled reboot | `0 10 * * *` | 5 AM daily |
| Appwrite health check | `*/30 * * * *` | Every 30 min |
| Media server update check | `0 10 * * *` | 5 AM daily |
| Media server health check | `*/30 * * * *` | Every 30 min |
| Private services update check | `0 11 * * *` | 6 AM daily (staggered) |
| Private services health check | `*/30 * * * *` | Every 30 min |

## Secrets

All secrets (ntfy URLs, API keys, database passwords, S3 credentials) are stored in `etc/secrets.sh` files which are **gitignored**. Each subsystem has an `etc/secrets.sh.example` showing the required variables. The `config.sh` files source `secrets.sh` automatically.

Files with secrets that are gitignored:
- `*/etc/secrets.sh` — per-subsystem secrets (ntfy URL, API keys, DB passwords)
- `backup-common/secrets.sh` — S3 credentials for restic backups
- `private-services-updates/docker-compose.yml` — deployment file with DB passwords
- `private-services-updates/immich.env` — Immich DB password

## Important Conventions

- All script output intended for downstream consumption is **JSON**. Log messages go to stderr or log files.
- `config.sh` is sourced by every script — it defines `CONTAINER`, paths, `container_exec()`, `container_healthy()`, `notify()`, and `log()`.
- Claude CLI budget is capped at **$0.50 per analysis** (`--max-budget-usd 0.50` in smart-analyze.sh).
- Cron wrappers use `flock`/lockfiles to prevent concurrent runs and unset `CLAUDECODE` so Claude CLI works in cron context.
- Logs older than 90 days are auto-cleaned by `update-check.sh`; analysis JSONs older than 180 days.
- Health state tracking prevents notification spam — only sends alerts on state changes.
- Major version bumps in Docker images are always flagged for human review, never auto-applied.
