#!/bin/bash
# proton-autosw shared functions
# Source this from all other scripts: source /usr/local/lib/proton-autosw/common.sh

set -euo pipefail

# Load config
CONFIG_FILE="${CONFIG_FILE:-/etc/proton-autosw/config.env}"
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "FATAL: Config file not found: $CONFIG_FILE" >&2
    exit 1
fi
# shellcheck source=/etc/proton-autosw/config.env
source "$CONFIG_FILE"

# --- Logging ---

log_info() {
    logger -t "$LOG_TAG" -p user.info "$*"
    echo "[INFO] $*"
}

log_warn() {
    logger -t "$LOG_TAG" -p user.warning "WARN: $*"
    echo "[WARN] $*" >&2
}

log_error() {
    logger -t "$LOG_TAG" -p user.err "ERROR: $*"
    echo "[ERROR] $*" >&2
}

# --- State file helpers ---

read_state() {
    local file="$STATE_DIR/$1"
    if [[ -f "$file" ]]; then
        cat "$file"
    else
        echo "{}"
    fi
}

write_state() {
    local file="$STATE_DIR/$1"
    echo "$2" > "$file"
}

# --- JSON helpers (thin wrappers around jq) ---

json_get() {
    # json_get '{"a":1}' '.a' -> 1
    echo "$1" | jq -r "$2"
}

# --- Speed test ---

# Measure download speed in Mbps AS THE QBITTORRENT USER (UID 997).
#
# We intentionally run the test through the kill switch that actually applies
# to qBittorrent, rather than bypassing it with source-based routing as root.
# Reason: from 2026-03-30 to 2026-04-14 the kill-switch iptables ACCEPT rule
# drifted out of sync with the live wg peer endpoint (the hot-swap flow left
# stale state). Root-owned speed tests read ~70 Mbps the whole time while real
# qBit traffic was being REJECTed, so switch-monitor never triggered a switch
# to rebuild the rules. Running as UID 997 means this measurement reflects
# what qBit actually experiences — when the kill switch is broken the result
# is ~0 Mbps, which drops below THRESHOLD_MBPS and triggers a corrective switch.
#
# The `iface` argument is kept for call-site compatibility but is now ignored:
# UID 997 has its own policy routing (table 51821 -> default dev proton0), so
# we don't need --interface or temporary routing rules.
# Usage: measure_speed <interface> [url] -> prints Mbps (float)
measure_speed() {
    local _iface_unused="$1"   # kept for backwards compatibility
    local url="${2:-$TEST_FILE_URL}"

    # curl may exit non-zero on timeout, but %{speed_download} is still valid
    local bytes_per_sec=0
    bytes_per_sec=$(sudo -u qbittorrent curl \
        --max-time 30 \
        -s -o /dev/null \
        -w '%{speed_download}' \
        "$url" 2>/dev/null) || true

    awk "BEGIN { printf \"%.2f\", $bytes_per_sec * 8 / 1000000 }"
}

# --- wg.conf peer update ---
#
# Rewrite the [Peer] block's PublicKey and Endpoint lines in a WireGuard conf
# file atomically (tmp + rename). This is what makes the hot-swap persist: on
# a later wg-quick restart (boot, crash recovery, manual toggle), wg reads the
# conf file directly — if we don't update it, it reverts to whatever endpoint
# was written into the file when it was first generated.
#
# Preserves everything else in the file — all Interface settings, PostUp/PostDown
# lines, comments, AllowedIPs, PersistentKeepalive. Only the first [Peer] block
# is touched (in case multiple peers ever exist).
#
# Usage: update_wg_conf_peer <pubkey> <endpoint_ip> [name] [conf_file]
#
# When `name` is provided, the [Peer] block's header comment is rewritten to
# "# <name>" so the file stays readable after a switch — any pre-PublicKey
# comment lines inside the [Peer] block are dropped (we own that space). Pass
# an empty string to leave existing comments alone.
update_wg_conf_peer() {
    local pubkey="$1"
    local endpoint_ip="$2"
    local name="${3:-}"
    local conf="${4:-/etc/wireguard/${WG_INTERFACE:-proton0}.conf}"
    local port="${WG_PORT:-51820}"

    if [[ -z "$pubkey" || -z "$endpoint_ip" ]]; then
        log_error "update_wg_conf_peer: missing pubkey or endpoint_ip"
        return 1
    fi
    if [[ ! -f "$conf" ]]; then
        log_error "update_wg_conf_peer: $conf not found"
        return 1
    fi

    local tmp
    tmp=$(mktemp "${conf}.XXXXXX") || return 1

    awk -v pk="$pubkey" -v ep="${endpoint_ip}:${port}" -v name="$name" '
        BEGIN { in_peer = 0; did_pk = 0; did_ep = 0; peers = 0 }
        /^\[Peer\]/ {
            peers++
            in_peer = (peers == 1)
            print
            if (in_peer && name != "") print "# " name
            next
        }
        /^\[/ && in_peer { in_peer = 0 }
        # Drop pre-PublicKey comment lines inside the first [Peer] block when
        # we own the comment area (name provided). The new name was already
        # printed right after the [Peer] header.
        in_peer && name != "" && !did_pk && /^[[:space:]]*#/ { next }
        in_peer && /^[[:space:]]*PublicKey[[:space:]]*=/  { print "PublicKey = " pk; did_pk = 1; next }
        in_peer && /^[[:space:]]*Endpoint[[:space:]]*=/   { print "Endpoint = " ep;  did_ep = 1; next }
        { print }
        END {
            if (!did_pk || !did_ep) {
                printf("update_wg_conf_peer: awk could not find PublicKey=%d Endpoint=%d\n", did_pk, did_ep) > "/dev/stderr"
                exit 2
            }
        }
    ' "$conf" > "$tmp"
    local rc=$?

    if [[ $rc -ne 0 ]]; then
        rm -f "$tmp"
        log_error "update_wg_conf_peer: awk failed (rc=$rc)"
        return 1
    fi

    chmod --reference="$conf" "$tmp" 2>/dev/null || chmod 600 "$tmp"
    chown --reference="$conf" "$tmp" 2>/dev/null || true
    mv "$tmp" "$conf"
    return 0
}

# --- Kill-switch reconciliation ---
#
# Safety net for the 2026-03/04 drift scenario. Three things must all agree:
#   1. `wg show` running peer endpoint IP + pubkey  (source of truth, in-kernel)
#   2. iptables UID-997 UDP dpt:51820 ACCEPT rules  (must allow #1)
#   3. current.json.endpoint_ip / .pubkey           (used by PostUp on wg-quick up)
#   4. /etc/wireguard/proton0.conf [Peer] block     (used by wg-quick up itself)
#
# If #2, #3, or #4 disagree with #1, they're repaired in place. If VPS_ENDPOINT_IP
# is set in config.env, its iptables rule is preserved (useful for split-tunnel
# setups where a second WG goes to your own VPS).
reconcile_killswitch() {
    local iface="${WG_INTERFACE:-proton0}"
    local vps_ip="${VPS_ENDPOINT_IP:-}"
    local conf="/etc/wireguard/${iface}.conf"

    # 1. Ground truth from `wg show <iface> dump`. Second line is the peer:
    #    <pubkey> <psk> <endpoint:port> <allowed-ips> <latest-handshake> <rx> <tx> <keepalive>
    local wg_line wg_pubkey wg_ep_full wg_ep
    wg_line=$(wg show "$iface" dump 2>/dev/null | awk 'NR==2')
    if [[ -z "$wg_line" ]]; then
        log_warn "reconcile: $iface has no peer, skipping"
        return 0
    fi
    wg_pubkey=$(echo "$wg_line" | awk '{print $1}')
    wg_ep_full=$(echo "$wg_line" | awk '{print $3}')
    wg_ep="${wg_ep_full%:*}"
    if [[ -z "$wg_ep" || "$wg_ep" == "(none)" ]]; then
        log_warn "reconcile: $iface peer has no endpoint, skipping"
        return 0
    fi

    # 2. iptables: existing kill-switch ACCEPT rules for UID 997 UDP dpt 51820
    #    (excluding the static VPS rule)
    local existing_ips stale_ips=() found_current=false ip
    existing_ips=$(iptables -S OUTPUT 2>/dev/null \
        | awk '/-m owner --uid-owner 997 .*--dport 51820.*-j ACCEPT/ {
                 for (i=1;i<=NF;i++) if ($i=="-d") { print $(i+1); break }
               }' \
        | cut -d/ -f1)

    for ip in $existing_ips; do
        if [[ "$ip" == "$wg_ep" ]]; then
            found_current=true
        elif [[ -n "$vps_ip" && "$ip" == "$vps_ip" ]]; then
            :  # protected by VPS_ENDPOINT_IP (split-tunnel second WG)
        else
            stale_ips+=("$ip")
        fi
    done

    for ip in "${stale_ips[@]}"; do
        log_warn "reconcile: removing stale kill-switch rule for $ip (wg is on $wg_ep)"
        iptables -D OUTPUT -m owner --uid-owner qbittorrent \
            -d "$ip" -p udp --dport 51820 -j ACCEPT 2>/dev/null || \
            log_error "reconcile: failed to delete stale rule for $ip"
    done

    if ! $found_current; then
        log_warn "reconcile: adding missing kill-switch rule for $wg_ep"
        local reject_pos
        reject_pos=$(iptables -L OUTPUT --line-numbers -n 2>/dev/null \
            | awk '/REJECT.*owner UID match 997/ {print $1; exit}')
        if [[ -n "$reject_pos" ]]; then
            iptables -I OUTPUT "$reject_pos" -m owner --uid-owner qbittorrent \
                -d "$wg_ep" -p udp --dport 51820 -j ACCEPT || \
                log_error "reconcile: failed to insert rule for $wg_ep"
        else
            iptables -A OUTPUT -m owner --uid-owner qbittorrent \
                -d "$wg_ep" -p udp --dport 51820 -j ACCEPT || \
                log_error "reconcile: failed to append rule for $wg_ep"
        fi
    fi

    # 3. current.json — heal endpoint_ip and pubkey if they drifted
    # Look up the server name for the current wg pubkey by scanning the pool
    # (needed both for current.json.name and for the proton0.conf comment).
    # Falls back to empty string if the pubkey isn't in the pool — we still
    # heal the IPs, we just can't relabel.
    local wg_name=""
    if [[ -d "$POOL_DIR" ]]; then
        wg_name=$(jq -r --arg pk "$wg_pubkey" \
            'select(.pubkey == $pk) | .name' \
            "$POOL_DIR"/*.json 2>/dev/null | head -1)
    fi

    # 3. current.json — heal endpoint_ip, pubkey, and name if they drifted
    local state_file="$STATE_DIR/current.json"
    if [[ -f "$state_file" ]]; then
        local state_ip state_pk state_name
        state_ip=$(jq -r '.endpoint_ip // empty' "$state_file" 2>/dev/null)
        state_pk=$(jq -r '.pubkey // empty' "$state_file" 2>/dev/null)
        state_name=$(jq -r '.name // empty' "$state_file" 2>/dev/null)
        # Mismatch = any of endpoint/pubkey differ, OR we found a name in the
        # pool and current.json's name doesn't match it (rare but catches stale
        # post-rollback state).
        local mismatch=false
        [[ "$state_ip" != "$wg_ep" ]] && mismatch=true
        [[ "$state_pk" != "$wg_pubkey" ]] && mismatch=true
        [[ -n "$wg_name" && "$state_name" != "$wg_name" ]] && mismatch=true
        if $mismatch; then
            log_warn "reconcile: current.json peer ${state_pk:0:16}...@${state_ip:-none} != wg ${wg_pubkey:0:16}...@${wg_ep}, updating"
            local tmp="${state_file}.tmp.$$"
            # Only overwrite .name if we actually resolved one from the pool —
            # otherwise keep whatever was there.
            local jq_filter='.endpoint_ip = $ep | .pubkey = $pk'
            [[ -n "$wg_name" ]] && jq_filter+=' | .name = $name'
            if jq --arg ep "$wg_ep" --arg pk "$wg_pubkey" --arg name "$wg_name" \
                  "$jq_filter" "$state_file" > "$tmp"; then
                mv "$tmp" "$state_file"
            else
                rm -f "$tmp"
                log_error "reconcile: failed to update current.json"
            fi
        fi
    fi

    # 4. proton0.conf — heal the [Peer] block if it drifted. This is what
    #    prevents a wg-quick restart from silently reverting to the old peer.
    if [[ -f "$conf" ]]; then
        local conf_ep conf_pk
        conf_ep=$(awk '
            /^\[Peer\]/     { in_p = 1; next }
            /^\[/           { in_p = 0 }
            in_p && /^[[:space:]]*Endpoint[[:space:]]*=/ { sub(/:[0-9]+$/,"",$3); print $3; exit }
        ' "$conf")
        conf_pk=$(awk '
            /^\[Peer\]/     { in_p = 1; next }
            /^\[/           { in_p = 0 }
            in_p && /^[[:space:]]*PublicKey[[:space:]]*=/ { print $3; exit }
        ' "$conf")
        if [[ "$conf_ep" != "$wg_ep" || "$conf_pk" != "$wg_pubkey" ]]; then
            log_warn "reconcile: $conf [Peer] ${conf_pk:0:16}...@$conf_ep != wg ${wg_pubkey:0:16}...@$wg_ep, updating"
            update_wg_conf_peer "$wg_pubkey" "$wg_ep" "$wg_name" "$conf" || \
                log_error "reconcile: failed to update $conf"
        fi
    fi
}

# --- Ping helper ---

# Returns average ping in ms, or 9999 on failure
# Usage: measure_ping <ip> -> prints ms (float)
measure_ping() {
    local ip="$1"
    local avg
    avg=$(ping -c 3 -W 3 "$ip" 2>/dev/null \
        | awk -F'/' '/rtt min\/avg/ { print $5 }')
    if [[ -z "$avg" ]]; then
        echo "9999"
    else
        echo "$avg"
    fi
}

# --- qBittorrent API ---

qb_login() {
    local cookie_jar="$STATE_DIR/.qb-cookie"
    curl -s --max-time 5 \
        -c "$cookie_jar" \
        "$QB_API/api/v2/auth/login" \
        -d "username=$QB_USER&password=$QB_PASS" >/dev/null 2>&1
    echo "$cookie_jar"
}

qb_set_port() {
    local port="$1"
    local cookie_jar
    cookie_jar=$(qb_login)
    curl -s --max-time 5 \
        -b "$cookie_jar" \
        "$QB_API/api/v2/app/setPreferences" \
        -d "json={\"listen_port\":$port}" >/dev/null 2>&1
    log_info "Updated qBittorrent listen port to $port"
}

# Returns qBittorrent's current aggregate download speed in bytes/sec.
# Prints "0" if qBit is unreachable. Used as the switch-monitor fast-path
# signal — if qBit is already moving data, the VPN is by definition healthy
# and we can skip the (contention-sensitive) single-stream speed test.
qb_get_dl_speed() {
    local cookie_jar
    cookie_jar=$(qb_login)
    local speed
    speed=$(curl -s --max-time 3 -b "$cookie_jar" \
        "$QB_API/api/v2/transfer/info" 2>/dev/null \
        | jq -r '.dl_info_speed // 0' 2>/dev/null)
    echo "${speed:-0}"
}

# --- NAT-PMP ---

# Request NAT-PMP port mapping, returns the mapped port
natpmp_request() {
    # Run as qbittorrent user so traffic routes through proton0 (UID-based policy routing).
    # Proton VPN's NAT-PMP implementation works best when you request a specific port.
    # We request port 1 mapped to 1 (Proton ignores the requested port and assigns one).
    local result
    result=$(timeout 10 sudo -u qbittorrent natpmpc -a 1 1 udp 60 -g "$NATPMP_GATEWAY" 2>/dev/null) || {
        log_warn "NAT-PMP request failed or timed out"
        echo "0"
        return
    }
    # Parse: "Mapped public port XXXXX protocol UDP"
    local port
    port=$(echo "$result" | awk '/Mapped public port/ { print $4; exit }')
    if [[ -z "$port" || "$port" == "0" ]]; then
        log_warn "NAT-PMP returned no port"
        echo "0"
        return
    fi
    # Also request TCP for the same port
    timeout 10 sudo -u qbittorrent natpmpc -a "$port" "$port" tcp 60 -g "$NATPMP_GATEWAY" >/dev/null 2>&1 || true
    echo "$port"
}

# --- Current server helpers ---

get_current_server() {
    read_state "current.json"
}

get_current_endpoint_ip() {
    local current
    current=$(get_current_server)
    json_get "$current" '.endpoint_ip // empty'
}

get_current_pubkey() {
    local current
    current=$(get_current_server)
    json_get "$current" '.pubkey // empty'
}

# --- Cooldown / anti-flap ---

check_cooldown() {
    local last_switch_file="$STATE_DIR/last_switch_ts"
    if [[ ! -f "$last_switch_file" ]]; then
        return 0 # No cooldown needed
    fi
    local last_ts now_ts diff
    last_ts=$(cat "$last_switch_file")
    now_ts=$(date +%s)
    diff=$((now_ts - last_ts))

    # Read consecutive switch count for exponential backoff
    local consec
    consec=$(cat "$STATE_DIR/consecutive_switches" 2>/dev/null || echo "0")
    consec=${consec:-0}

    local cooldown=$COOLDOWN_SECONDS
    if [[ "$consec" -ge 1 ]]; then
        # Exponential backoff: 900, 1800, 3600
        local multiplier=$((1 << consec))
        cooldown=$((COOLDOWN_SECONDS * multiplier))
        # Cap at 1 hour
        [[ "$cooldown" -gt 3600 ]] && cooldown=3600
    fi

    if [[ "$diff" -lt "$cooldown" ]]; then
        local remaining=$((cooldown - diff))
        log_info "Cooldown active: ${remaining}s remaining (consec=$consec, cooldown=${cooldown}s)"
        return 1
    fi
    return 0
}

record_switch() {
    date +%s > "$STATE_DIR/last_switch_ts"
    local consec
    consec=$(cat "$STATE_DIR/consecutive_switches" 2>/dev/null || echo "0")
    consec=$((consec + 1))
    echo "$consec" > "$STATE_DIR/consecutive_switches"
    log_info "Recorded switch #$consec"
}

reset_consecutive_switches() {
    echo "0" > "$STATE_DIR/consecutive_switches"
}

# --- Blacklist helpers ---

BLACKLIST_FILE="$STATE_DIR/blacklist"

blacklist_server() {
    local name="$1"
    local duration="${2:-$BLACKLIST_DURATION}"
    local expiry=$(($(date +%s) + duration))
    # Remove existing entry for this server, then add new one
    if [[ -f "$BLACKLIST_FILE" ]]; then
        grep -v "^${name}|" "$BLACKLIST_FILE" > "${BLACKLIST_FILE}.tmp" 2>/dev/null || true
        mv "${BLACKLIST_FILE}.tmp" "$BLACKLIST_FILE"
    fi
    echo "${name}|${expiry}" >> "$BLACKLIST_FILE"
    log_info "Blacklisted $name until $(date -d @$expiry -Iseconds)"
}

is_blacklisted() {
    local name="$1"
    [[ ! -f "$BLACKLIST_FILE" ]] && return 1
    local now
    now=$(date +%s)
    while IFS="|" read -r srv expiry; do
        if [[ "$srv" == "$name" && "$expiry" -gt "$now" ]]; then
            return 0
        fi
    done < "$BLACKLIST_FILE"
    return 1
}

clean_blacklist() {
    [[ ! -f "$BLACKLIST_FILE" ]] && return 0
    local now tmp
    now=$(date +%s)
    tmp=$(mktemp)
    while IFS="|" read -r srv expiry; do
        if [[ "$expiry" -gt "$now" ]]; then
            echo "${srv}|${expiry}"
        fi
    done < "$BLACKLIST_FILE" > "$tmp"
    mv "$tmp" "$BLACKLIST_FILE"
}

# --- Lock file ---

acquire_lock() {
    local lockfile="$STATE_DIR/.lock"
    exec 200>"$lockfile"
    if ! flock -n 200; then
        log_warn "Another proton-autosw process is running"
        exit 0
    fi
}
