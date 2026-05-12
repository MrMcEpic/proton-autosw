# Changelog

All notable changes to proton-autosw will go here. Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed

- **IPv6 kill-switch loopback hole.** `config/proton0.conf.example` added an `ip6tables ... -j REJECT` rule for UID `qbittorrent` but no mirror of the IPv4 `-o lo -j ACCEPT` exception. qBit's WebUI socket is dual-stack, so any local client that resolved `localhost` to `::1` before `127.0.0.1` had its connection silently dropped — the SYN-ACK from qBit on `[::1]` was rejected by its own kill switch. Symptoms ranged from HTTP clients hanging until their timeout (100s+ for some .NET libraries) to slow startup (~90s) for libraries that retried IPv4 after a kernel-level TCP timeout. Example config and `docs/kill-switch.md` now spell out the required `ip6tables ... -o lo -j ACCEPT` rule.

## [0.1.0] — 2026-04-14

Initial public release.

### Core features

- **Automatic Proton VPN server switching** driven by throughput measurement. Swaps when the current server falls below `THRESHOLD_MBPS` for the qbittorrent user.
- **Four-way state reconciliation** at every monitor tick: the live wg peer, iptables UID-997 ACCEPT rule, `/var/lib/proton-autosw/current.json`, and `/etc/wireguard/proton0.conf` are all verified against each other and healed in place if they drift.
- **Kill-switch-aware throughput measurement.** `measure_speed` runs `curl` as the qbittorrent user, so the reading reflects what qBit actually experiences — when the kill switch is broken, the measurement is 0 Mbps and triggers a corrective switch.
- **Fast-path monitor.** When qBit's `dl_info_speed` from the WebUI API is already above threshold, the monitor skips the speed test entirely. Avoids the single-stream-under-load pessimism problem where `measure_speed` reads 6 Mbps while qBit is pushing 900.
- **Atomic hot-swap ordering.** Commit point (`current.json` + `proton0.conf` rewrite) happens between the iptables swap and the handshake wait, so a crash or kill mid-switch leaves all four state sources consistent. Handshake-fail rollback reverts all four.
- **Dynamic NAT-PMP renewal.** `proton-natpmp-renew.sh` reads the current port from `current.json` every 45 seconds. Hot-swap no longer sed-patches a hardcoded `PORT=` variable in the renew script.
- **Server pool refresh from Proton's API**, with graceful fallback to the cached pool on API failures.
- **Latency + load ranking** of pool servers every 10 minutes.
- **Lock file coordination** (`flock`) to prevent concurrent monitor/health/pool runs from stepping on each other.
- **Exponential-backoff cooldown** between switches to prevent flapping.
- **Per-server blacklisting** for candidates that handshake but don't pass traffic.

### Components

- `lib/common.sh` — shared library: logging, state, JSON helpers, speed/ping, qBit API, wg conf update, reconciliation, lock, blacklist, cooldown.
- `lib/switch-monitor.sh` — 5-minute tick: reconcile → fast path → measure → maybe swap.
- `lib/hot-swap.sh` — atomic peer swap across wg / iptables / conf / state / NAT-PMP / qBit listen port.
- `lib/health-ranker.sh` — 10-minute tick: score pool servers by `latency + load*3`.
- `lib/pool-manager.sh` — 6-hour tick: refresh pool from Proton API, filter by region, cap at `MAX_POOL_SIZE`.
- `bin/proton-natpmp-renew.sh` — 45-second tick as qbittorrent user: renew UDP+TCP lease for the current port.
- `systemd/` — eight unit files (four services + four timers) wiring everything to systemd.
- `config/config.env.example` — annotated configuration template.
- `config/proton0.conf.example` — WireGuard config template with the UID-based policy routing and kill switch PostUp/PostDown rules.
- `scripts/install.sh` — one-shot installer that copies scripts, seeds config, optionally substitutes the qbittorrent UID into proton0.conf.
- `docs/architecture.md` — design rationale and data flow.
- `docs/installation.md` — end-to-end setup walkthrough.
- `docs/configuration.md` — every config.env variable.
- `docs/troubleshooting.md` — failure modes and fixes.
