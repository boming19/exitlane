# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [1.0.0] - 2026-12-26

### Added
- `ExitLane.ps1` CLI for Windows PowerShell 5.1+: `on`, `off`, `status`, `undo`.
- Profile-driven bypass list (`profiles/deepseek-cn.json` ships as a worked example).
- Automatic physical uplink detection (ignores Tailscale and fake TUN gateways).
- Active + persistent bypass routes via the physical gateway.
- Scoped `hosts` pin blocks with profile markers; clean removal on `undo`.
- Kill-switch unlock: ends the `tailscaled.exe /firewall` child process that blocks direct traffic while an exit node is active.
- Mandatory-probe safety rollback: if the pinned chat endpoint is unreachable, the exit node is switched off automatically.
- `status` command with live probes and kill-switch / route / hosts diagnostics.

[1.0.0]: https://github.com/boming19/exitlane/releases/tag/v1.0.0
