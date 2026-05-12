# The kill switch, in depth

This document explains the exact mechanism proton-autosw uses to force one specific system user's traffic through the VPN tunnel while letting every other user on the machine use the normal internet, and why it's built the way it is. If you're trying to understand what the `PostUp` lines in `proton0.conf.example` are actually doing — or you hit an unexpected behavior and want to know whether it's a bug or "working as designed" — read this.

[`architecture.md`](architecture.md) covers the *system* design (reconcile loop, hot-swap ordering, state sources). This doc covers the *networking* design — the specific Linux features that make the kill switch work.

---

## The goal

> One system user (`qbittorrent`, UID 997) must send and receive *all* its traffic through a WireGuard tunnel to Proton VPN. If the tunnel is down, that user gets zero network access. Every other user on the machine — root, your login user, every other systemd service — is unaffected and uses the normal default route.

"Unaffected" is load-bearing. It rules out:

- Turning WireGuard into the system's default route and using `fwmark` or iptables to bypass it for non-VPN traffic. That's the standard wg-quick pattern, and it means *everything* is locked to the tunnel unless you carve out exceptions. Fragile and backwards from what we want.
- Running a blanket system-wide kill switch. Same problem.
- Using Proton's official Linux client, which is an all-or-nothing kill switch.

What we actually want is **the opposite** of the usual setup: the VPN is the exception, the clear-internet is the default, and one specific UID is the thing we're diverting.

---

## The two mechanisms

Two Linux features combine to make this work:

1. **UID-based policy routing** via `ip rule ... uidrange`. This is how we get qBit's packets into the tunnel's routing table in the first place.
2. **UID-based packet filtering** via `iptables -m owner --uid-owner`. This is how we enforce "if the tunnel is broken, qBit's traffic is dropped rather than falling through to the default route".

Neither alone is enough. Policy routing without the iptables filter would mean that when `proton0` goes down, the packet falls back to the main routing table and leaks through the default interface. iptables filtering without policy routing would mean the packet is never sent through `proton0` in the first place — it would just be dropped. You need both.

### Step 1: UID-based policy routing

WireGuard's `wg-quick` normally installs a default route in the main routing table. We don't want that — a default route in the main table means every process on the system sees `proton0` as its outbound interface, which is the opposite of what we're after. So the config sets:

```ini
[Interface]
Table = off
```

`Table = off` tells wg-quick to create the interface but NOT install any routes. We then install our own route in a private routing table (pick any unused number; we use `51821`):

```ini
PostUp = ip route add default dev proton0 table 51821
```

And wire up a rule that sends UID 997's packets through that private table:

```ini
PostUp = ip rule add uidrange 997-997 lookup 51821 priority 32764
```

Now when the qbittorrent user makes any outbound socket, the Linux kernel does this:

1. Application (qBit) opens a socket and sends a packet.
2. Kernel's route lookup sees the packet is from UID 997.
3. `ip rule` says "UID 997 → consult table 51821 first".
4. Table 51821 has one rule: `default dev proton0`.
5. Packet is queued on `proton0`.
6. WireGuard kernel module encrypts it and emits an outer UDP packet to the Proton server.

For any other UID, step 3 doesn't match, so the kernel falls through to the main table and uses the normal default route.

The `uidrange` match is the critical thing. It's a fairly young feature (kernel 4.10+) and it's what makes this approach work cleanly without needing `fwmark` hacks, cgroups, or network namespaces.

### Step 2: iptables kill switch

Policy routing handles "send qBit's traffic through the tunnel". iptables handles "drop qBit's traffic if the tunnel is broken".

The kill switch is a sequence of ACCEPT rules for the paths qBit is allowed to use, followed by a REJECT for everything else — all gated on `--uid-owner`:

```bash
# Allow qBit → encrypted outer UDP → Proton peer endpoint
iptables -A OUTPUT -m owner --uid-owner qbittorrent \
    -d <proton-endpoint-ip> -p udp --dport 51820 -j ACCEPT

# Allow qBit's decrypted inner packets to leave via proton0
iptables -A OUTPUT -m owner --uid-owner qbittorrent -o proton0 -j ACCEPT

# Allow qBit to talk to itself (loopback)
iptables -A OUTPUT -m owner --uid-owner qbittorrent -o lo -j ACCEPT

# Drop everything else from qBit's UID
iptables -A OUTPUT -m owner --uid-owner qbittorrent \
    -j REJECT --reject-with icmp-port-unreachable
```

The same pattern needs to be applied to `ip6tables` for IPv6, because a dual-stack torrent client will happily leak v6 traffic past a v4-only kill switch. In practice this means at minimum:

```bash
# Allow qBit to talk to itself on IPv6 loopback (otherwise the WebUI hangs
# for any local client that connects via [::1] first — e.g. anything that
# resolves `localhost` to ::1 before 127.0.0.1)
ip6tables -A OUTPUT -m owner --uid-owner qbittorrent -o lo -j ACCEPT

# Drop everything else from qBit's UID on IPv6
ip6tables -A OUTPUT -m owner --uid-owner qbittorrent \
    -j REJECT --reject-with icmp6-port-unreachable
```

The IPv6 lo-accept is not optional. qBit's WebUI socket is dual-stack, so without that rule its SYN-ACK on `[::1]` gets killed by the REJECT, and any client that picks IPv6 first hangs until its HTTP timeout — which is silent and hard to spot. The v4 chain does *not* cover this, because that rule's `OUTPUT` match is IPv4-only.

Order matters. These are appended (`-A`) to the OUTPUT chain in the shown sequence, so the first matching rule wins: a UDP-to-proton-endpoint packet hits rule 1, an encrypted inner packet on proton0 hits rule 2, a lo packet hits rule 3, and everything else from UID 997 hits rule 4 (REJECT). The reconcile function in `common.sh` preserves this ordering when it heals drift.

---

## The subtlety that broke a two-week outage on my box

Here's the gotcha that matters: **when WireGuard encrypts a packet and sends the outer UDP datagram, that outer datagram *inherits the originating socket's UID owner*** for iptables OUTPUT chain purposes.

Concretely: qBit (UID 997) sends an inner packet to `1.2.3.4`. The kernel routes it to `proton0`. WireGuard encrypts it and creates a new outer packet destined for the Proton server's public IP (`<endpoint>:51820`). That outer packet — the UDP datagram carrying the encrypted payload — is emitted by the WireGuard kernel module, but it's still tagged as UID 997 by the netfilter stack.

Which means: if your kill switch only allows `-o proton0` traffic for UID 997 but doesn't also explicitly allow UDP to `<endpoint>:51820`, the outer packet gets REJECTed by your own REJECT rule. The tunnel looks "up" to `wg show` (handshake succeeds because the initial handshake is special), but every actual payload packet is dropped at the edge.

The fix is rule 1 above: an explicit ACCEPT for UDP to the current Proton endpoint IP on port 51820. But this is **tightly coupled to which Proton server you're currently using**. When autosw swaps servers, that IP changes, and the ACCEPT rule has to swap too. That's the core reason `hot-swap.sh` has to touch iptables, and the reason `reconcile_killswitch` has to verify the iptables rule matches the live `wg show` endpoint.

**This is what caused my silent two-week outage.** A `wg-quick@proton0` restart (from a power event) read `/etc/wireguard/proton0.conf` and came back on a different peer than `/var/lib/proton-autosw/current.json` said it should be on. PostUp consulted `current.json` for the iptables rule, so iptables allowed the "old" IP while wg was actually talking to the "new" IP. Every outer UDP packet from UID 997 got rejected. qBit sat at 0 B/s for 15 days. Nothing was broken at the kernel level — the rules and routes were all well-formed, they just referred to different servers.

**See [`architecture.md`](architecture.md#four-state-sources-one-source-of-truth) for how reconcile_killswitch prevents this from recurring.**

---

## Why not network namespaces?

A network namespace approach would make the kill switch structurally impossible to misconfigure in this way — qBit literally has no network interface other than the one you put in its namespace. Leaks are impossible by construction, not by rule-enforcement.

The tradeoff is that moving qBit into a namespace breaks co-location with everything else on the host. Your WebUI is now only reachable from inside the namespace; Sonarr/Radarr/Jellystat/Cleanuparr/qbit-manage all need a socat bridge or similar to reach it; the systemd journal for qBit is inside the namespace too. Most users either accept the bridge cost (and get the namespace's strong isolation) or use a container like [gluetun](https://github.com/qdm12/gluetun) that bundles the same pattern plus a VPN client.

proton-autosw is the "I want qBit directly on the host, sharing filesystem and localhost with the rest of my stack" answer. The iptables kill switch is the cost of that choice. We now have enough reconciliation machinery to make it robust, but the namespace approach is a cleaner answer for anyone starting fresh without existing host-integrated services.

See the `README.md` section "**When to use something else**" for the full comparison. In short:

- **Network namespace + wg-quick inside it:** cleaner kill switch, you build the WebUI bridge yourself.
- **gluetun in Docker:** cleaner kill switch, upstream handles everything, requires Docker.
- **proton-autosw (this project):** lives directly on the host, integrates cleanly with non-containerized neighbors, requires you to trust the reconcile/heal machinery we built.

---

## Why not cgroup-based routing?

`cgroup` matches (`iptables -m cgroup --path ...`) are another way to tag traffic by "which systemd service did this packet come from". It works, and on a systemd-per-service box it's arguably cleaner than UID tracking because each service has its own slice.

We don't use it for one reason: `-m cgroup` only works for *egress* filtering in the OUTPUT chain. It can't populate a routing decision — that happens earlier in the packet flow, before the cgroup match fires. So cgroup-based packet filtering would work for the *kill switch* half, but not for the *policy routing* half. You'd still need `uidrange` (or `fwmark`) to get the packets on the tunnel in the first place, and at that point you might as well use `--uid-owner` for both halves and avoid the duplication.

If systemd slices ever grow a "which cgroup does this packet belong to" hook on the routing side of netfilter, the split could be revisited.

---

## Why `uidrange N-N` instead of `uid N`?

`ip rule` has both `uid` and `uidrange` match. `uid N` is a shorthand for `uidrange N-N`. Functionally identical. The scripts and config use `uidrange` consistently because:

1. It's the same token used in the kernel `ip rule` machinery internally.
2. It leaves a door open for matching a group of UIDs if you ever want to run multiple torrent clients as different users under the same kill switch.
3. Some older `iproute2` releases had edge-case bugs around the `uid` shorthand that `uidrange` avoided.

None of those are a hard blocker today. If you see `uid N` elsewhere in the wild, it's the same thing.

---

## Operational rules of thumb

If you're troubleshooting a kill-switch issue, these are the invariants to check in order:

1. **Does `ip rule show` contain `uidrange <QBIT_UID>-<QBIT_UID> lookup 51821`?** If not, wg-quick's PostUp didn't run — tunnel didn't come up or is in a weird state.
2. **Does `ip route show table 51821` contain a `default dev proton0` line?** If not, same problem.
3. **Does `wg show proton0` have a recent `latest handshake`?** If not, the tunnel isn't establishing — unrelated to the kill switch.
4. **Do the iptables ACCEPT rules match the live wg peer endpoint?** `sudo iptables -S OUTPUT | grep 'uid-owner 997.*dport 51820'` should show an ACCEPT rule for the same IP that `wg show proton0 endpoints` reports. If they disagree, you have drift — force a reconcile with `sudo systemctl start proton-autosw-monitor.service` and watch for `[WARN] reconcile:` lines in the journal.
5. **Does `sudo -u qbittorrent curl -s https://api.ipify.org` return a Proton-owned IP (not your real one)?** If it returns your real IP, policy routing isn't active for that UID. If it hangs, the kill switch is REJECTing the outbound traffic (usually rule 4 catching what should be allowed by rule 1 or 2).

See [`troubleshooting.md`](troubleshooting.md) for the full diagnostic decision tree.
