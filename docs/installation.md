# Installation

Start-to-finish setup on a clean Debian 13 / Ubuntu 24.04 box. Adapt as needed for other distros.

---

## Prerequisites

You need:

1. A Proton VPN **Plus** subscription. Free-tier servers don't support P2P or NAT-PMP, so autosw has nothing to select from.
2. A Linux host running systemd with the WireGuard kernel module available (`modprobe wireguard` should work; kernels 5.6+ have it in-tree).
3. `qBittorrent-nox` installed via your distro package manager (creates the `qbittorrent` system user for you).
4. Root access. Everything proton-autosw does (iptables, `wg set`, `ip rule`, writing to `/etc`) requires it.

Install the runtime dependencies:

```bash
sudo apt install wireguard-tools iptables jq curl natpmpc qbittorrent-nox
```

Verify qBittorrent created its system user:

```bash
id qbittorrent
# uid=997(qbittorrent) gid=985(qbittorrent) groups=985(qbittorrent)
```

Start the qBittorrent service if the package didn't:

```bash
sudo systemctl enable --now qbittorrent-nox
```

Open the WebUI in a browser (default `http://localhost:8080` — yes, despite the command being `qbittorrent-nox`, the default WebUI port varies by distro; on Debian it's 8080, on some others 8090) and set a password. Remember it — you'll put it in `config.env` later.

> **Note on WebUI port.** proton-autosw defaults to `QB_API="http://localhost:8090"` in the example config. If your qBittorrent is on a different port, update `QB_API` after installation.

---

## Step 1 — Clone and install

```bash
git clone https://github.com/MrMcEpic/proton-autosw.git
cd proton-autosw
sudo ./scripts/install.sh --wg-conf
```

`install.sh` does the following:

- Checks that `wg`, `iptables`, `jq`, `curl`, `natpmpc`, and the `qbittorrent` user all exist. Bails out with a useful error if anything is missing.
- Copies the scripts into `/usr/local/lib/proton-autosw/` and `/usr/local/bin/`.
- Copies the eight systemd unit files into `/etc/systemd/system/` and reloads.
- Creates `/etc/proton-autosw/`, `/var/lib/proton-autosw/`, and `/var/lib/proton-autosw/pool/`.
- Seeds `/etc/proton-autosw/config.env` from the template, **only if it doesn't already exist**. Existing configs are never overwritten.
- If you passed `--wg-conf`, seeds `/etc/wireguard/proton0.conf` from the template with your qbittorrent UID substituted in. Existing tunnel configs are never overwritten.

Omit `--wg-conf` if you already have a `/etc/wireguard/proton0.conf` you want to keep or if you want to write it from scratch.

---

## Step 2 — Get your Proton VPN WireGuard config

1. Log into [account.protonvpn.com](https://account.protonvpn.com).
2. Go to **Downloads → WireGuard configuration**.
3. Create a new device:
   - Choose any name you like.
   - Select a **US P2P server** (or whichever country you want proton-autosw to start with — you can change it later, and autosw will switch anyway).
   - Enable **NAT-PMP** (required for incoming peer connections).
   - Optionally enable **Moderate NAT off** and **VPN Accelerator**.
4. Click **Create** and download the `.conf` file.

You'll get something like:

```ini
[Interface]
# Key for device
PrivateKey = <your-private-key>
Address = 10.2.0.2/32
DNS = 10.2.0.1

[Peer]
# US-FREE#42
PublicKey = <peer-public-key>
AllowedIPs = 0.0.0.0/0
Endpoint = 198.51.100.42:51820
```

Copy **PrivateKey**, **PublicKey**, and **Endpoint** — you'll paste them into the wg config in the next step.

> **Don't use this .conf directly.** It'll route ALL your traffic through the tunnel, which is exactly what proton-autosw is designed to avoid. You want only the qbittorrent user going through.

---

## Step 3 — Edit `/etc/wireguard/proton0.conf`

If you passed `--wg-conf` to `install.sh`, the file already exists as a template with the qbittorrent UID filled in. Otherwise, copy it manually:

```bash
sudo cp config/proton0.conf.example /etc/wireguard/proton0.conf
sudo chmod 600 /etc/wireguard/proton0.conf
# Replace the UID placeholder
sudo sed -i "s/QBIT_UID/$(id -u qbittorrent)/g" /etc/wireguard/proton0.conf
```

Now edit it and paste in the three values from your Proton config:

```bash
sudo "${EDITOR:-nano}" /etc/wireguard/proton0.conf
```

Replace:
- `<YOUR_PROTON_PRIVATE_KEY>` with the `PrivateKey` from your Proton config
- `<YOUR_PROTON_PEER_PUBLIC_KEY>` with the `PublicKey` from the `[Peer]` section
- `<PROTON_ENDPOINT_IP>` with the IP portion of `Endpoint` (drop the `:51820`)

Save and exit.

---

## Step 4 — Edit `/etc/proton-autosw/config.env`

```bash
sudo "${EDITOR:-nano}" /etc/proton-autosw/config.env
```

At minimum, set:

```bash
QB_PASS="your-qbittorrent-webui-password"
```

Everything else has sensible defaults. See [configuration.md](configuration.md) for every knob.

---

## Step 5 — Bring up the tunnel

```bash
sudo systemctl enable --now wg-quick@proton0
```

Verify the tunnel is up:

```bash
sudo wg show proton0
# interface: proton0
#   public key: ...
#   ...
# peer: <the PublicKey you pasted in>
#   endpoint: <the Endpoint IP you pasted in>:51820
#   latest handshake: N seconds ago
#   transfer: X KiB received, Y KiB sent
```

Verify the kill switch is active:

```bash
sudo iptables -S OUTPUT | grep uid-owner
# -A OUTPUT -m owner --uid-owner 997 ... -d <endpoint> -p udp --dport 51820 -j ACCEPT
# -A OUTPUT -o proton0 -m owner --uid-owner 997 -j ACCEPT
# -A OUTPUT -o lo -m owner --uid-owner 997 -j ACCEPT
# -A OUTPUT -m owner --uid-owner 997 -j REJECT --reject-with icmp-port-unreachable
```

Verify that qBittorrent is seeing the VPN IP (not your home IP):

```bash
sudo -u qbittorrent curl -s https://api.ipify.org
# <a Proton NAT-pool IP — typically in the 185.x, 146.x, or 89.x ranges>

curl -s https://api.ipify.org
# <your real home IP — should be different>
```

If the two IPs are the same, the kill switch isn't working and you have a leak. Double-check the `uidrange` in proton0.conf matches the qbittorrent UID.

---

## Step 6 — Point qBittorrent's network interface at proton0

In the qBittorrent WebUI: **Options → Advanced → Network Interface** → select `proton0`.

This is a defense in depth. The kill switch alone is enough to prevent leaks, but telling qBit to bind to `proton0` makes sure it never even *tries* to use another interface, which means no wasted connection attempts and no log spam.

Save settings.

---

## Step 7 — Seed the server pool

proton-autosw needs a list of Proton servers to choose from. There are two ways to populate it:

### Option A: Proton API (automatic refresh every 6 hours)

Grab your session cookie from a logged-in browser at [account.protonvpn.com](https://account.protonvpn.com):

1. Open DevTools → Application → Cookies → `account.protonvpn.com`.
2. Find the cookies named `Session-Id`, `AUTH-<uid>`, and the header `x-pm-uid`.
3. Write them to a JSON file:

```bash
sudo tee /var/lib/proton-autosw/api-creds.json > /dev/null <<'EOF'
{
  "uid": "<value of x-pm-uid header>",
  "session_id": "<value of Session-Id cookie>",
  "auth_token": "<value of AUTH-<uid> cookie>",
  "app_version": "web-vpn-settings@5.0.2.0"
}
EOF
sudo chmod 600 /var/lib/proton-autosw/api-creds.json
```

Run the pool manager once to populate the pool:

```bash
sudo systemctl start proton-autosw-pool
journalctl -u proton-autosw-pool -n 20 --no-pager
```

You should see `Found N qualifying US/CA P2P servers` and `Pool updated from API`.

> **Session cookies expire.** Proton's session tokens are short-lived (typically a few weeks). When they expire, pool refreshes will start failing with `API error (code=401): Invalid access token`, and autosw will fall back to the cached pool. To refresh, re-grab the cookies and rewrite the file. A future version might use refresh tokens; for now it's a manual step.

### Option B: Manual seed (no API)

If you don't want to deal with session cookies, you can seed the pool manually. Each server is a JSON file in `/var/lib/proton-autosw/pool/` with this shape:

```json
{
  "name": "US-FREE#42",
  "pubkey": "<base64-pubkey-from-the-Proton-config-Peer-block>",
  "endpoint_ip": "<ip-portion-of-the-Endpoint-line>",
  "country": "US",
  "features": 4,
  "load": 0,
  "source": "manual"
}
```

(`features: 4` marks this as a P2P-capable server — the bit-2 mask that `pool-manager.sh` filters on. Keep it `4` for any server you add manually.)

Download a few WireGuard configs from the Proton dashboard (one per server you want in the pool), extract the pubkey and endpoint IP from each, and write them out as JSON files. Filename doesn't matter as long as it ends in `.json` — the ranker picks them all up.

`pool-manager.sh` will log a warning every 6 hours that the API is failing, but `health-ranker.sh` and `switch-monitor.sh` will still work against the manually-seeded pool.

---

## Step 8 — Enable the timers

```bash
sudo systemctl enable --now proton-autosw-pool.timer \
                           proton-autosw-health.timer \
                           proton-autosw-monitor.timer \
                           proton-natpmp.timer
```

The cascade:

- `proton-autosw-pool.timer` → every 6 hours, refresh the pool from the API (or fail gracefully).
- `proton-autosw-health.timer` → every 10 minutes, ping each pool server and score them into `rankings.json`.
- `proton-autosw-monitor.timer` → every 5 minutes, reconcile state + measure throughput + switch if needed.
- `proton-natpmp.timer` → every 45 seconds, renew the current NAT-PMP lease.

The monitor timer has a 120-second `OnActiveSec` delay so it doesn't fire before `wg-quick@proton0` is up and `rankings.json` exists. Health has a 60-second delay for the same reason.

---

## Step 9 — Verify everything is working

```bash
# Watch the autosw logs
journalctl -t proton-autosw -f

# In another terminal, force a monitor run
sudo systemctl start proton-autosw-monitor.service
```

On a healthy system you should see something like:

```
proton-autosw: qBit actively transferring 45.23 Mbps — VPN healthy, skipping speed test
```

or (if qBit is idle):

```
proton-autosw: Measuring current throughput on proton0 (qBit idle: 0.00 Mbps)...
proton-autosw: Current throughput: 52.10 Mbps (threshold: 10 Mbps)
proton-autosw: Throughput OK — no switch needed
```

If reconcile detects drift (shouldn't happen on a fresh install but might after a crash):

```
proton-autosw: WARN: reconcile: /etc/wireguard/proton0.conf [Peer] <old>...@<old-ip> != wg <new>...@<new-ip>, updating
```

---

## Uninstalling

```bash
sudo systemctl disable --now proton-autosw-pool.timer proton-autosw-health.timer proton-autosw-monitor.timer proton-natpmp.timer
sudo systemctl disable --now wg-quick@proton0
sudo rm /etc/systemd/system/proton-autosw-*.{service,timer} /etc/systemd/system/proton-natpmp.{service,timer}
sudo rm -rf /usr/local/lib/proton-autosw /usr/local/bin/proton-natpmp-renew.sh
sudo systemctl daemon-reload
# State and config preserved:
#   /etc/proton-autosw/     (config.env)
#   /etc/wireguard/proton0.conf
#   /var/lib/proton-autosw/ (state, pool, API creds)
# Delete those manually if you want a full wipe.
```

---

## Troubleshooting

If anything above didn't go as expected, start with [troubleshooting.md](troubleshooting.md).
