# Contributing to ExitLane

Thanks for helping! Issues and pull requests are welcome.

## Ground rules

- Target **Windows PowerShell 5.1** (no PowerShell 7-only syntax such as `??`, ternary `?:`, or `&&`).
- Keep the script dependency-free: only built-in Windows modules (`NetTCPIP`, `DnsClient`, `NetAdapter`, `NetRoute`, `CimCmdlets`).
- Never commit secrets, personal exit-node names, tailnet names, or logs. Use placeholders in `profiles/`.
- Every behavioural change should come with the real output you observed (before/after table), so reviewers can verify it.

## Development

```powershell
# syntax check
$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path .\src\ExitLane.ps1), [ref]$null, [ref]$errs)
if ($errs) { $errs | ForEach-Object Message } else { 'PARSE OK' }

# smoke tests (no admin needed)
powershell -ExecutionPolicy Bypass -File .\tests\smoke.ps1

# read-only live check
powershell -ExecutionPolicy Bypass -File .\src\ExitLane.ps1 status -NoPause
```

## Areas where help is especially wanted

- Process-based matching (ETW / WFP caller context) in addition to destination-based lanes.
- IPv6 support.
- A tray GUI showing kill-switch and probe state.
- Automatic refresh of pinned IPs from domestic DNS when CDN records rotate.
- Testing on other Windows versions, adapters (Ethernet, USB tethering, multiple physical NICs) and Tailscale releases.

## Pull request checklist

- [ ] `tests/smoke.ps1` passes
- [ ] `README.md` / `README.en.md` updated if options or profile fields changed
- [ ] No real tailnet / account identifiers added
- [ ] MIT-compatible content only
