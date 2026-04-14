#!/bin/bash
# proton-autosw: monitor current server throughput and trigger switch if needed
# Must run as root.

source /usr/local/lib/proton-autosw/common.sh
acquire_lock

# Self-heal the kill-switch state before anything else. If hot-swap.sh ever
# half-completes (endpoint changed but iptables/current.json not updated),
# every subsequent qBit packet is REJECTed until a human notices. This cheap
# pre-flight catches any such drift and repairs it at every 5-min tick.
reconcile_killswitch

RANKINGS_FILE="$STATE_DIR/rankings.json"

# --- Check if rankings exist ---

if [[ ! -f "$RANKINGS_FILE" ]]; then
    log_info "No rankings file yet — skipping (health-ranker hasn't run)"
    exit 0
fi

# --- Check cooldown ---

if ! check_cooldown; then
    exit 0
fi

# --- Check consecutive switch limit ---

CONSEC=$(cat "$STATE_DIR/consecutive_switches" 2>/dev/null || echo "0")
if [[ "$CONSEC" -ge "$MAX_CONSECUTIVE_SWITCHES" ]]; then
    log_warn "Hit max consecutive switches ($MAX_CONSECUTIVE_SWITCHES) — waiting for next health ranking cycle"
    exit 0
fi

# --- Fast path: qBit already moving data means the VPN is healthy ---
#
# measure_speed now runs AS the qbittorrent user (so it sees the kill switch),
# which means it competes against every active peer connection. Under heavy
# load a single-stream speed test reads much lower than the actual VPN
# capacity (seen: 6 Mbps measured while qBit was downloading at 138 MB/s).
# If we blindly trusted that reading we'd switch servers every 5 minutes for
# no reason. Instead, ask qBit directly whether it's passing traffic — if it
# is, the VPN is obviously fine and we skip the test entirely.
QB_DL_BPS=$(qb_get_dl_speed)
QB_DL_MBPS=$(awk "BEGIN { printf \"%.2f\", $QB_DL_BPS * 8 / 1000000 }")
QB_HEALTHY=$(awk "BEGIN { print ($QB_DL_MBPS > $THRESHOLD_MBPS) }")
if [[ "$QB_HEALTHY" == "1" ]]; then
    log_info "qBit actively transferring ${QB_DL_MBPS} Mbps — VPN healthy, skipping speed test"
    reset_consecutive_switches
    exit 0
fi

# --- Measure current throughput ---
#
# qBit is idle (or below threshold), so we can run an uncontended speed test
# as UID 997. The result now reflects the kill-switch state: if the iptables
# allow-rule is drifted off the live wg endpoint, every request gets REJECTed
# and we read ~0 Mbps, which correctly triggers a corrective switch.
log_info "Measuring current throughput on $WG_INTERFACE (qBit idle: ${QB_DL_MBPS} Mbps)..."
CURRENT_MBPS=$(measure_speed "$WG_INTERFACE")
log_info "Current throughput: ${CURRENT_MBPS} Mbps (threshold: ${THRESHOLD_MBPS} Mbps)"

# Compare with awk (bash can't do float comparison)
BELOW_THRESHOLD=$(awk "BEGIN { print ($CURRENT_MBPS < $THRESHOLD_MBPS) }")

if [[ "$BELOW_THRESHOLD" != "1" ]]; then
    log_info "Throughput OK — no switch needed"
    # Reset consecutive switches since current server is performing well
    reset_consecutive_switches
    exit 0
fi

log_warn "Throughput below threshold! Looking for better server..."

# --- Clean expired blacklist entries ---

clean_blacklist

# --- Try candidates in ranked order ---
# If a candidate connects but has bad throughput (hot-swap exit 2), blacklist it
# and try the next one. This prevents the system from repeatedly switching to
# a server that pings fine but doesn't pass traffic.

CURRENT_NAME=$(json_get "$(get_current_server)" '.name // "unknown"')
TRIED="$CURRENT_NAME"
MAX_ATTEMPTS=3

for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
    # Pick the best-ranked server that we haven't tried and isn't blacklisted.
    # Build a comma-separated skip list for jq.
    CANDIDATE=$(jq -r --arg tried "$TRIED" '
        ($tried | split(",")) as $skip |
        map(select(.name as $n | ($skip | index($n) | not)) | select(.note != "active"))
        | .[0] // empty
    ' "$RANKINGS_FILE")

    if [[ -z "$CANDIDATE" || "$CANDIDATE" == "null" ]]; then
        log_warn "No more candidate servers available (attempt $attempt/$MAX_ATTEMPTS)"
        break
    fi

    CAND_NAME=$(json_get "$CANDIDATE" '.name')
    CAND_SCORE=$(json_get "$CANDIDATE" '.score')
    CAND_FILE=$(json_get "$CANDIDATE" '.file')

    # Double-check blacklist (in case ranking was stale)
    if is_blacklisted "$CAND_NAME"; then
        log_info "Skipping blacklisted server: $CAND_NAME"
        TRIED="${TRIED},${CAND_NAME}"
        continue
    fi

    log_info "Attempt $attempt/$MAX_ATTEMPTS: trying $CAND_NAME (score=$CAND_SCORE)"

    # --- Trigger hot-swap ---
    swap_rc=0
    /usr/local/lib/proton-autosw/hot-swap.sh "$CAND_FILE" || swap_rc=$?

    if [[ "$swap_rc" -eq 0 ]]; then
        # Success — hot-swap verified throughput is above POST_SWITCH_THRESHOLD_MBPS
        log_info "Switch to $CAND_NAME successful with verified throughput!"

        # Quick comparison measurement for logging
        sleep 3
        NEW_MBPS=$(measure_speed "$WG_INTERFACE" "$VERIFY_FILE_URL")
        log_info "Post-switch throughput: ${NEW_MBPS} Mbps (was ${CURRENT_MBPS} Mbps)"

        IS_BETTER=$(awk "BEGIN { print ($NEW_MBPS > $CURRENT_MBPS) }")
        if [[ "$IS_BETTER" == "1" ]]; then
            log_info "Improvement confirmed: ${CURRENT_MBPS} -> ${NEW_MBPS} Mbps"
            reset_consecutive_switches
        else
            log_warn "Throughput acceptable but no improvement over previous: ${CURRENT_MBPS} -> ${NEW_MBPS} Mbps"
        fi
        exit 0

    elif [[ "$swap_rc" -eq 2 ]]; then
        # Connected but throughput too low — blacklist and try next
        log_warn "$CAND_NAME connected but throughput too low — blacklisting for ${BLACKLIST_DURATION}s"
        blacklist_server "$CAND_NAME"
        TRIED="${TRIED},${CAND_NAME}"
        continue

    else
        # Hard failure (handshake failed, already rolled back by hot-swap)
        log_warn "$CAND_NAME swap failed (exit $swap_rc) — blacklisting for ${BLACKLIST_DURATION}s"
        blacklist_server "$CAND_NAME"
        TRIED="${TRIED},${CAND_NAME}"
        continue
    fi
done

log_error "All candidates exhausted or failed after $MAX_ATTEMPTS attempts"
