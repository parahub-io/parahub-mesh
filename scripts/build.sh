#!/bin/bash
# Parahub Mesh Firmware Builder
# Uses OpenWrt Image Builder to create custom firmware with mesh packages.
#
# Usage: ./scripts/build.sh <device>
# Example: ./scripts/build.sh axt1800

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

OPENWRT_VERSION="${OPENWRT_VERSION:-25.12.6}"
PARAHUB_BUILD="${PARAHUB_BUILD:-84}"
FIRMWARE_VERSION="${OPENWRT_VERSION}-ph${PARAHUB_BUILD}"

# ============================================================================
# Island identity (island.conf)
# ============================================================================
# Defaults below = the parahub.io island. An operator running their OWN island
# (own backend, own domain) copies island.conf.example -> island.conf
# (gitignored) and overrides. The values are baked into every image as
# /etc/parahub/home, sourced by uci-defaults and the parahub-* scripts.

HOME_DOMAIN="parahub.io"
HOME_YGG="<YGG_ADDR_MAIN>"
YGG_PEERS="tls://<NUREMBERG_VPS_IP>:443 tls://<MADRID_VPS_IP>:443"
STATUS_DOMAIN="node.parahub.net"
MESH_ID="parahub.io/mesh"
MESH_KEY="ndIPclyqSn9LaCki"
FREE_SSID="parahub.io/free"
PRIVATE_SSID="Parahub"
WIFI_COUNTRY="PT"

ISLAND_CONF="${ISLAND_CONF:-${PROJECT_DIR}/island.conf}"
if [ -f "$ISLAND_CONF" ]; then
    # shellcheck source=/dev/null
    . "$ISLAND_CONF"
fi

# The values travel through a sourced shell file, sed replacements and uci
# heredocs — keep them free of characters that would break those layers.
for var in HOME_DOMAIN HOME_YGG YGG_PEERS STATUS_DOMAIN MESH_ID MESH_KEY FREE_SSID PRIVATE_SSID WIFI_COUNTRY; do
    case "${!var}" in
        *"'"* | *'&'* | *'|'* | *'\'* | *$'\n'*)
            echo "Error: island.conf: $var must not contain quotes, &, |, backslash or newlines" >&2
            exit 1
            ;;
    esac
done
if [ "${#MESH_KEY}" -lt 8 ] || [ "${#MESH_KEY}" -gt 63 ]; then
    echo "Error: island.conf: MESH_KEY must be 8-63 characters (SAE passphrase)" >&2
    exit 1
fi
if ! [[ "$WIFI_COUNTRY" =~ ^([A-Z]{2}|00)?$ ]]; then
    echo "Error: island.conf: WIFI_COUNTRY must be an ISO 3166-1 alpha-2 code (e.g. PT), 00 or empty" >&2
    exit 1
fi
case "$STATUS_DOMAIN" in
    *".${HOME_DOMAIN}")
        echo "WARNING: STATUS_DOMAIN is under HOME_DOMAIN — if the platform serves" >&2
        echo "         HSTS includeSubDomains, the plain-HTTP guest status page is" >&2
        echo "         unreachable for anyone who ever visited the platform." >&2
        ;;
esac

# Where built images + manifest land. Override (OUTPUT_DIR=/path ./build.sh ...)
# to stage a build without touching the live output/ the fleet OTAs from — the
# image filenames only encode OPENWRT_VERSION, so two PARAHUB_BUILD numbers on
# the same base collide in one dir and break the published manifest's SHAs.
OUTPUT_DIR="${OUTPUT_DIR:-${PROJECT_DIR}/output}"

# ============================================================================
# Device Database (device → target/subtarget + Image Builder profile)
# ============================================================================

device_config() {
    local device="$1"
    # Radio facts per model, shipped as /etc/parahub/radio: OUTDOOR=1 marks a
    # fixed outdoor unit, TXPOWER_2G is the 2.4 GHz power in dBm.
    OUTDOOR="0"
    TXPOWER_2G="20"
    case "$device" in
        axt1800)
            OPENWRT_TARGET="qualcommax/ipq60xx"
            PROFILE="glinet_gl-axt1800"
            FIRMWARE_ROLE="bumblebee"
            PORT_MAP="dsa"
            ;;
        mt3000)
            OPENWRT_TARGET="mediatek/filogic"
            PROFILE="glinet_gl-mt3000"
            FIRMWARE_ROLE="bumblebee"
            PORT_MAP="eth0:wan eth1:lan"
            ;;
        mt6000)
            OPENWRT_TARGET="mediatek/filogic"
            PROFILE="glinet_gl-mt6000"
            FIRMWARE_ROLE="bumblebee"
            # Flint 2 is DSA: eth1 = 2.5G WAN, lan1-lan5 behind the MT7531
            # switch; eth0 is the DSA conduit and never carries user traffic.
            PORT_MAP="eth1:wan lan1:lan lan2:lan lan3:lan lan4:lan lan5:lan"
            ;;
        ax53u)
            OPENWRT_TARGET="ramips/mt7621"
            PROFILE="asus_rt-ax53u"
            FIRMWARE_ROLE="bumblebee"
            PORT_MAP="dsa"
            ;;
        ar300m16)
            OPENWRT_TARGET="ath79/generic"
            PROFILE="glinet_gl-ar300m16"
            FIRMWARE_ROLE="bee"
            PORT_MAP="eth0:lan eth1:wan"
            ;;
        cpe710)
            OPENWRT_TARGET="ath79/generic"
            PROFILE="tplink_cpe710-v1"
            FIRMWARE_ROLE="bee"
            PORT_MAP="eth0:lan eth1:wan"
            ;;
        ap3000outdoor)
            OPENWRT_TARGET="mediatek/filogic"
            PROFILE="cudy_ap3000outdoor-v1"
            FIRMWARE_ROLE="bumblebee"
            PORT_MAP="eth0:wan"
            # Mounted outdoors: in the EU 5150-5350 MHz is not for fixed
            # outdoor installations, so its 5 GHz radio stays off.
            OUTDOOR="1"
            ;;
        *)
            return 1
            ;;
    esac
}

# ============================================================================
# Packages
# ============================================================================

# Bee (L2 Transport): mesh relay with Yggdrasil for management
PACKAGES_BEE=(
    kmod-batman-adv
    batctl-full
    wpad-openssl
    -wpad-basic-mbedtls
    -wpad-mesh-mbedtls
    yggdrasil
    tc-full
    kmod-ifb
    kmod-sched
    luci
    curl
)

# Bumblebee (L3 Gateway): full stack — overlay, VPN, guest isolation, diagnostics
PACKAGES_BUMBLEBEE=(
    kmod-batman-adv
    batctl-full
    wpad-openssl
    -wpad-basic-mbedtls
    -wpad-mesh-mbedtls
    yggdrasil
    kmod-gre
    kmod-gre6
    kmod-wireguard
    wireguard-tools
    luci-proto-wireguard
    https-dns-proxy
    tc-full
    kmod-ifb
    kmod-sched
    luci
    tcpdump
    iperf3
    iwinfo
    curl
)

# ============================================================================
# Functions
# ============================================================================

usage() {
    echo "Usage: $0 <device>"
    echo ""
    echo "Devices:                                                          Role"
    echo "  axt1800   GL.iNet GL-AXT1800 (Slate AX)    qualcommax/ipq60xx  Bumblebee"
    echo "  mt3000    GL.iNet GL-MT3000 (Beryl AX)      mediatek/filogic   Bumblebee"
    echo "  mt6000    GL.iNet GL-MT6000 (Flint 2)       mediatek/filogic   Bumblebee"
    echo "  ax53u     Asus RT-AX53U                    ramips/mt7621       Bumblebee"
    echo "  ar300m16  GL.iNet GL-AR300M16-EXT (16MB)   ath79/generic       Bee"
    echo "  cpe710    TP-Link CPE710 v1 (5GHz outdoor)  ath79/generic      Bee"
    echo "  ap3000outdoor  Cudy AP3000 Outdoor V1        mediatek/filogic   Bumblebee"
    echo ""
    echo "Roles:"
    echo "  Bumblebee  L3 Gateway — full stack (yggdrasil, VPN, guest isolation, SQM, DoH)"
    echo "  Bee        L2 Transport — minimal mesh relay (batman-adv, luci, heartbeat)"
    echo ""
    echo "OpenWrt version: ${OPENWRT_VERSION} (override with OPENWRT_VERSION env var)"
    echo ""
    echo "Environment variables:"
    echo "  OPENWRT_VERSION  OpenWrt release (default: ${OPENWRT_VERSION})"
    echo "  PACKAGES_EXTRA   Additional packages (space-separated)"
    exit 1
}

builder_dir() {
    echo "${PROJECT_DIR}/imagebuilder-${OPENWRT_VERSION}-${OPENWRT_TARGET//\//-}"
}

download_builder() {
    local dir
    dir="$(builder_dir)"

    if [ -d "$dir" ]; then
        echo "Image Builder already downloaded at ${dir##*/}, skipping..."
        return
    fi

    # OpenWrt 25.x uses .tar.zst, older uses .tar.xz
    local base_url="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${OPENWRT_TARGET}/openwrt-imagebuilder-${OPENWRT_VERSION}-${OPENWRT_TARGET//\//-}.Linux-x86_64"
    echo "Downloading OpenWrt Image Builder ${OPENWRT_VERSION} for ${OPENWRT_TARGET}..."
    mkdir -p "$dir"

    if wget -q --spider "${base_url}.tar.zst" 2>/dev/null; then
        wget -q --show-progress -O- "${base_url}.tar.zst" | zstd -d | tar -x --strip-components=1 -C "$dir"
    else
        wget -q --show-progress -O- "${base_url}.tar.xz" | tar -xJ --strip-components=1 -C "$dir"
    fi
}

# The Image Builder up to 25.12.6 takes everything after the first '=' in a
# package's apk tags as its ABI suffix. Since December 2026 packages in the
# 25.12 feed carry a second tag, and the rest of the line ends up on the
# install command as a package of its own ("unable to select packages:
# openwrt:section"). Parses that one tag, like openwrt 2781973f34 does; a
# builder that ships the fix no longer has the line.
patch_builder() {
    sed -i 's@| grep openwrt:abiversion | awk -F= .*exit}.)$@| tr " " "\\n" | grep "^openwrt:abiversion=" | cut -d= -f2 | head -n1)@' \
        "$(builder_dir)/Makefile"
}

build_firmware() {
    local dir
    dir="$(builder_dir)"

    # Select package list by role
    local packages
    if [ "$FIRMWARE_ROLE" = "bee" ]; then
        packages="${PACKAGES_BEE[*]} ${PACKAGES_EXTRA:-}"
    else
        packages="${PACKAGES_BUMBLEBEE[*]} ${PACKAGES_EXTRA:-}"
    fi

    # Create temp FILES dir with role marker + version/profile
    local tmpfiles
    tmpfiles=$(mktemp -d)
    cp -a "${PROJECT_DIR}/files/"* "$tmpfiles/"
    mkdir -p "$tmpfiles/etc/parahub"
    echo "$FIRMWARE_ROLE" > "$tmpfiles/etc/parahub/role"
    echo "$FIRMWARE_VERSION" > "$tmpfiles/etc/parahub/version"
    echo "$PROFILE" > "$tmpfiles/etc/parahub/profile"
    echo "$PORT_MAP" > "$tmpfiles/etc/parahub/port_map"
    printf "OUTDOOR='%s'\nTXPOWER_2G='%s'\n" "$OUTDOOR" "$TXPOWER_2G" > "$tmpfiles/etc/parahub/radio"

    # Island identity — ships inside the image (NOT in sysupgrade.conf), so it
    # re-arrives with every OTA: build-time state, like role/version above.
    {
        echo "# Island identity — generated by build.sh from island.conf, do not edit"
        echo "HOME_DOMAIN='${HOME_DOMAIN}'"
        echo "HOME_YGG='${HOME_YGG}'"
        echo "YGG_PEERS='${YGG_PEERS}'"
        echo "STATUS_DOMAIN='${STATUS_DOMAIN}'"
        echo "MESH_ID='${MESH_ID}'"
        echo "MESH_KEY='${MESH_KEY}'"
        echo "FREE_SSID='${FREE_SSID}'"
        echo "PRIVATE_SSID='${PRIVATE_SSID}'"
        echo "WIFI_COUNTRY='${WIFI_COUNTRY}'"
    } > "$tmpfiles/etc/parahub/home"

    # The guest status page is static HTML (no shell to source /etc/parahub/
    # home at runtime) — bake the island's links and branding in at build
    # time. A no-op byte-wise for the default island.
    sed -i \
        -e "s|parahub\.io|${HOME_DOMAIN}|g" \
        -e "s|Parahub Mesh|${PRIVATE_SSID} Mesh|g" \
        "$tmpfiles/www-status/index.html"

    # Inject secrets (never stored in git — read from env or /opt/parahub/.env)
    local hb_key="${MESH_HEARTBEAT_KEY:-$(grep '^MESH_HEARTBEAT_KEY=' /opt/parahub/.env 2>/dev/null | cut -d= -f2)}"
    if [ -z "$hb_key" ]; then
        echo "Error: MESH_HEARTBEAT_KEY not found in env or /opt/parahub/.env" >&2
        rm -rf "$tmpfiles"
        exit 1
    fi
    echo "HEARTBEAT_KEY=${hb_key}" > "$tmpfiles/etc/parahub/secrets"
    chmod 600 "$tmpfiles/etc/parahub/secrets"

    echo "Building firmware for profile: ${PROFILE}"
    echo "Role: ${FIRMWARE_ROLE}"
    echo "Packages: ${packages}"
    echo "Custom files: ${tmpfiles}"

    make -C "$dir" image \
        PROFILE="$PROFILE" \
        PACKAGES="$packages" \
        FILES="$tmpfiles" \
        BIN_DIR="${OUTPUT_DIR}"

    rm -rf "$tmpfiles"

    # Ensure output files are world-readable (served by nginx)
    chmod 644 "${OUTPUT_DIR}/"* 2>/dev/null || true

    echo ""
    echo "Build complete! Firmware images:"
    ls -lh "${OUTPUT_DIR}/"*.bin 2>/dev/null || true
    ls -lh "${OUTPUT_DIR}/"*.img* 2>/dev/null || true
    ls -lh "${OUTPUT_DIR}/"*.itb 2>/dev/null || true

    # Update manifest.json with this device's sysupgrade info
    update_manifest
}

update_manifest() {
    local manifest="${OUTPUT_DIR}/manifest.json"
    local sysupgrade_file sha256

    # Find the sysupgrade.bin for this profile
    sysupgrade_file=$(ls -t "${OUTPUT_DIR}/"*"${PROFILE}"*-sysupgrade.bin 2>/dev/null | head -1)

    if [ -z "$sysupgrade_file" ]; then
        echo "Warning: No sysupgrade.bin found for ${PROFILE}, skipping manifest update"
        return
    fi

    sha256=$(sha256sum "$sysupgrade_file" | cut -d' ' -f1)
    local filename
    filename=$(basename "$sysupgrade_file")

    # Create or update manifest.json
    if [ -f "$manifest" ]; then
        # Update existing manifest — replace version + add/update device entry
        local tmp
        tmp=$(mktemp)
        python3 -c "
import json, sys
with open('$manifest') as f:
    m = json.load(f)
m['version'] = '$FIRMWARE_VERSION'
m.setdefault('devices', {})['$PROFILE'] = {
    'sysupgrade': '$filename',
    'sha256': '$sha256'
}
json.dump(m, sys.stdout, indent=2)
" > "$tmp" && mv "$tmp" "$manifest"
    else
        # Create new manifest
        python3 -c "
import json, sys
m = {
    'version': '$FIRMWARE_VERSION',
    'devices': {
        '$PROFILE': {
            'sysupgrade': '$filename',
            'sha256': '$sha256'
        }
    }
}
json.dump(m, sys.stdout, indent=2)
" > "$manifest"
    fi

    # Ensure manifest is world-readable (served by nginx)
    chmod 644 "$manifest"

    echo ""
    echo "Manifest updated: ${manifest}"
    echo "  Device: ${PROFILE}"
    echo "  File:   ${filename}"
    echo "  SHA256: ${sha256}"
}

# ============================================================================
# Main
# ============================================================================

if [ $# -lt 1 ]; then
    usage
fi

INPUT="$1"

if ! device_config "$INPUT"; then
    echo "Error: Unknown device '${INPUT}'"
    echo ""
    usage
fi

echo "=== Parahub Mesh Firmware Builder ==="
echo "Device:  ${INPUT}"
echo "Role:    ${FIRMWARE_ROLE}"
echo "OpenWrt: ${OPENWRT_VERSION}"
echo "Target:  ${OPENWRT_TARGET}"
echo "Profile: ${PROFILE}"
if [ "$HOME_DOMAIN" = "parahub.io" ]; then
    echo "Island:  parahub.io (DEFAULT) — nodes will phone home to and OTA from"
    echo "         parahub.io; running your own island? create island.conf first"
else
    echo "Island:  ${HOME_DOMAIN} (island.conf)"
fi
echo ""

download_builder
patch_builder
build_firmware
