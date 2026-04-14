# Troubleshooting

A field guide for when proton-autosw isn't behaving. Each section has symptoms, a diagnosis procedure, and the fix.

If none of these match, open an issue with:
- Distro + kernel version (`uname -a`, `cat /etc/os-release`)
- `journalctl -t proton-autosw --since "1 hour ago" --no-pager`
- `sudo iptables -S OUTPUT | grep uid-owner`
- `sudo wg show proton0`
- `sudo cat /var/lib/proton-autosw/current.json`

---

## qBittorrent shows "firewalled" or downloads 0 B/s

This is the flagship symptom — the thing proton-autosw exists to prevent, and also the thing it's most commonly used to diagnose.

**Quick sanity check:** is the external IP that qBit sees the same as your real one?

```bash
sudo -u qbittorrent curl -s https://api.ipify.org && echo
curl -s https://api.ipify.org && echo
```

If they're identical, the kill switch is leaking or the policy routing isn't active. Go to *"Everything from qbittorrent UID is leaking to my real IP"* below.

If the first one hangs or times out, the kill switch is too restrictive — either the ACCEPT rules don't include the current Proton endpoint, or `proton0` isn't up. Go to *"curl as qbittorrent times out"* below.

### curl as qbittorrent times out

Usually means the iptables ACCEPT rule is for a different endpoint than the live wg peer. This is the drift scenario proton-autosw was built to detect.

**Diagnose:**

```bash
# What does wg think the peer is?
sudo wg show proton0 endpoints
# <pubkey>  <current-proton-ip>:51820

# What does iptables allow?
sudo iptables -S OUTPUT | grep 'uid-owner.*dport 51820'
# -A OUTPUT -d <SOME_IP>/32 ... -m owner --uid-owner 997 ... --dport 51820 -j ACCEPT
```

If `<current-proton-ip>` and `<SOME_IP>` differ, you have drift. Force a reconcile tick:

```bash
sudo systemctl start proton-autosw-monitor.service
sudo journalctl -u proton-autosw-monitor.service --since "1 minute ago" --no-pager | tail -20
```

You should see a log line like:

```
WARN: reconcile: removing stale kill-switch rule for <SOME_IP> (wg is on <current-proton-ip>)
WARN: reconcile: adding missing kill-switch rule for <current-proton-ip>
```

If reconcile didn't log anything, either the monitor is blocked by the cooldown or the lock. Check:

```bash
sudo cat /var/lib/proton-autosw/last_switch_ts
# unix timestamp of last switch; diff against `date +%s`
sudo ls -la /var/lib/proton-autosw/.lock
sudo fuser -v /var/lib/proton-autosw/.lock
```

If the lock is stuck (no process holds it but another run refused to acquire it), the usual fix is a `pkill -f proton-autosw` — though this shouldn't happen because `flock -n` releases on process exit and common.sh exits cleanly.

---

## Everything from qbittorrent UID is leaking to my real IP

**Symptom:** `sudo -u qbittorrent curl -s https://api.ipify.org` returns your real (non-VPN) public IP.

**Diagnose:**

```bash
sudo ip rule show
# Look for: uidrange <UID>-<UID> lookup 51821 priority 32764
```

If there's no `uidrange` rule, wg-quick's PostUp didn't run or got rolled back. This usually means your `/etc/wireguard/proton0.conf` is missing the policy-routing PostUp lines. Compare against `config/proton0.conf.example` in this repo — specifically the three `ip rule add uidrange` lines (for tunnel routing, DNS exception, and optionally VPS exception).

If the `uidrange` rule exists but its UID doesn't match the qbittorrent user's UID:

```bash
id -u qbittorrent
# 997  (or whatever your distro assigned)
```

Fix the UID in the `ip rule` command inside `proton0.conf`:

```
PostUp = ip rule add uidrange 997-997 lookup 51821 priority 32764
PostDown = ip rule del uidrange 997-997 lookup 51821 priority 32764
```

Then `sudo systemctl restart wg-quick@proton0`.

Also verify the qBittorrent service is actually running as user `qbittorrent`:

```bash
systemctl cat qbittorrent-nox | grep ^User
# User=qbittorrent
ps -o user,cmd -p "$(pgrep -f qbittorrent-nox | head -1)"
# qbittor+   /usr/bin/qbittorrent-nox --webui-port=...
```

If the service is running as a different user (say `root` or the user who started it via the terminal), the kill switch rules don't apply and leaks are expected. Fix the systemd unit to set `User=qbittorrent`.

---

## Autosw not switching, throughput is bad

You expect switches but none are happening.

**Check the monitor's decision log:**

```bash
sudo journalctl -u proton-autosw-monitor.service --since "1 hour ago" --no-pager | grep -E "transferring|throughput|switch|cooldown|WARN|ERROR" | tail -30
```

Common reasons for no switch:

### "qBit actively transferring X Mbps — VPN healthy, skipping speed test"

The fast path is firing and saying qBit is already above the threshold. If you *want* the autosw to do something, `THRESHOLD_MBPS` is the wrong threshold — see `config.env`. The fast path is "don't switch if qBit is clearly moving data", which is usually what you want. Suspicious case: qBit's `dl_info_speed` is non-zero because one torrent is being seeded from a single fast source, and everything else is stalled. Fast path reports healthy, autosw doesn't switch, queues don't drain. Solution: lower `THRESHOLD_MBPS` so the fast path is harder to satisfy.

### "Cooldown active: Ns remaining"

The cooldown is blocking a switch. If you just swapped 10 minutes ago and it went badly, you have to wait for the cooldown to elapse. You can shorten `COOLDOWN_SECONDS` in config.env if you want faster recovery, but the exponential backoff is there to prevent infinite flapping.

### "Hit max consecutive switches (N) — waiting for next health ranking cycle"

The monitor has given up trying candidates until the next health-ranker run. This usually means all your top-ranked servers are broken. Check `rankings.json`:

```bash
jq '.[] | {name, latency_ms, load_pct, score, note}' /var/lib/proton-autosw/rankings.json
```

And force a re-rank:

```bash
sudo systemctl start proton-autosw-health.service
```

### "Another proton-autosw process is running"

Lock contention. Usually transient — the next timer tick will succeed. If this persists, see *"curl as qbittorrent times out" → lock check* above.

---

## NAT-PMP failing / qBit listen port mismatched

**Symptom:** qBit's transfer info shows `connection_status: "firewalled"` even though the VPN works and downloads are flowing. Incoming connections aren't reaching qBit.

**Check the current port:**

```bash
sudo jq -r .natpmp_port /var/lib/proton-autosw/current.json
curl -s -b /tmp/qbt-cookies -c /tmp/qbt-cookies -d "username=$QB_USER&password=$QB_PASS" http://localhost:8090/api/v2/auth/login
curl -s -b /tmp/qbt-cookies http://localhost:8090/api/v2/app/preferences | jq -r .listen_port
```

If `natpmp_port` is `0`, the most recent hot-swap's NAT-PMP request failed. Proton's NAT-PMP occasionally glitches — usually resolves on the next switch or restart. Force a manual retry by triggering another swap:

```bash
# Switch to the top-ranked candidate via a health check
sudo systemctl start proton-autosw-monitor.service
```

If `natpmp_port` is non-zero but `listen_port` doesn't match, the qBit WebUI update during hot-swap didn't land. This is unusual — check that `QB_API` and `QB_PASS` in `config.env` are correct, then retry as above.

**If NAT-PMP is consistently failing:**

```bash
sudo -u qbittorrent natpmpc -a 1 1 udp 60 -g 10.2.0.1
# Should print "Mapped public port NNNNN protocol UDP Private port 1 Lifetime 60"
```

If that command itself fails, either:
- The wg tunnel isn't passing traffic (check `wg show proton0 latest-handshakes`);
- You're not on a Proton Plus subscription (free tier doesn't do NAT-PMP);
- Your chosen server doesn't support NAT-PMP (`pool-manager.sh` filters for the P2P feature but Proton's mapping of features to servers has changed before).

---

## `wg-quick@proton0` fails to start at boot

**Symptom:** `systemctl status wg-quick@proton0` shows the service in failed state after reboot.

**Diagnose:**

```bash
sudo systemctl status wg-quick@proton0
sudo journalctl -u wg-quick@proton0 -b --no-pager | tail -40
```

Common causes:

### "Address already assigned" / "RTNETLINK answers: File exists"

Leftover state from an unclean shutdown. The interface or routing table still has entries from the previous run. Clean up manually:

```bash
sudo wg-quick down proton0 2>/dev/null
sudo ip link del proton0 2>/dev/null
sudo ip route flush table 51821 2>/dev/null
sudo ip rule del uidrange $(id -u qbittorrent)-$(id -u qbittorrent) lookup 51821 priority 32764 2>/dev/null
sudo systemctl start wg-quick@proton0
```

### "jq: command not found" in PostUp

The PostUp line that reads `current.json` for the kill-switch rule fails if `jq` isn't installed. `apt install jq` fixes this.

### "Permission denied" reading `current.json`

The file is owned by root, but wg-quick's PostUp runs as root, so this shouldn't happen. If it does, check `ls -la /var/lib/proton-autosw/current.json` and `chmod 644` it.

---

## Pool is empty / `rankings.json` missing

**Symptom:** `switch-monitor.sh` logs "No rankings file yet — skipping".

**Diagnose:**

```bash
ls /var/lib/proton-autosw/pool/ | wc -l
ls -la /var/lib/proton-autosw/rankings.json
sudo journalctl -u proton-autosw-pool -n 20 --no-pager
```

If the pool is empty:
- The API refresh is failing. Check that `/var/lib/proton-autosw/api-creds.json` exists and has valid session cookies (see [installation.md § Step 7](installation.md#step-7--seed-the-server-pool)).
- Or manually seed the pool with JSON files (see the same section).
- Force a refresh: `sudo systemctl start proton-autosw-pool`

If the pool has servers but `rankings.json` is missing or stale:

```bash
sudo systemctl start proton-autosw-health
sudo journalctl -u proton-autosw-health -n 20 --no-pager
```

---

## Proton API keeps returning 401

**Symptom:** `pool-manager.sh` logs `API error (code=401): Invalid access token`.

Your Proton session cookies have expired. Log into [account.protonvpn.com](https://account.protonvpn.com) in a browser, re-grab the cookies from DevTools, and rewrite `/var/lib/proton-autosw/api-creds.json`. See [installation.md § Step 7](installation.md#step-7--seed-the-server-pool) for the exact format.

This doesn't break anything immediately — the pool manager falls back to the cached pool and autosw keeps working. But if you never refresh it, the pool will stop reflecting Proton's actual server availability over time.

---

## Reading the reconcile log

`reconcile_killswitch` prints `[WARN]` lines only when it actually heals drift. If everything is already consistent, it's silent. This makes `journalctl -t proton-autosw | grep reconcile` a good way to spot how often drift is happening — ideally, zero times after a clean install.

The three drift-repair messages look like this:

```
WARN: reconcile: removing stale kill-switch rule for <IP> (wg is on <current>)
WARN: reconcile: adding missing kill-switch rule for <current>
WARN: reconcile: current.json peer <pk>...@<ip> != wg <pk>...@<ip>, updating
WARN: reconcile: /etc/wireguard/proton0.conf [Peer] <pk>...@<ip> != wg <pk>...@<ip>, updating
```

If you see any of these, proton-autosw just saved you from an outage. If you see them repeating on every tick, *something else* is rewriting state between ticks — the most likely culprit is a cron job, a shell history, or `wg-quick@proton0` being restarted by systemd after each reconcile (which could indicate a dependency loop). Investigate with:

```bash
sudo journalctl -u wg-quick@proton0 --since "30 minutes ago" --no-pager
```

If `wg-quick@proton0` is constantly restarting, the fix is not in proton-autosw — look at what's triggering the restarts. Common causes: `Restart=on-failure` in a unit override, a health-check script elsewhere in your stack, or a crash loop in the tunnel itself (check `dmesg` for kernel-level wireguard errors).

---

## "Server handshakes but doesn't pass traffic" cascade

**Symptom:** The log shows a rapid sequence of switches, each to a different server, each one blacklisted after post-switch verification fails with 0 Mbps.

This is proton-autosw correctly detecting that every candidate it tries is broken — but it can't figure out that the problem is on YOUR end rather than Proton's. Possible causes:

1. **Your internet is down.** Check with a non-VPN curl: `curl -s https://api.ipify.org`.
2. **Your ISP is blocking UDP 51820** to Proton's networks. Rare but happens — some ISPs selectively throttle or block known VPN protocols.
3. **A firewall upstream of the box** (router, pfSense, etc.) is eating the outbound UDP.
4. **The `measure_speed` URL is blocked** but WireGuard isn't. Try changing `TEST_FILE_URL` to a different host.

Stop the monitor while investigating:

```bash
sudo systemctl stop proton-autosw-monitor.timer
```

Clear blacklists so servers aren't permanently flagged:

```bash
sudo rm /var/lib/proton-autosw/blacklist
```

Fix the underlying issue, then re-enable:

```bash
sudo systemctl start proton-autosw-monitor.timer
```
