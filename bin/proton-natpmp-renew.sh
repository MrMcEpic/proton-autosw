#!/bin/bash
# Renew Proton VPN NAT-PMP port mapping for qBittorrent.
#
# Runs every ~45s via proton-natpmp.timer (Proton's lease is 60s). Reads the
# target port from /var/lib/proton-autosw/current.json so hot-swap.sh only
# needs to update current.json — no sed on this file any more.
#
# Runs as User=qbittorrent so packets to 10.2.0.1 are policy-routed through
# proton0 via the UID-based routing set up in /etc/wireguard/proton0.conf.

set -eu

STATE_FILE=/var/lib/proton-autosw/current.json
GATEWAY=10.2.0.1
LEASE=60

# Nothing to do if state is missing or the port hasn't been allocated yet.
[[ -r "$STATE_FILE" ]] || exit 0

port=$(jq -r '.natpmp_port // 0' "$STATE_FILE" 2>/dev/null || echo 0)
if [[ -z "$port" || "$port" == "0" || "$port" == "null" ]]; then
    exit 0
fi

# Silent renewal on both protocols. Failures are non-fatal — the next tick
# retries, and if Proton reassigns the port, the next hot-swap will resync.
natpmpc -a "$port" "$port" udp "$LEASE" -g "$GATEWAY" >/dev/null 2>&1 || true
natpmpc -a "$port" "$port" tcp "$LEASE" -g "$GATEWAY" >/dev/null 2>&1 || true
