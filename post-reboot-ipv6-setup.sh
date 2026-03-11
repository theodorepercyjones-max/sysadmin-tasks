#!/bin/bash
# Post-reboot IPv6 setup script
# Run this after rebooting with IPv6 kernel support enabled

set -euo pipefail

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

log "=== Starting IPv6 configuration ==="

# Verify IPv6 is enabled at kernel level
if [[ ! -d /proc/sys/net/ipv6 ]]; then
    echo "ERROR: IPv6 kernel module not loaded. Did you reboot after updating GRUB?"
    exit 1
fi
log "IPv6 kernel module is loaded"

# Enable IPv6 forwarding (needed for routing to containers)
sysctl -w net.ipv6.conf.all.forwarding=1
echo "net.ipv6.conf.all.forwarding = 1" > /etc/sysctl.d/99-ipv6-forward.conf
log "IPv6 forwarding enabled"

# Step 1: Configure colo-net bridge with IPv6
log "Configuring colo-net bridge..."
incus network set colo-net ipv6.address "2602:2a8:840:1::1/64"
incus network set colo-net ipv6.nat false
incus network set colo-net ipv6.routing true
incus network set colo-net ipv6.dhcp false
incus network set colo-net ipv6.dhcp.stateful false
log "colo-net IPv6: 2602:2a8:840:1::1/64"

# Step 2: Assign static IPv6 to each container
# Using addresses that mirror the IPv4 last octet for consistency
log "Assigning container IPv6 addresses..."

incus config device set appwrite-server eth0 ipv6.address=2602:2a8:840:1::217
incus config device set media-server-new eth0 ipv6.address=2602:2a8:840:1::98
incus config device set forgejo eth0 ipv6.address=2602:2a8:840:1::38
incus config device set opencode eth0 ipv6.address=2602:2a8:840:1::88
incus config device set private-services eth0 ipv6.address=2602:2a8:840:1::150

log "Container IPv6 addresses assigned"

# Step 3: Add IPv6 route on the host for the container subnet
# The host routes 2602:2a8:840:1::/64 via the colo-net bridge
# This should be handled by Incus automatically, but verify
log "Verifying host IPv6 routes..."
ip -6 route show | grep "2602:2a8:840" || log "WARNING: No IPv6 routes for container subnet"

# Step 4: Update Docker in containers to enable IPv6
log "Enabling IPv6 in container Docker daemons..."
for container in private-services media-server-new; do
    log "Updating Docker in $container..."
    incus exec "$container" -- bash -c '
        # Update Docker daemon.json for IPv6
        if [[ -f /etc/docker/daemon.json ]]; then
            # Update existing config
            jq ".ipv6 = true | .\"fixed-cidr-v6\" = \"fd00:docker::/64\"" /etc/docker/daemon.json > /tmp/daemon.json.new
            mv /tmp/daemon.json.new /etc/docker/daemon.json
        else
            cat > /etc/docker/daemon.json << DOCKEREOF
{
  "ipv6": true,
  "fixed-cidr-v6": "fd00:docker::/64",
  "iptables": true,
  "ip-forward": true,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
DOCKEREOF
        fi
        systemctl restart docker
    ' 2>/dev/null || log "WARNING: Failed to update Docker in $container"
done

# Step 5: Remove IPv6 disable from container sysctls if present
for container in private-services media-server-new appwrite-server forgejo opencode; do
    incus exec "$container" -- bash -c '
        rm -f /etc/sysctl.d/99-disable-ipv6.conf
        sysctl -w net.ipv6.conf.all.disable_ipv6=0 2>/dev/null || true
        sysctl -w net.ipv6.conf.default.disable_ipv6=0 2>/dev/null || true
    ' 2>/dev/null || log "WARNING: Could not update sysctl in $container"
done
log "Container IPv6 sysctl cleanup done"

# Step 6: Restart containers to pick up IPv6 addresses
log "Restarting containers for IPv6..."
for container in appwrite-server media-server-new forgejo opencode private-services; do
    log "Restarting $container..."
    incus restart "$container" 2>/dev/null || log "WARNING: Failed to restart $container"
done

# Wait for containers to come up
log "Waiting 30 seconds for containers to stabilize..."
sleep 30

# Step 7: Verify IPv6 connectivity
log "=== Verification ==="

# Check host IPv6
log "Host IPv6 addresses:"
ip -6 addr show enp1s0 | grep "inet6" || log "WARNING: No IPv6 on enp1s0"

# Check each container
for container in appwrite-server media-server-new forgejo opencode private-services; do
    ipv6=$(incus exec "$container" -- ip -6 addr show eth0 2>/dev/null | grep "inet6 2602" | awk '{print $2}' || echo "none")
    log "$container IPv6: $ipv6"
done

# Test external IPv6 connectivity from host
log "Testing external IPv6 connectivity from host..."
if ping -6 -c 3 -W 5 2606:4700:4700::1111 >/dev/null 2>&1; then
    log "Host IPv6 connectivity: OK (ping to Cloudflare DNS)"
else
    log "WARNING: Host IPv6 connectivity failed"
fi

# Test from a container
log "Testing IPv6 from private-services container..."
if incus exec private-services -- ping -6 -c 3 -W 5 2606:4700:4700::1111 >/dev/null 2>&1; then
    log "Container IPv6 connectivity: OK"
else
    log "WARNING: Container IPv6 connectivity failed"
fi

log "=== IPv6 setup complete ==="
log ""
log "Container IPv6 address map:"
log "  appwrite-server:  2602:2a8:840:1::217"
log "  media-server-new: 2602:2a8:840:1::98"
log "  forgejo:          2602:2a8:840:1::38"
log "  opencode:         2602:2a8:840:1::88"
log "  private-services: 2602:2a8:840:1::150"
log "  colo-net bridge:  2602:2a8:840:1::1"
log "  host (enp1s0):    2602:2a8:840::2"
log ""
log "Next steps (manual):"
log "  1. Update Caddy default_bind to include IPv6"
log "  2. Update firewall for ICMPv6"
log "  3. Reload Caddy and firewall"
