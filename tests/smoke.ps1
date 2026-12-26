#Requires -Version 5.1
<#
  ExitLane smoke tests - dependency-free, read-only, no admin required.
  Usage:  powershell -ExecutionPolicy Bypass -File .\tests\smoke.ps1
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'src\ExitLane.ps1'
$profilePath = Join-Path $root 'profiles\deepseek-cn.json'
$passed = 0; $failed = 0

function Assert-True([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) { $script:passed++; Write-Host ("[PASS] {0}" -f $Name) -ForegroundColor Green }
    else { $script:failed++; Write-Host ("[FAIL] {0} {1}" -f $Name, $Detail) -ForegroundColor Red }
}

# 1. PowerShell syntax
$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$errs)
Assert-True 'ExitLane.ps1 parses' (-not $errs) (($errs | ForEach-Object Message) -join '; ')

# 2. Profile JSON + required fields
try { $cfg = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json; $jsonOk = $true } catch { $jsonOk = $false }
Assert-True 'profile is valid JSON' $jsonOk
if ($jsonOk) {
    Assert-True 'profile.name present' ([bool]$cfg.name)
    Assert-True 'profile.bypassCidrs non-empty' (@($cfg.bypassCidrs).Count -gt 0)
    Assert-True 'profile has a mustReach probe' (@($cfg.probes | Where-Object { $_.mustReach }).Count -gt 0)
    Assert-True 'hostsPin values are IPv4' (@($cfg.hostsPin.PSObject.Properties | ForEach-Object { $_.Value } | Where-Object { $_ -notmatch '^\d+\.\d+\.\d+\.\d+$' }).Count -eq 0)
    Assert-True 'bypassCidrs are valid CIDR' (@($cfg.bypassCidrs | Where-Object { $_ -notmatch '^\d+\.\d+\.\d+\.\d+/\d+$' }).Count -eq 0)
}

# 3. Version command
$ver = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath version 2>&1 | Out-String
Assert-True 'version command responds' ($ver -match 'ExitLane\s+\d+\.\d+\.\d+') $ver

# 4. Unknown command fails cleanly
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath frobnicate 2>&1 | Out-Null
Assert-True 'unknown command exits non-zero' ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE"

# 5. Status command runs (works whether or not Tailscale is installed)
$status = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath status -NoPause 2>&1 | Out-String
Assert-True 'status command runs' ($status -match 'ExitLane')
Assert-True 'status reports exit node line' ($status -match 'exit node\s*:' -or $status -match 'Tailscale CLI not found')

Write-Host ''
Write-Host ("Result: {0} passed, {1} failed" -f $passed, $failed)
if ($failed -gt 0) { exit 1 }
exit 0
