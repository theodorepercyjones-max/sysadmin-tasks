# Server Network & Firewall Documentation

## Host: bigserver

### Interfaces

| Interface | Address | Purpose |
|---|---|---|
| enp1s0 | 194.26.223.226/30 | Primary public (gateway: 194.26.223.225) |
| tailscale0 | 100.91.136.92 | Tailscale VPN |
| colo-net | 10.50.0.1/24 | Incus bridge (NAT enabled) |
| incusbr0 | 10.232.148.1/24 | Incus default bridge |
| enxbe3af2b6059f | 169.254.3.x (DHCP) | IPMI/management |

### IP Allocation

**Original /30 block**: 194.26.223.224/30
- .225 = gateway (ISP router)
- .226 = host (primary)

**Additional /29 block**: 88.216.2.136/29
- .136 = network address
- .137 = **gateway (ISP router)** — NOT usable as a host/container IP
- .138 = appwrite-server (macvlan on eth1)
- .139 = available
- .140 = available
- .141 = available
- .142 = available
- .143 = broadcast

**Important**: The /29 gateway is 88.216.2.137, which is the ISP router's IP on this subnet.
The ISP router (MAC 18:fd:74:80:f9:27) serves as the gateway for both the /30 (194.26.223.225)
and the /29 (88.216.2.137). Both outbound and inbound traffic on the /29 work correctly
when using .138-.142 with .137 as the gateway.

### IPv6

IPv6 infrastructure is provisioned but may not be active on all containers. A setup script exists at
`/home/theo/sysadmin-tasks/post-reboot-ipv6-setup.sh` to enable IPv6 after a kernel reboot.

When enabled:
- Host (enp1s0): `2602:2a8:840::2`
- colo-net bridge: `2602:2a8:840:1::1/64`
- Container addresses mirror IPv4 last octets (e.g., appwrite-server → `::217`)
- Docker daemons in containers get `fd00:docker::/64` for internal IPv6
- IPv6 forwarding enabled on host (`net.ipv6.conf.all.forwarding=1`)

When disabled (default after fresh install):
- Kernel parameter: `ipv6.disable=1` in GRUB (`/etc/default/grub`)
- Sysctl: `/etc/sysctl.d/99-disable-ipv6.conf`

## Public IP Assignment via Macvlan

Containers that need their own public IP use a **macvlan** NIC on `enp1s0`, managed via the
`public-ip` Incus profile. This gives each container a direct L2 presence on the physical
network with its own MAC address.

### How it works

- **Inbound**: ISP gateway ARPs for the container's public IP on enp1s0. The macvlan
  interface responds with its own MAC. Traffic goes directly to the container on eth1.
- **Outbound from public IP**: Policy routing inside the container (`ip rule from <public-ip>
  table 100`) sends traffic with the public source IP out through eth1 (macvlan) directly
  to the gateway (88.216.2.137).
- **Outbound (default)**: Traffic not bound to the public IP uses eth0 (colo-net) and is
  masqueraded through the host's primary IP (194.26.223.226).
- **Host route**: A /32 host route on the host (`<public-ip>/32 via <colo-net-ip> dev colo-net`)
  provides a backup path for any inbound traffic that arrives at the host's MAC instead
  of the macvlan's MAC.

### Macvlan host isolation caveat

The host and macvlan containers **cannot communicate via the public IPs** over enp1s0.
This is a known macvlan limitation. Use the colo-net bridge (10.50.0.0/24) for
host-to-container communication instead.

### Key components

| Component | Purpose |
|---|---|
| `public-ip` Incus profile | Adds macvlan NIC (eth1) on enp1s0 to any container |
| Container netplan (`/etc/netplan/50-public.yaml`) | Static IP + policy routing on eth1 |
| `public-ip-routes.service` (host systemd) | Persists /32 host routes for public IPs |

## Host Firewall

Config: `/etc/nftables-host-firewall.conf`
Loader: `/usr/local/sbin/nft-host-firewall.sh` (deletes table then reloads)
Service: `nft-host-firewall.service` (systemd oneshot, enabled)

Reload: `sudo systemctl reload nft-host-firewall`

### Table: inet host-firewall

Separate table, does NOT flush ruleset. Coexists with Tailscale (ip filter)
and Incus (inet incus) managed tables. Priority -10 (evaluated before default).

**Input chain** (policy drop):
- conntrack established/related
- loopback, ICMP
- tailscale0: full trust
- colo-net, incusbr0: full trust (Incus bridges)
- enxbe3af2b6059f: full trust (IPMI)
- tcp/80, tcp/443: public HTTP/S (Caddy on host)
- udp/41641: Tailscale/WireGuard
- Everything else: rate-limited log + drop

**Forward chain** (policy accept): Incus and Tailscale manage their own rules.

**Output chain** (policy accept): all outbound allowed.

## Incus Containers

| Name | IP (colo-net) | Tailscale IP | Public IP | IPv6 (colo-net) | Purpose |
|---|---|---|---|---|---|
| forgejo | 10.50.0.38 | 100.71.101.12 | - | 2602:2a8:840:1::38 | Git server |
| media-server-new | 10.50.0.98 | 100.95.63.73 | - | 2602:2a8:840:1::98 | Jellyfin, Transmission, Tailscale |
| opencode | 10.50.0.88 | 100.120.213.16 | - | 2602:2a8:840:1::88 | Dev environment |
| appwrite-server | 10.50.0.217 | 100.101.130.16 | 88.216.2.138 | 2602:2a8:840:1::217 | Appwrite backend |
| private-services | 10.50.0.150 | - | - | 2602:2a8:840:1::150 | Filebrowser, Navidrome, Booklore, Immich, Snowflake |

## Adding a New Container with a Public IP

1. Pick next available IP from the /29 (e.g., 88.216.2.139)

2. Apply the `public-ip` profile to the container:
   ```bash
   incus profile add <container-name> public-ip
   ```

3. Pin the container's colo-net IP (DHCP reservation):
   ```bash
   incus config device set <container-name> eth0 ipv4.address=<colo-net-ip>
   ```

4. Create `/etc/netplan/50-public.yaml` inside the container:
   ```yaml
   network:
     version: 2
     ethernets:
       eth1:
         addresses:
           - <public-ip>/29
         nameservers:
           addresses:
             - 1.1.1.1
             - 8.8.8.8
         routes:
           - to: default
             via: 88.216.2.137
             table: 100
           - to: 88.216.2.136/29
             scope: link
             table: 100
         routing-policy:
           - from: <public-ip>
             table: 100
   ```
   Then: `chmod 600 /etc/netplan/50-public.yaml && netplan apply`

5. Add a host route in `/etc/systemd/system/public-ip-routes.service`:
   ```
   ExecStart=/usr/sbin/ip route replace <public-ip>/32 via <colo-net-ip> dev colo-net
   ```
   Then: `systemctl daemon-reload && ip route replace <public-ip>/32 via <colo-net-ip> dev colo-net`

6. Verify:
   - Inbound: `ping <public-ip>` from external machine
   - Outbound: `curl --interface <public-ip> https://ifconfig.me` from inside the container

## Key Config Files

| File | Purpose |
|---|---|
| `/etc/netplan/00-installer-config.yaml` | Host network config (194.26.223.226/30 only) |
| `/etc/nftables-host-firewall.conf` | Host firewall rules |
| `/usr/local/sbin/nft-host-firewall.sh` | Firewall reload script |
| `/etc/systemd/system/nft-host-firewall.service` | Firewall systemd unit |
| `/etc/systemd/system/public-ip-routes.service` | Host routes for container public IPs |
| `/etc/default/grub` | GRUB config (ipv6.disable=1) |
| `/etc/sysctl.d/99-disable-ipv6.conf` | Sysctl IPv6 disable |
| `/etc/caddy/Caddyfile` | Caddy reverse proxy config |
