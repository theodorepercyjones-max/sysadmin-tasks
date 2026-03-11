# media-server-new Container Setup

## Overview

Incus container running Ubuntu 24.04 LTS with Docker, Tailscale, Jellyfin (native), and Transmission (Docker).
No public IP — accessed via Tailscale or colo-net bridge.

## Network

| Interface | Address | Purpose |
|---|---|---|
| eth0 (colo-net) | 10.50.0.98 (DHCP, pinned) | Internal communication, default outbound |
| tailscale0 | 100.95.63.73 | Tailscale VPN |

Outbound traffic is masqueraded through the host's primary IP (194.26.223.226).

## Access

- **Tailscale**: `ssh 100.95.63.73` or via Tailscale SSH
- **Incus exec**: `incus exec media-server-new -- bash`
- **Jellyfin web UI**: `http://100.95.63.73:8096` (Tailscale)

## Services

| Service | Type | Port | Notes |
|---|---|---|---|
| Jellyfin | Native (apt) | 8096 | Media streaming server |
| Transmission | Docker (haugene/transmission-openvpn) | 9091 | Torrent client with VPN |
| Tailscale | Native | - | VPN mesh |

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

Managed by `media-server-updates/` subsystem with session-aware updates:
- Jellyfin updates check for active viewers before applying
- Non-owner sessions cause updates to be postponed
- Owner-only sessions get a 5-minute warning via ntfy before update
- Transmission Docker image is pulled and recreated automatically

## Jellyfin API

API key: configured in `media-server-updates/etc/config.sh`
Base URL: `http://localhost:8096` (from inside container)
Used by `check-jellyfin-sessions.sh` to query active video sessions.
