#!/bin/bash
# proton-autosw: hot-swap WireGuard peer, iptables, NAT-PMP, qBittorrent
# Usage: hot-swap.sh <server-json-file>
# Must run as root.

source /usr/local/lib/proton-autosw/common.sh

if [[ $# -ne 1 ]]; then
    log_error "Usage: hot-swap.sh <server-json-file>"
    exit 1
fi

SERVER_FILE="$1"
if [[ ! -f "$SERVER_FILE" ]]; then
    log_error "Server file not found: $SERVER_FILE"
    exit 1
fi

NEW_SERVER=$(cat "$SERVER_FILE")
NEW_PUBKEY=$(json_get "$NEW_SERVER" '.pubkey')
NEW_ENDPOINT_IP=$(json_get "$NEW_SERVER" '.endpoint_ip')
NEW_NAME=$(json_get "$NEW_SERVER" '.name')

if [[ -z "$NEW_PUBKEY" || -z "$NEW_ENDPOINT_IP" ]]; then
    log_error "Invalid server file: missing pubkey or endpoint_ip"
    exit 1
fi

# Save current state for rollback
OLD_SERVER=$(get_current_server)
OLD_PUBKEY=$(json_get "$OLD_SERVER" '.pubkey // empty')
OLD_ENDPOINT_IP=$(json_get "$OLD_SERVER" '.endpoint_ip // empty')
OLD_NAME=$(json_get "$OLD_SERVER" '.name // "unknown"')

log_info "Switching: $OLD_NAME ($OLD_ENDPOINT_IP) -> $NEW_NAME ($NEW_ENDPOINT_IP)"

# --- Step 1: Swap WireGuard peer ---

if [[ -n "$OLD_PUBKEY" ]]; then
    wg set "$WG_INTERFACE" peer "$OLD_PUBKEY" remove 2>/dev/null || true
fi
wg set "$WG_INTERFACE" peer "$NEW_PUBKEY" \
    endpoint "${NEW_ENDPOINT_IP}:${WG_PORT}" \
    allowed-ips "0.0.0.0/0" \
    persistent-keepalive 25

# --- Step 2: Update iptables kill switch ---
# The kill switch has ACCEPT rules for the WG endpoint IP so the
# encrypted UDP packets can reach the server outside the tunnel.
# We need to swap old endpoint IP for new.

if [[ -n "$OLD_ENDPOINT_IP" && "$OLD_ENDPOINT_IP" != "$VPS_ENDPOINT_IP" ]]; then
    iptables -D OUTPUT -m owner --uid-owner qbittorrent \
        -d "$OLD_ENDPOINT_IP" -p udp --dport "$WG_PORT" -j ACCEPT 2>/dev/null || true
fi
# Insert the new endpoint rule BEFORE the REJECT rule
# Find the REJECT rule number (grep || true to avoid pipefail exit)
REJECT_RULE=$(iptables -L OUTPUT --line-numbers -n 2>/dev/null \
    | { grep -E "REJECT.*owner UID match 997" || true; } \
    | head -1 | awk '{print $1}')

if [[ -n "$REJECT_RULE" ]]; then
    iptables -I OUTPUT "$REJECT_RULE" -m owner --uid-owner qbittorrent \
        -d "$NEW_ENDPOINT_IP" -p udp --dport "$WG_PORT" -j ACCEPT
else
    # Fallback: just append before the reject (may not be perfectly ordered)
    iptables -A OUTPUT -m owner --uid-owner qbittorrent \
        -d "$NEW_ENDPOINT_IP" -p udp --dport "$WG_PORT" -j ACCEPT
    log_warn "Could not find REJECT rule number, appended endpoint rule"
fi

# --- Step 2.5: Persist to conf file + commit current.json early ---
#
# This is the "commit point" of the transaction. Everything before this is
# kernel state that reverts on reboot; everything after this is state that
# must not diverge from the kernel state. By writing the conf file and
# current.json here (before the handshake wait), we ensure that:
#
#   - A crash/kill/reboot between here and the end of the script leaves a
#     self-consistent system: the conf file, current.json, iptables, and wg
#     all point at $NEW_ENDPOINT_IP. Next boot wg-quick reads the updated conf
#     and comes back on the new server, PostUp reads current.json for the
#     kill-switch rule, and everything lines up.
#
#   - If the handshake subsequently fails, the rollback at the end of step 3
#     undoes all four state changes together.
#
# current.json gets written with natpmp_port=0 as a placeholder; step 6
# rewrites it with the actual NAT-PMP allocation.

log_info "Updating /etc/wireguard/${WG_INTERFACE}.conf [Peer] block..."
if ! update_wg_conf_peer "$NEW_PUBKEY" "$NEW_ENDPOINT_IP" "$NEW_NAME"; then
    log_warn "conf file update failed — a wg-quick restart would revert the tunnel"
fi

write_state "current.json" "$(jq -n \
    --arg name "$NEW_NAME" \
    --arg pubkey "$NEW_PUBKEY" \
    --arg endpoint_ip "$NEW_ENDPOINT_IP" \
    --arg switched_at "$(date -Iseconds)" \
    '{name: $name, pubkey: $pubkey, endpoint_ip: $endpoint_ip, natpmp_port: 0, switched_at: $switched_at}')"

# --- Step 3: Wait for WireGuard handshake ---

log_info "Waiting for WireGuard handshake..."
HANDSHAKE_OK=false
for i in $(seq 1 15); do
    sleep 2
    HANDSHAKE=$(wg show "$WG_INTERFACE" latest-handshakes \
        | { grep "$NEW_PUBKEY" || true; } | awk '{print $2}')
    if [[ -n "$HANDSHAKE" && "$HANDSHAKE" != "0" ]]; then
        HANDSHAKE_OK=true
        log_info "Handshake established after $((i * 2))s"
        break
    fi
done

if [[ "$HANDSHAKE_OK" != "true" ]]; then
    log_error "No handshake after 30s — rolling back to $OLD_NAME"
    # Rollback the wg peer, iptables, conf file, and current.json as a unit.
    wg set "$WG_INTERFACE" peer "$NEW_PUBKEY" remove 2>/dev/null || true
    iptables -D OUTPUT -m owner --uid-owner qbittorrent \
        -d "$NEW_ENDPOINT_IP" -p udp --dport "$WG_PORT" -j ACCEPT 2>/dev/null || true
    if [[ -n "$OLD_PUBKEY" ]]; then
        wg set "$WG_INTERFACE" peer "$OLD_PUBKEY" \
            endpoint "${OLD_ENDPOINT_IP}:${WG_PORT}" \
            allowed-ips "0.0.0.0/0" \
            persistent-keepalive 25
        REJECT_RULE=$(iptables -L OUTPUT --line-numbers -n 2>/dev/null \
            | { grep -E "REJECT.*owner UID match 997" || true; } \
            | head -1 | awk '{print $1}')
        if [[ -n "$REJECT_RULE" ]]; then
            iptables -I OUTPUT "$REJECT_RULE" -m owner --uid-owner qbittorrent \
                -d "$OLD_ENDPOINT_IP" -p udp --dport "$WG_PORT" -j ACCEPT 2>/dev/null || true
        fi
        # Revert the conf file and current.json to the old peer so a later
        # wg-quick restart or reconcile tick doesn't re-apply the failed swap.
        update_wg_conf_peer "$OLD_PUBKEY" "$OLD_ENDPOINT_IP" "$OLD_NAME" \
            || log_warn "rollback: failed to revert ${WG_INTERFACE}.conf"
        write_state "current.json" "$OLD_SERVER" \
            || log_warn "rollback: failed to revert current.json"
    fi
    exit 1
fi

# --- Step 4: Request NAT-PMP port ---
# Post-handshake steps must not abort on failure — the tunnel is already
# switched, so dying here leaves the system half-configured. Disable set -e
# for the remainder and handle errors explicitly.
set +e

log_info "Requesting NAT-PMP port mapping..."
NEW_PORT=$(natpmp_request)
if [[ "$NEW_PORT" == "0" || -z "$NEW_PORT" ]]; then
    log_warn "NAT-PMP failed — qBittorrent may lose incoming connections"
    # Don't rollback for this — the tunnel works, just port forwarding doesn't
    NEW_PORT="0"
fi

# --- Step 5: Update qBittorrent listen port ---
#
# proton-natpmp-renew.sh no longer has a hardcoded PORT — it reads the
# port from current.json on every tick. So we just need to update qBit's
# listen port here; the renewal service will pick up the new port from
# current.json once step 6 rewrites it with natpmp_port set.

if [[ "$NEW_PORT" != "0" ]]; then
    if ! qb_set_port "$NEW_PORT"; then
        log_warn "Failed to update qBittorrent listen port (is qBit running?)"
    fi
fi

# --- Step 6: Finalize current.json with the NAT-PMP port ---
#
# current.json was already written with natpmp_port=0 at step 2.5 as a commit
# point. Rewrite it now with the real allocated port so proton-natpmp-renew.sh
# can find it on its next tick.

write_state "current.json" "$(jq -n \
    --arg name "$NEW_NAME" \
    --arg pubkey "$NEW_PUBKEY" \
    --arg endpoint_ip "$NEW_ENDPOINT_IP" \
    --arg port "$NEW_PORT" \
    --arg switched_at "$(date -Iseconds)" \
    '{name: $name, pubkey: $pubkey, endpoint_ip: $endpoint_ip, natpmp_port: ($port | tonumber), switched_at: $switched_at}')"

record_switch

# --- Step 7: Log to history ---

echo "$(date -Iseconds) | $OLD_NAME ($OLD_ENDPOINT_IP) -> $NEW_NAME ($NEW_ENDPOINT_IP) | port=$NEW_PORT" \
    >> "$STATE_DIR/history.log"

log_info "Switch complete: now on $NEW_NAME ($NEW_ENDPOINT_IP), port $NEW_PORT"

# --- Step 8: Verify post-switch throughput ---

log_info "Verifying post-switch throughput..."
sleep 5
POST_MBPS=$(measure_speed "$WG_INTERFACE" "$VERIFY_FILE_URL")
log_info "Post-switch throughput: ${POST_MBPS} Mbps (minimum: ${POST_SWITCH_THRESHOLD_MBPS} Mbps)"

BELOW_POST=$(awk "BEGIN { print ($POST_MBPS < $POST_SWITCH_THRESHOLD_MBPS) }")
if [[ "$BELOW_POST" == "1" ]]; then
    log_warn "Post-switch throughput ${POST_MBPS} Mbps below minimum ${POST_SWITCH_THRESHOLD_MBPS} Mbps"
    log_warn "Server $NEW_NAME connected but not passing traffic adequately"
    exit 2  # Signal: connected but bad throughput
fi

log_info "Throughput verified OK (${POST_MBPS} Mbps)"
