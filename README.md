# Parahub Mesh

Custom OpenWrt firmware for self-organizing mesh networks using **batman-adv** (L2) and **Yggdrasil** (overlay). Nodes auto-configure on first boot with zero manual setup.

**[Firmware & downloads](https://parahub.io/mesh)** · **[Live coverage map](https://parahub.io/map?fit=mesh)** · **[Documentation](https://parahub.io/docs/mesh)** · **[Getting started (A4)](https://parahub.io/print/mesh.html)** · **[Peering agreement](PEERING.md)**

## Architecture

```
                    Internet
                       |
              [Bumblebee nodes]         ← L3 gateways (WireGuard VPN, guest isolation, DoH)
                 /    |    \
            batman-adv mesh (802.11s)   ← neutral L2 transport: guest VLAN + transit VLAN
               /      |      \
           [Bee nodes]                  ← L2 relays (minimal, low-power)
```

Two node roles:

| Role | Function | Packages | Devices |
|------|----------|----------|---------|
| **Bumblebee** | L3 Gateway — full stack | batman-adv, Yggdrasil, WireGuard, GRE, tc, DoH | AXT1800, MT3000, MT6000, AX53U, AP3000 Outdoor |
| **Bee** | L2 Transport — mesh relay | batman-adv, Yggdrasil | AR300M16, CPE710 |

### Neutral transport

The mesh carries nothing private. `bat0` is a member of no bridge; it carries exactly two
tagged VLANs plus the link-local overlay: **guest** (`bat0.10`) and **node-to-node transit**
(`bat0.30`). Each node's private LAN (`br-private` — LAN ports and the private AP) stays
local to that node, so the mesh SAE key can be public — it encrypts radio frames and keeps
strangers off the transport, and it unlocks nobody's LAN. Private L2 between buildings is an
explicit per-owner tunnel instead (see [Same-owner bonding](#same-owner-bonding)).

### Network layout per node

- **Private WiFi** (`Parahub`, 5GHz) — WPA3/SAE, password generated per node on a fresh flash (shown and changed in the platform UI), 802.11r/k/v seamless roaming across the owner's nodes
- **Public WiFi** (`parahub.io/free`, 2.4GHz) — open network, client-isolated, carried mesh-wide on the guest VLAN to the elected gateway
- **IoT WiFi** (`<private SSID>-IoT`, 2.4GHz, Bumblebee, off by default) — WPA2 on its own subnet for the owner's appliances (relays, weather stations, air conditioners). They get the internet and answer the private LAN, but reach neither it nor the node, guests, the overlay, or any private range on the WAN side. Switched on and renamed from the platform UI
- **Mesh backhaul** (802.11s on both bands) — SAE-encrypted, batman-adv BATMAN_V routing. A peering forms only with a neighbour heard at −90 dBm or better. On 2.4 GHz batman-adv broadcasts at 12 Mbit/s instead of 1 and probes each neighbour every 2 s instead of every 500 ms, so its own traffic leaves the channel to clients; both are settings of the sending node, so nodes with and without them mesh together
- **Transit plane** (`bat0.30`, flat `172.30.0.0/16`) — node uplink: a node with no internet line of its own routes through one that has. The host part is derived from the node's mesh MAC — no DHCP, no host routes
- **Yggdrasil overlay** — IPv6 management plane, OTA updates, Parahub services at full speed
- **Status page** (`http://node.parahub.net`) — read-only live node status for guests and LAN clients (see below)

### Internet paths

```
Guest device  → parahub.io/free → guest zone   → policy routing (table 100) → WireGuard VPN → exit
WAN-less node → transit VLAN    → transit zone → policy routing (table 100) → WireGuard VPN → exit
```

Both end in a VPN tunnel, never in a node owner's raw WAN: there is deliberately no
`transit → wan` forwarding, and with no VPN reachable the traffic is isolated instead. The
tunnel is auto-configured via heartbeat API once the node is admitted (see below). DNS is
forwarded through VPN (no leak).

## Supported devices

| Device | Target | Role | Notes |
|--------|--------|------|-------|
| GL.iNet GL-AXT1800 (Slate AX) | qualcommax/ipq60xx | Bumblebee | WiFi 6, 512MB RAM |
| GL.iNet GL-MT3000 (Beryl AX) | mediatek/filogic | Bumblebee | WiFi 6, compact |
| GL.iNet GL-MT6000 (Flint 2) | mediatek/filogic | Bumblebee | WiFi 6, 1GB RAM |
| Asus RT-AX53U | ramips/mt7621 | Bumblebee | WiFi 6, DSA switch |
| Cudy AP3000 Outdoor V1 | mediatek/filogic | Bumblebee | WiFi 6 dual-band, outdoor IP65, single PoE |
| GL.iNet GL-AR300M16 (16MB) | ath79/generic | Bee | Tiny, 2.4GHz only |
| TP-Link CPE710 v1 | ath79/generic | Bee | 5GHz outdoor, 23dBi directional |

## Building

### Prerequisites

- Linux x86_64
- `wget`, `zstd`, `make`, `python3`
- `MESH_HEARTBEAT_KEY` in environment or in `/opt/parahub/.env`

### Build firmware

```bash
./scripts/build.sh <device>
```

The script automatically downloads the OpenWrt Image Builder on first run (~1.5GB per target).

**Examples:**

```bash
./scripts/build.sh axt1800      # GL-AXT1800 Bumblebee
./scripts/build.sh cpe710       # CPE710 Bee
./scripts/build.sh mt6000       # GL-MT6000 Bumblebee

# Custom OpenWrt version
OPENWRT_VERSION=25.12.5 ./scripts/build.sh mt3000   # default: 25.12.6

# Extra packages
PACKAGES_EXTRA="nano htop" ./scripts/build.sh axt1800
```

Output firmware lands in `output/`. A `manifest.json` is maintained for OTA updates.

### Your own island

An *island* is one self-contained mesh community: its own backend, domain and firmware
feed. Its identity is build-time — copy [`island.conf.example`](island.conf.example) to
`island.conf` (gitignored, so it never lands in the repo), set the apex domain, the backend's
Yggdrasil address and peers, the mesh id + SAE key, the SSIDs and the status-page domain,
then rebuild. Nodes then phone home to *your* backend and update from *your* feed. Without
`island.conf` the build uses the parahub.io defaults.

### Flash

Standard OpenWrt sysupgrade:

```bash
sysupgrade -v /tmp/openwrt-*-sysupgrade.bin
```

Or via LuCI web UI: System > Backup/Flash Firmware.

## After flashing — getting started

First boot is zero-touch: the node configures itself, meshes with any Parahub node in
radio range and phones home within ~5 minutes. A node the backend has never seen waits
there for the fleet operator to admit it: until then it gets no VPN tunnel, no part in the
guest-gateway election and no bond, and works as a local router. Once admitted it appears
in [parahub.io/iot](https://parahub.io/iot) and its next heartbeat sets up the rest.

For the host/installer side — node roles, which port takes the internet on each device,
cabling do & don't, WiFi networks, address recognition, speed tiers and human-level
troubleshooting — see the one-page getting-started sheet:

- **Live version** (always current): <https://parahub.io/print/mesh.html>
- **Offline copy** (synced on every release): [`docs/getting-started.html`](docs/getting-started.html) — open in a browser; Ctrl+P prints it as a single A4.

The sheet describes a node operating inside the Parahub fleet (managed from
parahub.io/iot). If you run your own backend, read it as the reference deployment.

## How it works

### Zero-touch first boot

The `99-parahub-mesh` uci-defaults script runs once on first boot and configures everything:

1. **Identity** — derives hostname, unique subnets and transit address from hardware MAC (`Parahub-XXXX`)
2. **Network** — batman-adv mesh outside any bridge, local private bridge, guest and transit VLANs, guest isolation (Bumblebee), WireGuard stub
3. **WiFi** — dual-band mesh backhaul, private AP (802.11r roaming), public AP
4. **Firewall** — zone-based (lan/guest/iot/transit/wan/vps_gateway/yggdrasil on a Bumblebee; a Bee has no guest or VPN zone), guest kill-switch, transit input rejected except ping, neighbour discovery, overlay peering and bond setup
5. **Services** — heartbeat (5min), gateway health check (2min), OTA updates (nightly), status page (second uhttpd on `:8080`)
6. **Yggdrasil** — generates node keys, connects to VPS peers (Bumblebee) or multicast (Bee)

### OTA updates

Nodes check `manifest.json` nightly, compare SHA256, and auto-sysupgrade. Node identity (MAC, subnets, keys) is preserved across updates via `sysupgrade.conf`.

### Heartbeat

Every 5 minutes, nodes phone home to the Parahub API with status: uptime, clients, batman neighbors and per-link throughput (topology reporting), Yggdrasil address, burned-in hardware MACs (label-based claiming), and — on the elected guest terminator — current guest DHCP leases. The API answers an admitted node with VPN configuration, sharing budgets, the guest-gateway election result, the same-owner bond config, paid client lists, the owner's WiFi block list for the node, the node's map coordinates, and firmware update info.

Beats are also triggered out of band — by a guest DHCP lease and by guest-interface bringup — so a device with a full-speed pass is unshaped within seconds of joining instead of at the next scheduled beat.

The heartbeat also restarts a WAN that never came up at boot (link up, interface neither up nor pending): a link bounce after two beats, at most three per boot.

### Gateway election

Two mechanisms, one per concern:

- **Internet gateway (local)** — `parahub-gw-check` monitors WireGuard tunnel health. A healthy tunnel makes the node an exit for the transit plane: it claims the `10.250.250.1/32` anycast address there, so a WAN-less node reaches the nearest healthy exit without configuration. batman-adv's own `gw_mode=server` is set only on the node that *also* terminates the guest network — batman's gateway DHCP redirect is not VLAN-aware, so a second advertiser would black-hole guest leases.
- **Guest terminator (server-side)** — the heartbeat API elects exactly one Bumblebee per mesh island to serve guest-VLAN DHCP and terminate guest traffic into its VPN; `parahub-guest-gateway` applies the result. A single DHCP server per shared guest VLAN — no lease racing between Bumblebees.

### Same-owner bonding

Nodes that belong to the same owner on the same island are joined into a single private
L2 — a GRETAP tunnel inside WireGuard, riding the transit VLAN and bridged into `br-private`
at both ends. Two buildings behave as one LAN (file shares, printers, casting, mDNS
discovery) while everyone else on the mesh still sees only neutral transport. The backend
computes one hub and its spokes per owner per island — preferring a node with its own
internet line — and ships the result in the heartbeat reply; `parahub-bond` applies it
idempotently and replays the last config on boot. Exactly one DHCP master per bond: spokes
suppress their private pool and restore it if the bond disappears, so a broken tunnel never
leaves a building without leases. MTU chain 1610 (`bat0`) > 1542 (WireGuard) > 1500 (GRETAP)
— full-size Ethernet frames cross buildings and batman-adv fragments them over the radios.
The IoT network rides the same bond in a tunnel of its own, so an appliance on any of the
owner's nodes leases from the hub's IoT pool.

When two of the owner's nodes share one house LAN, the bond runs over that cable instead of
the radio, and falls back to the mesh by itself when the mesh carries the tunnel and the
cable does not. A peer that is simply off or rebooting keeps the cable, so a spoke's reboot
does not move the pair onto the radio. Two shapes count as one house LAN: both WAN ports
behind the same upstream router, or a spoke's WAN port on a switch behind the hub's LAN.
Heartbeats report the WAN address and a hash of the WAN gateway's MAC, and the backend pairs
only nodes that match one of the two shapes — two houses that both number their LAN
192.168.1.0/24 are not one LAN. A node whose WAN port would carry the same MAC as its LAN
ports or one of its radios (some models share one MAC across every port, some give the WAN a
radio's base address) gets a distinct WAN MAC, so a spoke behind the hub is never one
address in two places.

### Wired mesh

Opt-in, one LAN port at a time: the chosen port becomes a batman-adv interface (the mesh
over a cable, e.g. two nodes on one switch), the other LAN ports stay on the private bridge.
It is not a default because batman-adv over Ethernet is unencrypted — anyone on that L2 can
join the transport, which on the owner's own switch is the owner's call. Toggled per port
from the platform UI or with `parahub-wired-mesh on <port>` / `off [<port>]`; the choice
survives OTA updates. Never connect two nodes' LAN ports to one switch without wired mesh on
exactly those ports: two private bridges joined by both the cable and the bond make an L2
loop.

### Guest status page

Every node serves a read-only status page at `http://node.parahub.net` — exit state, neighbor radio links, the visitor's own speed tier, and a link to the node's spot on the coverage map. It keeps working with the internet down. The page runs as a second uhttpd instance (`:8080`, docroot `/www-status`), so LuCI stays unreachable from the guest zone as before. Resolution is split-horizon: the node's own dnsmasq plus a `10.255.255.1/32` loopback anycast on every node — plain routing delivers guests to the elected terminator's page and LAN clients to their own node's. The name is deliberately plain HTTP outside `parahub.io`: the platform serves HSTS covering its subdomains, which would force-upgrade the page to https that the guest zone rejects.

## Scripts

| Script | Description |
|--------|-------------|
| `parahub-heartbeat` | Status reporting + VPN auto-config |
| `parahub-autoupdate` | OTA firmware updates with SHA256 verification |
| `parahub-gw-check` | Gateway health monitoring, transit anycast, batman-adv mode, mesh-fallback routing |
| `parahub-guest-gateway` | Applies the per-island guest-gateway election result — toggles guest-VLAN DHCP (called by heartbeat) |
| `parahub-bond` | Same-owner private L2 — GRETAP-over-WireGuard tunnels applied from the heartbeat reply, over the house LAN when there is one |
| `parahub-wired-mesh` | Per-port wired mesh — `status`, `on <port>`, `off [<port>]` |
| `parahub-speed-control` | Per-client bandwidth shaping on guest network |
| `parahub-wifi-block` | Stations this node's access points refuse — the owner's per-node list from the platform (kept across updates, re-armed after every radio start) and a two-hour ban for a station that floods authentication requests and never acknowledges a reply |
| `parahub-vps-setup` | WireGuard tunnel configuration (called by heartbeat) |
| `parahub-mullvad` | Optional Mullvad VPN for lower-latency guest exit; revokes every key it stops using, so removed and re-set-up nodes free their slots on the account |
| `parahub-ygg-acl` | Yggdrasil inbound access control (nftables whitelist) |

## Peering Agreement

The firmware source is [MIT](LICENSE) licensed. The *network* — the free transit that
nodes donate to each other and to guests — follows the
[Parahub Mesh Peering Agreement](PEERING.md), adopted from the
[Pico Peering Agreement v1.0](https://picopeer.net) (CC0).

That agreement is a **draft pending legal review and is not yet in force**: it states how
the mesh is meant to work and how guest data is handled, and it binds no node owner until
a final version is adopted. Section 5.5 states where traffic exits and the position of an
owner whose equipment merely relays it — guest traffic, a WAN-less node's uplink, the
overlay and same-owner tunnels alike. What a node reports about itself and about connected
guests is described in section 5.7 and in the
[Privacy Policy](https://parahub.io/about/privacy).

## License

[MIT](LICENSE) — firmware source code. See [PEERING.md](PEERING.md) for the network peering terms.
