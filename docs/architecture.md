# Architecture

This document explains how proton-autosw is put together, what problem each piece solves, and why the design choices that look weird actually matter. If you just want to install it, go read [installation.md](installation.md); if you're trying to understand why it's structured this way, you're in the right place.

---

## The problem, precisely

You want a single-host Linux machine where **one system user** (`qbittorrent`) is forced through a WireGuard tunnel to Proton VPN, and every other user stays on the normal internet. The tunnel should never leak — if the VPN goes down, qBit's traffic should stop flowing rather than fall back to your real IP.

This is the "kill switch" pattern. The standard implementation uses `iptables -m owner --uid-owner <uid>` to ACCEPT qBit's traffic on the VPN interface and REJECT anything else from that UID:

```
iptables -A OUTPUT -m owner --uid-owner qbittorrent -o proton0 -j ACCEPT
iptables -A OUTPUT -m owner --uid-owner qbittorrent -o lo      -j ACCEPT
iptables -A OUTPUT -m owner --uid-owner qbittorrent -j REJECT
```

Plus one gotcha: WireGuard encrypts qBit's inner packet, then emits an *outer* UDP packet to the Proton server's public IP. That outer packet also inherits the originating socket's UID, so you need a fourth rule:

```
iptables -A OUTPUT -m owner --uid-owner qbittorrent \
    -d <proton-endpoint-ip> -p udp --dport 51820 -j ACCEPT
```

Plus UID-based policy routing, so qBit's traffic actually ends up on `proton0` in the first place:

```
ip route add default dev proton0 table 51821
ip rule add uidrange 997-997 lookup 51821 priority 32764
```

**This works. And it breaks in subtle ways.**

---

## The failure modes

### 1. Proton changes the peer IP

Proton VPN doesn't guarantee a stable public IP for a given server. If you get lucky, a server stays on the same IP for months. If you don't, it rotates without notice. The moment it rotates:

- `wg show` says the peer is `A.B.C.D:51820`
- iptables ACCEPT rule still has the old `W.X.Y.Z:51820`
- Outer UDP packets from qBit's UID get REJECTed → qBit sees nothing
- Everyone else on the system still reaches the internet normally → you don't notice

### 2. Naive throughput monitoring bypasses the kill switch

If you set up a watchdog that runs `curl --interface proton0` as root every 5 minutes to see whether the tunnel's working, you're measuring something totally disconnected from what qBit experiences. Root isn't subject to the UID kill switch. The watchdog reports "70 Mbps, all good" while qBit is frozen at 0.

### 3. Hot-swap can half-succeed

A script that does:

```
wg set proton0 peer <new> endpoint <new-ip>:51820  # kernel state change
iptables -D OUTPUT ... -d <old-ip>                  # kernel state change
iptables -I OUTPUT ... -d <new-ip>                  # kernel state change
write_state current.json                            # on-disk state
```

…is fine in the happy path, but if the process dies after the `wg set` and before `write_state`, the running tunnel and the state file disagree. Any subsequent reconciliation that trusts `current.json` as the source of truth will make things worse.

### 4. `wg-quick` restart reverts the endpoint

This is the nasty one. `/etc/wireguard/proton0.conf` has an `Endpoint = A.B.C.D:51820` line in its `[Peer]` block. Hot-swap changes the **running** endpoint via `wg set`, but it doesn't touch the conf file. So when anything restarts the tunnel — a reboot, `systemctl restart wg-quick@proton0`, a power flicker — `wg-quick up` reads the conf file and connects to whatever was baked in at first generation, silently ignoring everything autosw has done since.

The first two failure modes are why proton-autosw exists at all. The third and fourth are why it has a reconciliation loop and a non-trivial hot-swap transaction ordering. All four got demonstrated on my own box in the space of a month.

---

## The design

### Four state sources, one source of truth

proton-autosw models the system as four pieces of state that must all agree:

| State | Lives in | Written by | Read by |
|---|---|---|---|
| **wg peer** (pubkey + endpoint) | Kernel, `wg show proton0` | `wg set`, `wg-quick up` | Everything that routes qBit traffic |
| **iptables ACCEPT rule** | Kernel, `iptables OUTPUT` | `iptables -A/-I/-D` | Every packet qBit tries to send |
| **`current.json`** | `/var/lib/proton-autosw/current.json` | `hot-swap.sh`, `reconcile_killswitch` | `switch-monitor.sh`, `proton-natpmp-renew.sh`, `wg-quick` PostUp |
| **`proton0.conf`** | `/etc/wireguard/proton0.conf` | `hot-swap.sh`, `reconcile_killswitch` | `wg-quick up` (at boot, at restart) |

**The kernel `wg` peer is the source of truth.** Everything else derives from it. This is the only piece of state the kernel is authoritative on, and the one no userspace bug can silently corrupt — if you can't reach `wg show`, the system is broken in a much bigger way than this project can address.

### The reconciliation loop

Every five minutes, `switch-monitor.sh` runs `reconcile_killswitch()` before it does anything else. That function:

1. Reads the current `wg show proton0 dump` peer (pubkey, endpoint).
2. Looks up the server name in the pool (`/var/lib/proton-autosw/pool/*.json`) by matching pubkey.
3. Walks the `iptables -S OUTPUT` rules for `--uid-owner 997 ... --dport 51820 -j ACCEPT`:
   - If the live wg endpoint is in the list: nothing to do for iptables.
   - If it isn't: add it before the REJECT rule.
   - Any other endpoint IP in the list that isn't the live wg endpoint and isn't `VPS_ENDPOINT_IP`: delete it as stale.
4. Walks `current.json`. If `endpoint_ip`, `pubkey`, or `name` (when we could resolve it from the pool) don't match the live wg state, rewrites the file with `jq`.
5. Parses the `[Peer]` block of `/etc/wireguard/proton0.conf`. If its `PublicKey` or `Endpoint` don't match the live wg state, rewrites the `[Peer]` block via `update_wg_conf_peer` (preserving the rest of the file, atomic tmp + rename).

After reconcile runs, all four state sources agree with the kernel. This is cheap (one `wg show`, one `iptables -S`, a few `jq` calls), runs regardless of what else the monitor decides to do, and repairs any of the failure modes above within 5 minutes of them happening.

### Measurement inside the kill switch

After reconcile, `switch-monitor.sh` decides whether to swap. The naive path would be to run a curl-based speedtest through `proton0` and switch if the result is below `THRESHOLD_MBPS`. We deliberately don't do that as root, because it would see the *tunnel's* throughput rather than *qBit's* throughput — meaning it would happily report "fine" during a broken-kill-switch outage.

Instead:

1. **Fast path.** Ask the qBit WebUI for `transfer/info.dl_info_speed`. If qBit is currently downloading above `THRESHOLD_MBPS`, the VPN is obviously working and we skip the speedtest entirely. This matters because the speedtest runs under load (see next step) and would otherwise get squeezed by qBit's own peer connections.
2. **Slow path.** If qBit is idle (nothing active, or below threshold), run `measure_speed` — which calls `sudo -u qbittorrent curl ...` against a Cloudflare speed-test endpoint. Crucially this is run as the qbittorrent user, so it's subject to the exact same UID policy routing and kill switch as the real workload. If the kill switch is broken, the curl times out and returns 0 Mbps, which trips the threshold and triggers a corrective switch — which in turn calls hot-swap, which calls `update_wg_conf_peer` and updates iptables, which repairs the drift.

The fast path is there because running `measure_speed` under heavy load is noisy (single-stream TCP through a VPN vs. dozens of parallel torrent connections), not because the slow path is wrong. When qBit is idle, the slow path is accurate.

### Hot-swap transaction ordering

`hot-swap.sh` does eight things in a specific order. The ordering is chosen so that:
- Every failure mode between "we touched the kernel" and "we finished" leaves the system in a **self-consistent state** that the next reconcile tick or `wg-quick up` can recover from.
- The handshake wait (the longest, riskiest step) is **before** the commit point for iptables, but after the commit points for `wg set` and state files, so a failed handshake rolls back cleanly.

The flow:

```
1. wg set peer <NEW>               ← kernel: tunnel now tries NEW
2. iptables swap OLD → NEW         ← kernel: packets can now reach NEW
                                     (and old packets to OLD are now REJECTed)
2.5. COMMIT POINT:
     update_wg_conf_peer NEW       ← disk: proton0.conf → NEW
     write current.json NEW        ← disk: current.json → NEW (with port=0)
3. Wait up to 30s for handshake
     ↓ on failure:
     Rollback all 4 state sources back to OLD and exit 1
     ↑ on success:
     Continue
4. natpmp_request                  ← new NAT-PMP port allocation
5. qb_set_port                     ← qBit WebUI listen_port update
6. write current.json NEW          ← rewrite with final natpmp_port
7. Append history.log
8. Post-switch throughput verify
     ↓ on failure:
     exit 2 (caller blacklists this server)
```

Notes:

- **Step 2.5 is the commit point.** Before 2.5, we can abort and the only state change is in-kernel (one `wg set`, some iptables moves); a reboot or crash reverts all of it. After 2.5, every state source agrees with the new server, so even a process kill leaves things consistent.
- **The rollback block covers all four state sources.** Early versions only rolled back `wg set` and iptables; the conf file and `current.json` would stay on the failed new server until the next reconcile tick picked them up. Not broken, but the log was confusing. Now rollback is symmetric.
- **Step 4 onward runs under `set +e`.** Past the handshake, the tunnel is already switched — aborting here would leave qBit unable to use the new server. NAT-PMP failures, qBit WebUI failures, etc., get logged but don't bail out. The worst case is "qBit is on a server, but the NAT-PMP port didn't get allocated" — which just means no incoming connections, not a broken tunnel.
- **`current.json` gets written twice by design.** The first write at step 2.5 only has `natpmp_port: 0` — it's a placeholder so the file is consistent with iptables/wg immediately. Step 6 rewrites it with the real port once NAT-PMP succeeds. `proton-natpmp-renew.sh` reads `natpmp_port` from the file, so the second write is what makes renewals start working.

### NAT-PMP lifecycle

Proton's NAT-PMP implementation is per-tunnel: once a port is allocated for a session, renewing the lease with the same port keeps it alive. When the tunnel gets re-established (a fresh peer or a restart), the previous allocation is gone and the next request gets a fresh port.

This means the port is tightly coupled to the "current hot-swap generation". The design:

- `hot-swap.sh` calls `natpmp_request` (from `common.sh`) after the handshake succeeds. It runs `natpmpc -a 1 1 udp 60 -g 10.2.0.1` as `qbittorrent` (so the packet is policy-routed through the tunnel) and parses the assigned port from the response.
- The port is written to `current.json.natpmp_port`, and pushed to qBit via `setPreferences`.
- `proton-natpmp-renew.sh` runs every 45 seconds as the qbittorrent user, reads `natpmp_port` from `current.json`, and renews UDP + TCP leases via `natpmpc -a <port> <port> ...`.

Previously, the renewal script hardcoded the port as `PORT=<number>` and hot-swap `sed`'d it on every switch. That was fragile — the `sed` could silently fail, the hardcoded port could drift from qBit's actual listen port, etc. Reading the port from `current.json` on every renew tick eliminates that whole class of bug: there's one source of truth (`current.json.natpmp_port`), written by hot-swap, read by the renew script.

---

## Lock file and concurrency

All three long-running scripts (`switch-monitor.sh`, `health-ranker.sh`, `pool-manager.sh`) acquire an exclusive `flock` on `/var/lib/proton-autosw/.lock` via `acquire_lock()` in `common.sh`. The lock is held for the duration of the script, released automatically on exit. If a script can't acquire it, it logs "Another proton-autosw process is running" and exits cleanly.

`hot-swap.sh` is **not** behind the lock directly — it inherits the lock from whichever top-level script spawned it (almost always `switch-monitor.sh`). This means you shouldn't run `hot-swap.sh` by hand while the monitor timer is active, but it does mean a single switch-monitor invocation holds the lock across its entire reconcile → measure → hot-swap → verify sequence.

`proton-natpmp-renew.sh` **does not** acquire the lock. It's a short, read-only operation from state's perspective — it reads `current.json` and sends NAT-PMP packets. It runs under its own systemd timer every 45 seconds and can safely run concurrently with the monitor/health/pool scripts.

---

## Data flow summary

```
                  ┌────────────────────────┐
                  │ pool-manager.sh  (6h)  │
                  │  fetches Proton API    │
                  │  writes pool/*.json    │
                  └───────────┬────────────┘
                              │
                              ▼
                  ┌────────────────────────┐
                  │ health-ranker.sh (10m) │
                  │  pings each pool server│
                  │  writes rankings.json  │
                  └───────────┬────────────┘
                              │
                              ▼
                  ┌────────────────────────┐
                  │ switch-monitor.sh (5m) │
                  │  1. reconcile_killswit │◄── heals drift in all 4 state sources
                  │  2. qBit fast-path     │
                  │  3. measure_speed qbit │◄── runs as UID 997, inside the kill switch
                  │  4. maybe hot-swap.sh  │
                  └───────────┬────────────┘
                              │ (on switch decision)
                              ▼
                  ┌────────────────────────┐
                  │ hot-swap.sh            │
                  │  wg + iptables         │
                  │  + proton0.conf        │
                  │  + current.json        │
                  │  + NAT-PMP + qBit port │
                  └───────────┬────────────┘
                              │
                              ▼
                  ┌────────────────────────┐
                  │ proton-natpmp-renew.sh │
                  │  (45s timer, UID qbit) │◄── reads current.json.natpmp_port
                  │  keeps lease alive     │
                  └────────────────────────┘
```

---

## File reference

- **`lib/common.sh`** — shared functions: logging, state helpers, `measure_speed`, `measure_ping`, qBit API helpers, `update_wg_conf_peer`, `reconcile_killswitch`, `acquire_lock`, blacklist management, cooldown.
- **`lib/switch-monitor.sh`** — 5-minute tick. Reconcile → fast path → speed measurement → if below threshold, try up to 3 ranked candidates via `hot-swap.sh`.
- **`lib/hot-swap.sh`** — atomic peer swap. Called by `switch-monitor.sh`. Can also be invoked manually (carefully — don't run concurrently with a timer-triggered monitor).
- **`lib/health-ranker.sh`** — 10-minute tick. Scores pool servers by `ping_ms + load * 3` (lower = better). Writes `rankings.json`.
- **`lib/pool-manager.sh`** — 6-hour tick. Fetches P2P server list from the Proton API, filters by `REGIONS`, keeps the `MAX_POOL_SIZE` lowest-loaded. Falls back to the cached pool if the API is down.
- **`bin/proton-natpmp-renew.sh`** — 45-second tick, runs as `qbittorrent`. Reads the current port from `current.json` and renews the NAT-PMP lease.
- **`systemd/*.{service,timer}`** — the unit files wiring each of the above to systemd timers.
- **`config/config.env.example`** — configuration template. Every variable documented inline.
- **`config/proton0.conf.example`** — WireGuard config template showing the UID-based routing and kill switch setup.
