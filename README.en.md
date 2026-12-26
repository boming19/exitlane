<p align="center">
  <img src="assets/banner.svg" alt="ExitLane banner" width="100%">
</p>

<h1 align="center">ExitLane</h1>
<p align="center"><strong>Destination-based split tunneling for Tailscale exit nodes on Windows.</strong><br>
Keep chosen apps on your physical uplink while everything else goes through the exit node.</p>

<p align="center">
  <a href="README.md">中文</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#profile-reference">Profile</a> ·
  <a href="docs/HOW-IT-WORKS.md">How it works</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

---

## The problem

Turn on a Tailscale **exit node** on Windows and every packet is routed through it — including traffic to domestic APIs that were fast before. Adding a more specific route to the physical gateway looks like the fix, **but it is not enough**: while an exit node is active, Tailscale starts a hidden child process

```text
tailscaled.exe /firewall
```

that installs a WFP kill-switch dropping every non-tunnel outbound packet (`WSAEACCES 10013`). The routing table is right; the packets still never leave.

**ExitLane fixes all three layers at once:**

1. 🛣️ More-specific routes → bypass prefixes go to the physical gateway
2. 📌 Hosts pinning → bypass domains resolve to known-good IPs, not the exit node's DNS view
3. 🔓 Kill-switch unlock → ends the `/firewall` child process so direct packets can leave

Everything else keeps using the exit node.

```mermaid
flowchart LR
    App["App / Browser"] --> RT["Windows routing table<br/>longest prefix match"]
    RT -->|"bypass prefix"| NIC["Physical NIC<br/>Wi-Fi / Ethernet"]
    RT -->|"default 0.0.0.0/0"| TS["Tailscale tunnel<br/>100.100.100.100"]
    TS --> EXIT["Exit Node<br/>overseas egress"]
    FW["tailscaled /firewall<br/>WFP kill-switch"] -. "blocks direct" .-> NIC
    EL["ExitLane"] -->|"1 routes"| RT
    EL -->|"2 hosts pins"| App
    EL -->|"3 stop child"| FW
```

---

## Quick start

**Requirements:** Windows 10/11 · Windows PowerShell 5.1+ · Tailscale signed in with an exit node available · a profile tuned for your network.

```powershell
git clone https://github.com/boming19/exitlane.git
cd exitlane

# read-only overview (no admin)
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 status

# turn the exit node on + split traffic (UAC prompt appears; click Yes)
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 on -ExitNode your-exit-node

# turn the exit node off (pure direct link)
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 off

# full cleanup: routes, hosts pins, exit node, Tailscale DNS
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 undo
```

Sample output from a real Windows 11 + Wi-Fi 6E + Tailscale 1.106.4 run:

```text
[INFO] ExitLane 1.0.0 on - profile 'deepseek-cn'
[INFO] uplink: WLAN ifIndex=8 gw=10.69.0.1
[INFO] route + 61.170.0.0/16 persistent
[INFO] tailscale prefs: accept-dns=true exit-node-allow-lan-access=true
[INFO] hosts: wrote pin block 'deepseek-cn' (2 domains)
[INFO] exit node requested: your-exit-node
[INFO] exit node active: True
[INFO] unlock: physical link usable
[INFO] probe DeepSeek API (chat)          HTTP 401  255 ms
[INFO] probe Google (via tunnel)          HTTP 200  1098 ms
[OK]   ExitLane: enabled and verified.
```

**Safety rollback:** if a `mustReach` probe fails after enabling the exit node, ExitLane switches the exit node off automatically — you never end up locked offline.

---

## Commands

| Command | Admin | What it does |
|---|---|---|
| `status` | no | Exit node state, kill-switch process, physical link health, active bypass routes, hosts pins, live probes |
| `on` | yes (auto UAC) | Install routes + hosts pins → set Tailscale prefs → request exit node → unlock kill-switch → probe and verify; auto-rollback on failure |
| `off` | no | Turn the exit node off; keep routes/pins for a faster next `on` |
| `undo` | yes | Remove routes, hosts pins, turn exit node off, restore `accept-dns=true` |
| `version` / `help` | no | Version / detailed help |

Common options: `-Profile <path>` (default `profiles/deepseek-cn.json`), `-ExitNode <name>` (overrides the profile), `-TimeoutSec <n>`, `-NoPause`. Logs go to `%LOCALAPPDATA%\ExitLane\exitlane.log`.

---

## Profile reference

```jsonc
{
  "name": "deepseek-cn",                 // unique; used for hosts block markers and logs
  "exitNode": "",                        // optional; can also be passed as -ExitNode
  "bypassCidrs": ["61.170.0.0/16", "..."],   // routed to the physical gateway
  "hostsPin": {                          // domain -> IPv4 list pinned in the hosts file
    "api.deepseek.com": ["61.170.82.99", "183.131.191.171"]
  },
  "resolveDomains": ["chat.deepseek.com"],   // resolved at runtime; only IPs inside bypassCidrs are accepted
  "tailscale": { "acceptDns": true, "exitNodeAllowLanAccess": true },
  "probes": [
    { "label": "DeepSeek API", "url": "https://api.deepseek.com/", "mustReach": true, "timeoutSec": 8 }
  ]
}
```

See [`profiles/deepseek-cn.json`](profiles/deepseek-cn.json) for the complete worked example. IPs are snapshots — refresh them with a domestic DNS resolver if a mandatory probe turns red.

---

## How it works (short version)

| Layer | Tailscale with exit node on | ExitLane |
|---|---|---|
| Routes | adds `0.0.0.0/0` → `100.100.100.100` | adds more specific `/16`, `/32` routes → physical gateway; longest prefix wins |
| DNS | takes over DNS via `100.100.100.100`, resolved through the exit node | keeps `accept-dns=true` so foreign sites resolve correctly; pins bypass domains in `hosts`, which wins over DNS |
| Egress filter | runs `tailscaled.exe /firewall`; WFP drops non-tunnel outbound (`WSAEACCES`) | stops that child process; physical link becomes usable immediately |
| Reconnect | kill-switch respawns after reconnect/reboot | rerun `on`; `status` reports `kill-switch: ACTIVE` |

Deep dive with measurements: [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).

---

## Limitations

- IPv4 only.
- Destination-based, not true per-process: traffic to bypassed prefixes leaves via the physical NIC, everything else via the exit node.
- Removing the kill-switch drops leak protection while the tunnel is down — that is the inherent trade-off of split tunneling.
- Kill-switch internals verified on Tailscale for Windows 1.106.x; upstream changes may require updates.
- Windows 10/11 only.

## License

[MIT](LICENSE) © 2026 ExitLane contributors. Not affiliated with Tailscale Inc.
