# Configuration reference

Every variable in `/etc/proton-autosw/config.env`, what it does, the default value, and when you'd want to change it.

The config file is a plain bash snippet: quoted values, `#` for comments. `common.sh` sources it at startup via `source "$CONFIG_FILE"`, so everything in the file becomes an environment variable for the duration of the script run.

---

## Switching behavior

### `THRESHOLD_MBPS`

**Default: `10`**

Monitor swaps away from the current server if `measure_speed` reads below this value (Mbps). Because `measure_speed` runs as the `qbittorrent` user and goes through the kill switch, this effectively asks *"does qBit have at least X Mbps of usable bandwidth?"* — not *"is the raw tunnel running at X Mbps?"*.

**When to change it:** Raise it if you have gigabit upstream and you'd rather hop servers than sit at 30 Mbps. Lower it if you're on a modest connection where 10 Mbps is already most of your uplink. Don't set it higher than your ISP can actually deliver or you'll flap between servers chasing an unreachable target.

### `MIN_IMPROVEMENT_FACTOR`

**Default: `2`**

Only used for the "improvement confirmed" log line after a successful swap. Doesn't gate the switch — it still happens — but the log distinguishes "great, X was actually twice as fast as before" from "we swapped but didn't really gain anything".

**When to change it:** Rarely. It's a reporting knob.

### `COOLDOWN_SECONDS`

**Default: `900`**

Minimum time between switches. Prevents the monitor from swapping every tick when several servers are all slightly below threshold. Uses exponential backoff on consecutive switches (base, base×2, base×4, capped at 1 hour) — the `check_cooldown` function in `common.sh` reads `consecutive_switches` from state and multiplies accordingly.

**When to change it:** Lower it if you want faster recovery from bad servers. Raise it if you're seeing switch flapping — but `MAX_CONSECUTIVE_SWITCHES` is a better knob for that.

### `MAX_CONSECUTIVE_SWITCHES`

**Default: `3`**

Hard cap on consecutive switches before the monitor gives up and waits for the next health-ranker run. When the counter hits this, the monitor logs a warning and exits without measuring. The counter resets when a switch is followed by a successful "throughput OK — no switch needed" tick (meaning the new server is stable).

**When to change it:** Lower to 1 or 2 if you want to be paranoid about flapping. Raise if you're on a genuinely flaky connection where a burst of switches is expected.

### `POST_SWITCH_THRESHOLD_MBPS`

**Default: `5`**

After `hot-swap.sh` completes a switch, it waits 5 seconds and measures throughput on the new server. If the result is below this value, hot-swap exits with code 2 and the monitor blacklists the candidate for `BLACKLIST_DURATION` seconds. This catches "server handshakes but doesn't pass traffic" failures that look healthy to `wg show` but aren't useful.

**When to change it:** Rarely. It's typically set to roughly half of `THRESHOLD_MBPS` — enough that a temporarily slow server doesn't immediately get blacklisted, but low enough that a genuinely broken one does.

### `BLACKLIST_DURATION`

**Default: `3600`** (1 hour)

How long a server stays blacklisted after failing the post-switch verification. Blacklisted servers are skipped by both `switch-monitor.sh` (when picking candidates) and `health-ranker.sh` (skipped during ranking).

**When to change it:** Lower if you want blacklisted servers to get another shot sooner. Raise if you suspect servers stay broken for longer periods on Proton's side.

---

## Server pool

### `REGIONS`

**Default: `"US,CA"`**

Comma-separated ISO country codes for the pool. `pool-manager.sh` fetches all P2P servers from Proton's API and filters by this list.

**When to change it:** Set it to match the countries you care about. `"US"` for US-only, `"US,CA,MX"` for North America, `"DE,NL,CH"` for European privacy-conscious setups. Empty string is treated as "no filter" by the underlying jq, but keep it as a comma-separated list for clarity.

### `MAX_POOL_SIZE`

**Default: `20`**

Upper bound on the pool size. `pool-manager.sh` sorts qualifying servers by their API-reported `Load` (ascending) and keeps the first N. The rationale: low-load servers are probably the best bets, and 20 is enough for `health-ranker.sh` to find good candidates without spending forever pinging.

**When to change it:** Raise for a larger search space (slower ranking, more diversity). Lower if you only want a handful of specific servers considered.

### `HEALTH_TOP_N`

**Default: `5`**

Reserved — not currently used by `health-ranker.sh`, which ranks all pool servers. Left in the config for forward compatibility with a planned "rank the top N by latency, then deep-test those" optimization.

**When to change it:** Don't bother until it's actually wired up.

---

## Paths

### `POOL_DIR`, `STATE_DIR`, `LIB_DIR`

**Defaults: `/var/lib/proton-autosw/pool`, `/var/lib/proton-autosw`, `/usr/local/lib/proton-autosw`**

Where pool/state/library files live. The installer creates these; you almost certainly don't need to change them. If you do, make sure the `proton-autosw-*.service` ExecStart paths point at the matching locations and that the state dirs are writable by root.

---

## Throughput test endpoints

### `TEST_FILE_URL`

**Default: `https://speed.cloudflare.com/__down?bytes=10000000`** (10 MB)

The URL `measure_speed` downloads when doing a full throughput measurement (the slow path in `switch-monitor.sh`). Any URL that reliably serves a file of this approximate size will work. Cloudflare's endpoint is convenient because the size is configurable via query string and it's reachable from virtually every Proton exit.

**When to change it:** If you're behind a Cloudflare block on your Proton server (rare), swap in a different 10MB file. Or lower the byte count to make measurements finish faster at the cost of more variance.

### `VERIFY_FILE_URL`

**Default: `https://speed.cloudflare.com/__down?bytes=1000000`** (1 MB)

Smaller variant used by `hot-swap.sh` for post-switch verification. Measurements need to be quick to minimize the "mid-switch" window.

**When to change it:** Same as `TEST_FILE_URL`.

---

## WireGuard tunnel

### `WG_INTERFACE`

**Default: `proton0`**

Name of the wg-quick interface proton-autosw manages. The install script and proton0.conf.example both assume `proton0`. Changing this to a different name requires:

- Renaming `/etc/wireguard/proton0.conf` → `/etc/wireguard/<name>.conf`
- Updating `WG_INTERFACE` in `config.env`
- Updating the `After=` lines in the systemd unit files
- Restarting everything

**When to change it:** Only if you already have something else on `proton0` and need to coexist. Most installations should leave it alone.

### `WG_PORT`

**Default: `51820`**

The UDP port Proton's WireGuard endpoints listen on. Proton exclusively uses 51820 as of writing.

**When to change it:** Don't, unless Proton changes their spec.

### `NATPMP_GATEWAY`

**Default: `"10.2.0.1"`**

Proton's inside-tunnel gateway. `natpmpc -g <this>` is how we reach their NAT-PMP service. This is Proton-wide — every tunnel uses `10.2.0.1` as the gateway.

**When to change it:** Don't, unless Proton changes their spec.

---

## qBittorrent WebUI

### `QB_API`

**Default: `"http://localhost:8090"`**

Base URL for qBit's WebUI API. The scripts hit `/api/v2/auth/login`, `/api/v2/app/preferences`, `/api/v2/app/setPreferences`, and `/api/v2/transfer/info`.

**When to change it:** If your qBit WebUI is on a different port (Debian's `qbittorrent-nox` package often defaults to 8080), or if you've bound it to a different address. **Must be an address proton-autosw can actually reach** — typically `localhost` or `127.0.0.1`. Don't point it at a hostname resolved via the VPN; `switch-monitor.sh` runs as root and isn't in the qbittorrent UID's routing tables.

### `QB_USER`

**Default: `"admin"`**

qBit WebUI username. Debian's package defaults to `admin`.

**When to change it:** If you've changed it in qBit's WebUI settings.

### `QB_PASS`

**Default: `""`** (empty; **REQUIRED**)

qBit WebUI password. You must set this for the scripts to be able to read `transfer/info` (the fast-path check) and write `setPreferences` (updating the listen port after a swap).

**When to change it:** Whenever you rotate your WebUI password.

**If you're uncomfortable having a plaintext password in `/etc/proton-autosw/config.env`:** qBit supports an "Bypass authentication for clients on localhost" option (**Options → WebUI → Authentication**). Turn that on and `QB_PASS` becomes irrelevant — login requests succeed without a password. The scripts don't need to do anything different. This is a reasonable tradeoff if you trust everyone who already has root on the box (which, to use proton-autosw at all, you must).

---

## Proton API

### `PROTON_API_HOST`

**Default: `"account.protonvpn.com"`**

Hostname for the Proton API. Leave alone.

### `PROTON_API_CREDS`

**Default: `/var/lib/proton-autosw/api-creds.json`**

Path to a JSON file with your Proton session cookies. See [installation.md § Step 7](installation.md#step-7--seed-the-server-pool) for the required format and how to obtain the values.

`pool-manager.sh` reads this file on every refresh. If it's missing or the credentials are stale, the refresh logs a warning, increments a failure counter, and continues with the cached pool — proton-autosw works fine without API access as long as you've manually seeded a few servers.

**When to change it:** If you want to keep credentials in a different location (e.g. a secrets tool), point this at the file path.

---

## Optional: VPS split-tunnel protection

### `VPS_ENDPOINT_IP`

**Default: `""`** (empty — no protection)

If you run a **second** WireGuard tunnel to your own VPS alongside proton0 (for example, to expose qBit's WebUI to the internet via a reverse proxy), that tunnel's public endpoint is an IP that should also be in your iptables ACCEPT list for the qbittorrent UID. Setting `VPS_ENDPOINT_IP` to the VPS's public IP tells `reconcile_killswitch` to preserve that rule when sweeping stale entries — otherwise reconcile would see "not the current Proton endpoint, not empty" and delete it.

**When to set it:** Only if you're running a second WG tunnel for side-channel access and the qbittorrent user legitimately needs to reach it. If you're just using proton-autosw as intended (one Proton tunnel, no second VPN), leave this empty.

**Security note:** Setting `VPS_ENDPOINT_IP` is an exception to the kill switch. Make sure you actually want qBit's UID able to reach that IP. The preserved rule only allows UDP to port 51820 on that specific IP, so it's narrow — but it's still a deliberate hole.

---

## Logging

### `LOG_TAG`

**Default: `"proton-autosw"`**

The tag passed to `logger` for journald entries. All proton-autosw log lines show up under this tag, so `journalctl -t proton-autosw -f` gives you a unified live view.

**When to change it:** If you want to group proton-autosw logs under a custom identifier (e.g. if you're running multiple autosw instances against different VPN providers, which isn't actually supported but the log tag would at least differentiate them).

---

## Variables NOT in config.env

A couple of things look like they'd belong here but don't:

- **`QBIT_UID`** — the numeric UID of the `qbittorrent` system user. This is used by `/etc/wireguard/proton0.conf`'s `uidrange` rule, not by any of the autosw scripts directly. `install.sh --wg-conf` substitutes it into the conf file template at install time. The autosw scripts use `--uid-owner qbittorrent` (resolving to UID at iptables insertion time), so they work regardless of the numeric value.
- **`WG_PRIVATE_KEY`** — Proton's private key. Lives in `/etc/wireguard/proton0.conf`, not in `config.env`. The only thing that needs it is `wg-quick` itself, and it reads it directly from the conf file.
