#!/bin/bash
# proton-autosw: refresh server pool from Proton API
# Falls back to cached pool on API failure.
# Must run as root.

source /usr/local/lib/proton-autosw/common.sh
acquire_lock

FAIL_COUNT_FILE="$STATE_DIR/.api_fail_count"

# --- Try API refresh ---

api_refresh() {
    if [[ ! -f "$PROTON_API_CREDS" ]]; then
        log_info "No API credentials file — skipping API refresh"
        return 1
    fi

    local creds
    creds=$(cat "$PROTON_API_CREDS")
    local uid session_id auth_token app_version
    uid=$(json_get "$creds" '.uid // empty')
    session_id=$(json_get "$creds" '.session_id // empty')
    auth_token=$(json_get "$creds" '.auth_token // empty')
    app_version=$(json_get "$creds" '.app_version // "web-vpn-settings@5.0.2.0"')

    if [[ -z "$uid" || -z "$session_id" || -z "$auth_token" ]]; then
        log_warn "API credentials incomplete — skipping API refresh"
        return 1
    fi

    local cookie="AUTH-${uid}=${auth_token}; Session-Id=${session_id}"

    log_info "Fetching server list from Proton API..."
    local response
    response=$(curl -s --max-time 30 \
        -H "x-pm-appversion: $app_version" \
        -H "x-pm-uid: $uid" \
        -H "Accept: application/vnd.protonmail.v1+json" \
        -H "Cookie: $cookie" \
        "https://${PROTON_API_HOST}/api/vpn/logicals" 2>/dev/null)

    if [[ -z "$response" ]]; then
        log_warn "API returned empty response"
        return 1
    fi

    # Check for error
    local code
    code=$(json_get "$response" '.Code // 0')
    if [[ "$code" != "1000" ]]; then
        local error_msg
        error_msg=$(json_get "$response" '.Error // "unknown"')
        log_warn "API error (code=$code): $error_msg"
        return 1
    fi

    # Parse regions into jq filter
    local region_filter
    region_filter=$(echo "$REGIONS" | tr ',' '\n' | jq -R . | jq -s '.')

    # Filter servers:
    # - Country in REGIONS
    # - Features bitmask has bit 2 set (P2P): (Features / 4 | floor) % 2 == 1
    # - Status = 1 (online)
    # - Tier <= 2 (Plus or lower)
    local servers
    servers=$(echo "$response" | jq --argjson regions "$region_filter" '
        .LogicalServers
        | map(select(
            (.ExitCountry as $c | $regions | index($c))
            and ((.Features / 4 | floor) % 2 == 1)
            and .Status == 1
            and .Tier <= 2
        ))
        | sort_by(.Load)
        | .[:'"$MAX_POOL_SIZE"']
    ')

    local count
    count=$(echo "$servers" | jq 'length')
    if [[ "$count" -eq 0 ]]; then
        log_warn "API returned 0 qualifying servers"
        return 1
    fi

    log_info "Found $count qualifying US/CA P2P servers"

    # Write each server to pool
    echo "$servers" | jq -c '.[]' | while read -r server; do
        local name pubkey entry_ip load country features safe_name
        name=$(json_get "$server" '.Name')
        pubkey=$(json_get "$server" '.Servers[0].X25519PublicKey // empty')
        entry_ip=$(json_get "$server" '.Servers[0].EntryIP // empty')
        load=$(json_get "$server" '.Load // 0')
        country=$(json_get "$server" '.ExitCountry')
        features=$(json_get "$server" '.Features // 0')

        if [[ -z "$pubkey" || -z "$entry_ip" ]]; then
            continue
        fi

        safe_name=$(echo "$name" | tr '#' '-' | tr ' ' '-')

        jq -n \
            --arg name "$name" \
            --arg pubkey "$pubkey" \
            --arg endpoint_ip "$entry_ip" \
            --arg country "$country" \
            --argjson features "$features" \
            --argjson load "$load" \
            '{name: $name, pubkey: $pubkey, endpoint_ip: $endpoint_ip, country: $country, features: $features, load: $load, source: "api"}' \
            > "$POOL_DIR/${safe_name}.json"
    done

    log_info "Pool updated from API"
    echo "0" > "$FAIL_COUNT_FILE"
    return 0
}

# --- Main ---

main() {
    if api_refresh; then
        log_info "API refresh successful"
    else
        local fail_count
        fail_count=$(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo "0")
        fail_count=$((fail_count + 1))
        echo "$fail_count" > "$FAIL_COUNT_FILE"

        local pool_count
        pool_count=$(find "$POOL_DIR" -name '*.json' 2>/dev/null | wc -l)

        if [[ "$fail_count" -ge 3 ]]; then
            log_warn "API failed $fail_count consecutive times. Using cached pool ($pool_count servers)."
        else
            log_info "API refresh failed (attempt $fail_count). Using cached pool ($pool_count servers)."
        fi
    fi

    # Report pool status
    local total
    total=$(find "$POOL_DIR" -name '*.json' 2>/dev/null | wc -l)
    log_info "Pool status: $total servers available"
}

main
