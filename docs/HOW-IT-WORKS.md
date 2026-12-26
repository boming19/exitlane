# How ExitLane works

This document records what was measured on a real Windows 11 machine with Tailscale 1.106.4 / 1.106.6, why naive routing-only solutions fail, and exactly what ExitLane changes.

## 1. What an exit node does on Windows

With an exit node selected, Tailscale sets:

- Default IPv4 route `0.0.0.0/0` via `100.100.100.100` on the Tailscale tunnel interface.
- DNS handled through `100.100.100.100` (MagicDNS + exit-node DNS), unless `accept-dns=false`.
- A WFP kill-switch implemented by a child process with command line `tailscaled.exe /firewall`.

The kill-switch allows only:

- traffic through the tunnel interface,
- loopback,
- local LAN (only when `exit-node-allow-lan-access=true`),
- outbound DNS on port 53.

Everything else — including packets that routing sends to the physical adapter — is dropped at the WFP `ALE_AUTH_CONNECT` layer.

### Observed symptom of route-only split tunneling

After adding `61.170.0.0/16 → 10.69.0.1 (WLAN)`:

| Check | Result |
|---|---|
| `Find-NetRoute 61.170.82.99` | chooses `WLAN` / `10.69.0.1` — the route is correct |
| `curl --resolve api.deepseek.com:443:61.170.82.99` | fails in 0.5 ms — cannot connect |
| `Resolve-DnsName api.deepseek.com -Server 223.5.5.5` | returned an overseas CDN edge (`3.173.x`) — wrong path for direct access |
| After stopping `tailscaled.exe /firewall` | direct HTTPS to the pinned domestic IP succeeds in ~240 ms |

This is why `ExitLane` does three things instead of one.

## 2. The three layers

### 2.1 Routing

For every prefix in `bypassCidrs`, every pinned hosts IP `/32`, and every `resolveDomains` result that falls inside a bypass CIDR, ExitLane adds:

```powershell
New-NetRoute -DestinationPrefix <prefix> -InterfaceIndex <physical> -NextHop <gateway> -RouteMetric 1 -PolicyStore ActiveStore
route.exe -p add <network> mask <mask> <gateway> metric 1   # persistent
```

The physical uplink is auto-detected: the default route with the lowest `RouteMetric + InterfaceMetric` whose interface is not `Tailscale` and whose next hop is not a fake TUN gateway (`198.18.0.0/15`).

Windows picks the longest matching prefix, so `/16` and `/32` routes beat Tailscale's `/0`.

### 2.2 Hosts pinning

While the exit node is active, DNS is answered through the exit node. Domestic domains may then resolve to overseas CDN edges whose IPs are not in any bypass CIDR — the request silently goes through the tunnel again.

ExitLane therefore writes a clearly delimited block into `%WINDIR%\System32\drivers\etc\hosts`:

```text
# >>> exitlane:deepseek-cn >>>
61.170.82.99 api.deepseek.com
183.131.191.171 api.deepseek.com
61.170.82.99 www.deepseek.com
# <<< exitlane:deepseek-cn <<<
```

Windows resolves names from `hosts` before DNS, so these domains deterministically go to the pinned IPs and therefore hit the bypass routes. Other domains (Google, foreign sites) keep using Tailscale's DNS, which is what makes them work through the exit node.

`undo` removes the block by its markers.

### 2.3 Kill-switch unlock

`Get-CimInstance Win32_Process -Filter "Name='tailscaled.exe'" | Where-Object CommandLine -match '/firewall'`

ExitLane stops that child process (`Stop-Process -Force`), then verifies the physical path by binding a TCP socket to the uplink's own IP and connecting to `223.5.5.5:443`:

```powershell
$sock = [Net.Sockets.TcpClient]::new([Net.IPEndPoint]::new([Net.IPAddress]::Parse($uplinkIp), 0))
$task = $sock.ConnectAsync('223.5.5.5', 443)
```

If the bound connect succeeds, the WFP filter is gone and direct packets can leave. The unlock is retried up to three times, stopping any respawned child in between.

Tailscale's tunnel itself is unaffected; the exit node keeps working for everything else.

## 3. Verification & safety rollback

`on` runs HTTP `HEAD` probes from the profile. A probe is considered reachable when the status code is in `200–499` (for example, `api.deepseek.com` answers `401` without an API key — that still proves TLS + routing work).

If any probe with `"mustReach": true` fails while the exit node is active, ExitLane executes `tailscale set --exit-node=` and logs:

```text
mandatory probe failed (DeepSeek API (chat)); reverting exit node OFF for safety
exit node turned off; direct connectivity restored.
```

## 4. What ExitLane does NOT do

- It does not patch, replace or re-sign any Tailscale binary.
- It does not intercept or inspect traffic.
- It does not use a TUN driver or a user-space proxy.
- It is not a general-purpose censorship-circumvention VPN; the exit node is whatever you configured in Tailscale.
- It is not a per-process firewall. Routing is destination-based.

## 5. References & prior art

- Tailscale docs — Exit nodes: <https://tailscale.com/docs/features/exit-nodes>
- `tailnetsplit` — community project documenting the Windows kill-switch and selective routes: <https://github.com/309230287-prog/tailnetsplit>
- `tail-split` — tray app for exit-node exclusions: <https://github.com/mohammadraufzahed/tail-split>
- Tailscale issue #20588 — feature request for selective routes exclusion: <https://github.com/tailscale/tailscale/issues/20588>

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `status` shows `kill-switch: ACTIVE` and probes fail | Exit node reconnected or machine rebooted; `/firewall` child respawned | rerun `on` |
| mandatory probe fails with `HTTP 000`/timeout | pinned IP changed or unreachable | resolve the domain with a domestic DNS server and update `hostsPin`/`bypassCidrs` |
| Foreign sites stop working | `accept-dns=false` in Tailscale prefs | `ExitLane.ps1 on` resets it from the profile (`acceptDns: true`) |
| `No physical default gateway found` | Wi-Fi disconnected or only a TUN adapter exists | connect the physical uplink |
| Direct path works but chat still slow | pinned IP points to a distant edge | pick a closer IP, or add the CIDR to `bypassCidrs` |
| Need pure direct connection | — | `ExitLane.ps1 off`, or `undo` to remove all changes |
