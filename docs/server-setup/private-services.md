# private-services Container Setup

## Overview

Incus container running Ubuntu 24.04 LTS with Docker and multiple self-hosted services.
No public IP — accessed via Tailscale or colo-net bridge.

## Network

| Interface | Address | Purpose |
|---|---|---|
| eth0 (colo-net) | 10.50.0.150 (DHCP, pinned) | Internal communication, default outbound |
| tailscale0 | - | Tailscale VPN |

Outbound traffic is masqueraded through the host's primary IP (194.26.223.226).

## Access

- **Tailscale**: via Tailscale SSH
- **Incus exec**: `incus exec private-services -- bash`

## Services

All services run as Docker Compose stacks under `/opt/`:

| Service | Description | Notes |
|---|---|---|
| Filebrowser | Web-based file manager | |
| Navidrome | Music streaming server | |
| Booklore | Book management | Uses MariaDB |
| Immich | Photo/video management | Uses PostgreSQL + Valkey |
| Snowflake | Tor pluggable transport proxy | Image from containers.torproject.org |

Images come from multiple registries: Docker Hub, ghcr.io, lscr.io, containers.torproject.org.

## Incus Config

- **Storage pool**: ssd-btrfs
- **Network**: colo-net (10.50.0.0/24, NAT enabled)
- **Profiles**: default
- **Security settings** (for Docker-in-LXC):
  - `security.nesting: true`
  - `security.syscalls.intercept.mknod: true`
  - `security.syscalls.intercept.mount: true`
  - `security.syscalls.intercept.mount.allowed: overlay,shiftfs,tmpfs,proc,sysfs`
  - `security.syscalls.intercept.setxattr: true`

## Update Management

Managed by `private-services-updates/` subsystem:
- No session awareness (unlike media-server)
- Docker images checked across all compose files under `/opt/`
- Handles digest-pinned images and variable-interpolated image names
- Auto-applies based on Claude analysis; major version bumps flagged for review

## Health Checks

Every 30 minutes, checks:
1. Container running (auto-start if down)
2. Docker daemon active (auto-start if down)
3. All compose services running (auto `docker compose up -d` if down)
4. Tailscale running
5. Disk usage < 90%
