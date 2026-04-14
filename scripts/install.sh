#!/bin/bash
# proton-autosw installer
#
# Installs scripts, systemd units, and seeds /etc/proton-autosw/config.env
# from the bundled template. Does NOT overwrite an existing config.env, an
# existing /etc/wireguard/proton0.conf, or any state in /var/lib/proton-autosw.
#
# Usage: sudo ./scripts/install.sh [--wg-conf]
#   --wg-conf     Also install config/proton0.conf.example to
#                 /etc/wireguard/proton0.conf (only if it doesn't exist).
#                 Replaces the QBIT_UID token with the numeric UID of the
#                 qbittorrent system user.

set -euo pipefail

INSTALL_WG_CONF=false
for arg in "$@"; do
    case "$arg" in
        --wg-conf) INSTALL_WG_CONF=true ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    echo "install.sh must run as root (sudo ./scripts/install.sh)" >&2
    exit 1
fi

# Resolve the source tree relative to this script so install.sh works no
# matter where it's called from.
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
echo "Source: $SRC"

LIB_DST=/usr/local/lib/proton-autosw
BIN_DST=/usr/local/bin
SYSTEMD_DST=/etc/systemd/system
CONF_DIR=/etc/proton-autosw
STATE_DIR=/var/lib/proton-autosw
POOL_DIR="$STATE_DIR/pool"

# ----------------------------------------------------------------------------
# 1. Prerequisite check
# ----------------------------------------------------------------------------

missing=()
for cmd in wg wg-quick iptables ip6tables jq curl natpmpc awk sed; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Missing required commands: ${missing[*]}" >&2
    echo "On Debian/Ubuntu: apt install wireguard-tools iptables jq curl natpmpc" >&2
    exit 1
fi

if ! id qbittorrent >/dev/null 2>&1; then
    echo "System user 'qbittorrent' not found." >&2
    echo "proton-autosw expects qBittorrent to run as that user." >&2
    echo "Install qbittorrent-nox via your distro package manager first, or" >&2
    echo "create the user manually and adjust iptables rules accordingly." >&2
    exit 1
fi
QBIT_UID=$(id -u qbittorrent)
echo "qbittorrent UID: $QBIT_UID"

# ----------------------------------------------------------------------------
# 2. Scripts
# ----------------------------------------------------------------------------

install -d "$LIB_DST"
install -m 644 "$SRC/lib/common.sh"          "$LIB_DST/common.sh"
install -m 755 "$SRC/lib/switch-monitor.sh"  "$LIB_DST/switch-monitor.sh"
install -m 755 "$SRC/lib/hot-swap.sh"        "$LIB_DST/hot-swap.sh"
install -m 755 "$SRC/lib/health-ranker.sh"   "$LIB_DST/health-ranker.sh"
install -m 755 "$SRC/lib/pool-manager.sh"    "$LIB_DST/pool-manager.sh"
install -m 755 "$SRC/bin/proton-natpmp-renew.sh" "$BIN_DST/proton-natpmp-renew.sh"
echo "Installed scripts to $LIB_DST and $BIN_DST"

# ----------------------------------------------------------------------------
# 3. systemd units
# ----------------------------------------------------------------------------

for unit in "$SRC"/systemd/*.service "$SRC"/systemd/*.timer; do
    install -m 644 "$unit" "$SYSTEMD_DST/$(basename "$unit")"
done
systemctl daemon-reload
echo "Installed systemd units to $SYSTEMD_DST"

# ----------------------------------------------------------------------------
# 4. Config + state directories
# ----------------------------------------------------------------------------

install -d -m 755 "$CONF_DIR"
install -d -m 755 "$STATE_DIR"
install -d -m 755 "$POOL_DIR"

if [[ ! -f "$CONF_DIR/config.env" ]]; then
    install -m 644 "$SRC/config/config.env.example" "$CONF_DIR/config.env"
    echo "Seeded $CONF_DIR/config.env — YOU MUST edit this before starting the timers."
    echo "  (Set QB_PASS at minimum.)"
else
    echo "$CONF_DIR/config.env already exists — not overwriting."
fi

# ----------------------------------------------------------------------------
# 5. Optional: wg-quick conf file
# ----------------------------------------------------------------------------

if $INSTALL_WG_CONF; then
    WG_CONF=/etc/wireguard/proton0.conf
    if [[ -f "$WG_CONF" ]]; then
        echo "$WG_CONF already exists — not overwriting (--wg-conf is a no-op)."
    else
        install -d -m 755 /etc/wireguard
        sed "s/QBIT_UID/$QBIT_UID/g" "$SRC/config/proton0.conf.example" > "$WG_CONF"
        chmod 600 "$WG_CONF"
        echo "Installed $WG_CONF from template (qbittorrent UID substituted)."
        echo "  YOU MUST edit the [Interface] PrivateKey, and [Peer] PublicKey/Endpoint"
        echo "  with values from your Proton VPN WireGuard config before starting the tunnel."
    fi
fi

# ----------------------------------------------------------------------------
# 6. Summary
# ----------------------------------------------------------------------------

cat <<EOF

============================================================
  Install complete.
============================================================

Next steps (see docs/installation.md for details):

  1. Edit $CONF_DIR/config.env — at minimum set QB_PASS.
EOF

if ! $INSTALL_WG_CONF; then
    cat <<EOF
  2. Set up /etc/wireguard/proton0.conf using config/proton0.conf.example
     as a starting point. Replace QBIT_UID with $QBIT_UID.
  3. systemctl enable --now wg-quick@proton0
EOF
else
    cat <<EOF
  2. Edit /etc/wireguard/proton0.conf and paste in the PrivateKey, PublicKey,
     and Endpoint values from your Proton VPN WireGuard config.
  3. systemctl enable --now wg-quick@proton0
EOF
fi

cat <<EOF
  4. Seed the server pool manually on the first run:
       sudo systemctl start proton-autosw-pool
  5. Enable the timers:
       sudo systemctl enable --now proton-autosw-pool.timer
       sudo systemctl enable --now proton-autosw-health.timer
       sudo systemctl enable --now proton-autosw-monitor.timer
       sudo systemctl enable --now proton-natpmp.timer
  6. Watch logs:
       journalctl -t proton-autosw -f

Troubleshooting: docs/troubleshooting.md
EOF
