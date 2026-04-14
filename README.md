# proton-autosw

Automatic Proton VPN server selection for a **user-scoped WireGuard kill switch**, built around qBittorrent but applicable to any system user you want to lock to a VPN.

It does three things a plain `wg-quick` setup doesn't:

1. **Watches the live tunnel's throughput** from inside the kill switch (not around it) and swaps to a better Proton server automatically when things degrade.
2. **Survives drift.** If anything leaves the `wg` peer, `iptables` rule, `current.json` state, and `/etc/wireguard/proton0.conf` out of sync — power loss mid-swap, a manual `wg-quick` restart that reverts the conf file, a script killed mid-transaction — the next 5-minute tick detects and self-heals all four.
3. **Keeps the NAT-PMP port forwarding alive** across server switches with no hardcoded ports anywhere.

It is the kind of thing that is embarrassing to write down after the fact. I'm writing it down after the fact.

---

## Why this exists

A naive approach to "route qBittorrent through a VPN with a kill switch" looks like this:

1. `wg-quick up proton0`
2. Add an iptables rule that ACCEPTs UID 997 traffic on `proton0` and REJECTs everything else for that UID.
3. Walk away.

This works right up until it doesn't, in one of the most annoying ways possible: **every path that could monitor whether qBit is actually passing traffic — a root-level speedtest through `proton0`, a `ping` from the command line, `wg show` handshakes — bypasses the kill switch**. So when the kill switch is broken (which can happen from a partial hot-swap, a stale state file, a server-side IP change, a reboot that reloads a stale conf file, etc.), your monitoring says "fine, 70 Mbps through proton0", your qBittorrent client says "connected, 0 B/s", and nothing automatically recovers. On my own box this silently cost me ~two weeks of torrent throughput before I noticed.

proton-autosw fixes the class of problem, not the one instance:

- **Throughput is measured as the qbittorrent user**, so the measurement is subject to the same kill switch as the actual workload. If the rule is wrong, the measurement is zero, and the autoswitcher triggers a corrective switch.
- **A reconciliation loop** runs at the start of every monitor tick. It compares `wg show` (kernel truth) against the iptables ACCEPT rule, `/var/lib/proton-autosw/current.json`, and `/etc/wireguard/proton0.conf`. Any of them out of sync with the live `wg` peer gets repaired in place.
- **Hot-swap has a single atomic commit point.** It writes `current.json` and the wg conf file *before* the handshake wait, so a crash or kill mid-switch leaves a self-consistent system rather than a half-updated one.
- **NAT-PMP renewal reads the current port from state** on every tick. No hardcoded ports, no `sed` dance.

See [docs/architecture.md](docs/architecture.md) for the full design.

---

## What you get

```
/usr/local/lib/proton-autosw/
  common.sh            library sourced by every script
  switch-monitor.sh    5-min tick: reconcile → fast-path → measure → maybe swap
  hot-swap.sh          atomic peer swap: wg + iptables + conf + state + NAT-PMP
  health-ranker.sh     10-min tick: score pool servers by latency + load
  pool-manager.sh      6-hour tick: refresh pool from Proton's API
/usr/local/bin/
  proton-natpmp-renew.sh    45s tick: renew the NAT-PMP lease for qBit's port
/etc/systemd/system/
  proton-autosw-monitor.{service,timer}
  proton-autosw-health.{service,timer}
  proton-autosw-pool.{service,timer}
  proton-natpmp.{service,timer}
/etc/proton-autosw/
  config.env           your knobs
/var/lib/proton-autosw/
  current.json         running server state
  pool/*.json          available servers
  rankings.json        latest health-ranker output
```

---

## Quickstart

```bash
git clone https://github.com/MrMcEpic/proton-autosw.git
cd proton-autosw

# Install scripts, systemd units, seed /etc/proton-autosw/config.env
sudo ./scripts/install.sh
# Or also lay down /etc/wireguard/proton0.conf from the template:
sudo ./scripts/install.sh --wg-conf

# Edit the config — at minimum set QB_PASS
sudo "${EDITOR:-nano}" /etc/proton-autosw/config.env

# Fill in your Proton private key, peer pubkey, and endpoint IP
sudo "${EDITOR:-nano}" /etc/wireguard/proton0.conf

# Bring up the tunnel
sudo systemctl enable --now wg-quick@proton0

# Seed the server pool from Proton's API (optional — see docs/installation.md
# for how to supply API credentials)
sudo systemctl start proton-autosw-pool

# Turn on the timers
sudo systemctl enable --now proton-autosw-pool.timer \
                           proton-autosw-health.timer \
                           proton-autosw-monitor.timer \
                           proton-natpmp.timer

# Watch it work
journalctl -t proton-autosw -f
```

Full walkthrough in [docs/installation.md](docs/installation.md).

---

## Documentation

| Doc | What's in it |
|---|---|
| [docs/architecture.md](docs/architecture.md) | The component diagram, the four-way reconciliation loop, the measurement-inside-the-kill-switch insight, the NAT-PMP flow |
| [docs/installation.md](docs/installation.md) | Step-by-step setup on a clean Debian/Ubuntu box, including obtaining Proton WG config and API credentials |
| [docs/configuration.md](docs/configuration.md) | Every `config.env` variable: what it does, when you'd change it |
| [docs/kill-switch.md](docs/kill-switch.md) | Deep dive into the UID-based routing and why it works the way it does |
| [docs/troubleshooting.md](docs/troubleshooting.md) | "qBit shows firewalled", "nothing is switching", "NAT-PMP failures", how to read reconcile logs |

---

## Requirements

- Linux with WireGuard kernel module (`wireguard` — 5.6+ has it in-tree)
- Debian/Ubuntu-style `wireguard-tools` (`wg`, `wg-quick`)
- `iptables` + `ip6tables` (legacy or nftables shim)
- `jq`, `curl`, `natpmpc` (`apt install jq curl natpmpc`)
- A `qbittorrent` system user — installing `qbittorrent-nox` from the Debian/Ubuntu repos creates this automatically
- A Proton VPN Plus subscription (free tier doesn't do P2P or NAT-PMP)
- A Proton VPN WireGuard config (download from your Proton account → Downloads → WireGuard)

proton-autosw has been developed and tested on Debian 13 "trixie". It should work anywhere `wg-quick`, `iptables -m owner --uid-owner`, and systemd timers are available, but those are the assumptions baked in.

---

## Scope and non-goals

**In scope:**
- Automatic switching between Proton VPN servers under an existing wg-quick tunnel
- UID-scoped kill switch with drift healing
- NAT-PMP port forwarding lifecycle across switches
- qBittorrent listen-port synchronization

**Not in scope:**
- Setting up qBittorrent itself (install it separately)
- Routing rules for anything besides UID-based policy routing (no fwmark, no network namespaces, no containers)
- Split-tunnel to multiple VPN providers (proton-autosw only manages one Proton tunnel)
- A GUI or anything interactive

If you're running qBit in a Docker container or network namespace, this project is not the right shape — you'd use a different kill switch (iptables inside the namespace). The UID-based approach is specifically for system-level qBittorrent on the host.

---

## When to use something else

proton-autosw lives at a specific point in the design space: **qBittorrent runs directly on the host, isolation is enforced by iptables + UID-based policy routing, the rest of your stack (Sonarr, Radarr, etc.) talks to qBit over `localhost`**. If that doesn't match your constraints, one of these is probably a better fit.

### Network namespace + `wg-quick` inside it

Create a dedicated network namespace, move `proton0` into it, and run qBittorrent inside the namespace (`systemd-run --property=PrivateNetwork=... ip netns exec ...` or a custom unit that does `NetworkNamespacePath=`). The namespace has no route to the outside world except `proton0`, so **leaks are impossible by construction** — the entire ~500 lines of reconcile / hot-swap / drift-healing logic in proton-autosw becomes unnecessary because there are no iptables rules to drift.

**Use this if:** you want the strongest possible isolation guarantee, you're comfortable with `ip netns`, and you're willing to set up a `veth` bridge or a socat proxy so that non-containerized services on the host (Sonarr, Radarr, etc.) can still reach qBit's WebUI at `localhost:8090`.

**Skip this if:** the WebUI-bridge work sounds worse than the drift-healing we built, or you have many host services that need to reach qBit and would all need bridge routes.

### [gluetun](https://github.com/qdm12/gluetun) in Docker

`qmcgaw/gluetun` is a VPN client container that handles Proton VPN natively — WireGuard, server selection, NAT-PMP, kill-switch, health checks, all of it. You run qBittorrent in a second container with `network_mode: "service:gluetun"`, which shares gluetun's network namespace. Same leak-proof-by-construction property as rolling your own netns, but upstream handles everything.

**Use this if:** you're already running Docker on the host, you're happy to hand off VPN logic to a maintained upstream, and you'd rather not think about autosw's ever again. This is the answer for most people starting a fresh media box in 2026.

**Skip this if:** you're not otherwise running containers and don't want to adopt Docker just for the VPN, or you have tuning requirements (specific throughput thresholds, server rotation policies, cooldowns) that don't map cleanly onto gluetun's simpler model.

### Proton VPN's official Linux client

Their desktop client has a built-in kill switch and server switching.

**Skip this if:** you want a scoped kill switch that only affects one user. Proton's kill switch is all-or-nothing — it blocks every non-VPN path on the entire host, which defeats the whole point if you want the rest of your system on normal internet.

### When proton-autosw *is* the right answer

- Host-integrated media stack: qBit on the host, Sonarr/Radarr/Lidarr/Prowlarr/Cleanuparr/autobrr/qbit-manage/Jellystat/etc. all talking to `localhost:8090`. You'd rather not bridge a namespace or adopt Docker just for VPN isolation.
- You want kernel-observable state (`iptables -S`, `ip rule show`, `journalctl -t proton-autosw`) rather than container-opaque state. Everything the system does is inspectable with standard Linux tools.
- You have a second WireGuard tunnel (e.g. to your own VPS for reverse proxying) that qBit legitimately needs to reach. proton-autosw's `VPS_ENDPOINT_IP` preserves the side-channel rule during reconcile; gluetun has no model for "this UID is in the VPN kill switch but should also be allowed through a second tunnel".
- You want fine-grained switching policy (throughput threshold, minimum improvement factor, cooldown with exponential backoff, blacklist on post-switch throughput failure) rather than gluetun's simpler "health check + periodic rotation" model.
- You want a self-contained ~800 lines of bash you can audit in one sitting, rather than depending on a 10k-LOC Go binary with its own release cadence.

See [`docs/kill-switch.md`](docs/kill-switch.md) for the deep dive into why the UID-based approach was the only workable fit for the host-integrated stack, and what specifically goes wrong when you try to build this naively.

---

## Security

- All secrets (`QB_PASS`, `WG_PRIVATE_KEY`) live in `/etc/proton-autosw/config.env` and `/etc/wireguard/proton0.conf`. Neither is checked into git. `.gitignore` excludes `config.env` and any `proton*.conf` except `.example`.
- Scripts run as root (required for iptables, wg, and ip rule manipulation). The NAT-PMP renewal runs as `qbittorrent` so its packets are policy-routed through the tunnel.
- qBit WebUI credentials are used to read `transfer/info` and `setPreferences`. If you're uncomfortable having a password in a plaintext config file, you can set qBit to bypass auth for `127.0.0.1` and leave `QB_PASS` empty — see `docs/configuration.md`.

---

## License

MIT. See [LICENSE](LICENSE).

---

## Acknowledgments

- **Proton VPN** for publishing proper WireGuard configs and a working NAT-PMP implementation
- **Jason Donenfeld** and the WireGuard team for making a VPN protocol that's actually pleasant to script around
- The two weeks of silent torrent downtime that prompted this project
