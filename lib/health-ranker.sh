#!/bin/bash
# proton-autosw: rank pool servers by latency and API-reported load
# Proton VPN doesn't allow simultaneous connections from the same key,
# so we can't speed-test candidates while the live tunnel is up.
# Instead, we rank by: low latency + low server load = high score.
# Must run as root.

source /usr/local/lib/proton-autosw/common.sh
acquire_lock

RANKINGS_FILE="$STATE_DIR/rankings.json"

# --- Clean expired blacklist entries ---

clean_blacklist

# --- Ping all servers and score them ---

log_info "Pinging and scoring all pool servers..."

CURRENT_PUBKEY=$(get_current_pubkey)
RANKINGS_TMP=$(mktemp)
echo "[]" > "$RANKINGS_TMP"

for server_file in "$POOL_DIR"/*.json; do
    [[ -f "$server_file" ]] || continue

    server_data=$(cat "$server_file")
    name=$(json_get "$server_data" '.name')
    ip=$(json_get "$server_data" '.endpoint_ip')
    load=$(json_get "$server_data" '.load // 50')
    pubkey=$(json_get "$server_data" '.pubkey')

    # Skip blacklisted servers — their scores are untrustworthy
    if is_blacklisted "$name"; then
        log_info "  $name | BLACKLISTED — skipping"
        continue
    fi

    latency=$(measure_ping "$ip")

    # Score: lower is better. Weighted: 60% latency (normalized), 40% load.
    # Latency range ~100-200ms, load range 0-100%.
    # Score = latency_ms + (load * 3)  — gives ~equal weight
    score=$(awk "BEGIN { printf \"%.1f\", $latency + ($load * 3) }")

    note=""
    if [[ "$pubkey" == "$CURRENT_PUBKEY" ]]; then
        note="active"
    fi

    log_info "  $name | ping=${latency}ms | load=${load}% | score=$score${note:+ ($note)}"

    jq --arg name "$name" --arg file "$server_file" \
        --argjson latency "$latency" --argjson load "$load" \
        --argjson score "$score" --arg note "$note" \
        '. + [{"name": $name, "file": $file, "latency_ms": $latency, "load_pct": $load, "score": $score, "note": $note}]' \
        "$RANKINGS_TMP" > "${RANKINGS_TMP}.new" && mv "${RANKINGS_TMP}.new" "$RANKINGS_TMP"
done

# Sort by score ascending (lower = better)
jq 'sort_by(.score)' "$RANKINGS_TMP" > "$RANKINGS_FILE"
rm -f "$RANKINGS_TMP" "${RANKINGS_TMP}.new"

RANKED_COUNT=$(jq 'length' "$RANKINGS_FILE")
BEST=$(jq -r '.[0].name // "none"' "$RANKINGS_FILE")
BEST_SCORE=$(jq -r '.[0].score // 0' "$RANKINGS_FILE")
log_info "Ranking complete: $RANKED_COUNT servers. Best: $BEST (score=$BEST_SCORE)"
