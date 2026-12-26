<#
.SYNOPSIS
  ExitLane - destination-based split tunneling for Tailscale exit nodes on Windows.

.DESCRIPTION
  When a Tailscale exit node is active on Windows, Tailscale installs a
  kill-switch (a child process `tailscaled.exe /firewall`) that blocks every
  outbound packet which does not travel through the tunnel. Adding routes
  alone therefore fails with WSAEACCES.

  ExitLane combines three pieces so selected destinations can keep using the
  physical uplink while everything else still uses the exit node:

    1. More-specific routes for the bypass prefixes -> physical gateway
    2. Hosts-file pinning for bypass domains -> domestic/known-good IPs
    3. Ending the kill-switch child process so the direct packets may leave

  Commands:
    on      Enable the exit node (optional), install bypass routes + pins, unlock kill-switch, verify.
    off     Disable the Tailscale exit node (routes/hosts may stay; direct stays fast).
    status  Read-only overview: exit node, kill-switch, uplink, pins, live probes.
    undo    Remove every route, hosts pin and turn the exit node off.

.EXAMPLE
  .\ExitLane.ps1 status
  .\ExitLane.ps1 on -ExitNode my-exit-node
  .\ExitLane.ps1 on -Profile ..\profiles\deepseek-cn.json -ExitNode my-exit-node
  .\ExitLane.ps1 off
  .\ExitLane.ps1 undo

.NOTES
  Project: https://github.com/boming19/exitlane
  License: MIT
  Tested with Windows PowerShell 5.1 and Tailscale 1.106.x on Windows 11.
#>
param(
    [Parameter(Position = 0)]
    [string]$Command = 'status',
    [string]$Profile = '',
    [string]$ExitNode = '',
    [int]$TimeoutSec = 10,
    [switch]$NoPause,
    [string]$LogFile = ''
)

$ErrorActionPreference = 'Continue'
$script:Version = '1.0.0'
$script:Root = Split-Path -Parent $PSCommandPath
$script:Root = Split-Path -Parent $script:Root
$script:ProfilePath = if ($Profile) { $Profile } else { Join-Path $script:Root 'profiles\deepseek-cn.json' }
if (Test-Path -LiteralPath $script:ProfilePath) { $script:ProfilePath = (Resolve-Path -LiteralPath $script:ProfilePath).Path }
if (-not $LogFile) {
    $logDir = Join-Path $env:LOCALAPPDATA 'ExitLane'
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    $LogFile = Join-Path $logDir 'exitlane.log'
}
$script:LogFile = $LogFile
$script:TsExe = 'C:\Program Files\Tailscale\tailscale.exe'
$Command = $Command.ToLowerInvariant()

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    Write-Host $line
    try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 } catch {}
}

function Test-Admin {
    $p = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Elevated {
    $shellExe = (Get-Process -Id $PID).Path
    $parts = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath),
        '-Command', $Command, '-Profile', ('"{0}"' -f $script:ProfilePath), '-NoPause',
        '-LogFile', ('"{0}"' -f $script:LogFile), '-TimeoutSec', $TimeoutSec
    )
    if ($ExitNode) { $parts += @('-ExitNode', ('"{0}"' -f $ExitNode)) }
    try {
        Start-Process -FilePath $shellExe -Verb RunAs -ArgumentList ($parts -join ' ') -Wait -ErrorAction Stop
    } catch {
        Write-Log "Elevation was cancelled or failed: $($_.Exception.Message)" 'ERROR'
        exit 1
    }
    if (Test-Path -LiteralPath $script:LogFile) {
        Get-Content -LiteralPath $script:LogFile -Encoding UTF8 | Select-Object -Last 50 | Write-Host
    }
    exit 0
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
function Read-Config {
    if (-not (Test-Path -LiteralPath $script:ProfilePath)) {
        throw "Profile not found: $($script:ProfilePath)"
    }
    $cfg = Get-Content -LiteralPath $script:ProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($field in 'name', 'bypassCidrs') {
        if ($null -eq $cfg.$field) { throw "Profile is missing required field: $field" }
    }
    return $cfg
}

function Get-HostsPinMap($cfg) {
    $map = [ordered]@{}
    if ($cfg.hostsPin) {
        foreach ($prop in $cfg.hostsPin.PSObject.Properties) {
            $records = @($prop.Value)
            if ($records.Count -gt 0) { $map[$prop.Name] = $records }
        }
    }
    return $map
}

function Get-Mask([int]$Length) {
    if ($Length -eq 0) { return '0.0.0.0' }
    $hostBits = 32 - $Length
    $mask = [uint32]([uint64]4294967295 - (([uint64]1 -shl $hostBits) - 1))
    $bytes = [BitConverter]::GetBytes($mask)
    [Array]::Reverse($bytes)
    return ([Net.IPAddress]::new([byte[]]$bytes)).IPAddressToString
}

# ---------------------------------------------------------------------------
# Environment discovery
# ---------------------------------------------------------------------------
function Get-Uplink {
    $candidates = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' -and $_.InterfaceAlias -ne 'Tailscale' -and $_.NextHop -notmatch '^198\.1[89]\.' }
    $best = $candidates | Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } | Select-Object -First 1
    if (-not $best) { throw 'No physical default gateway found. Is Wi-Fi/Ethernet connected?' }
    $ip = (Get-NetIPAddress -InterfaceIndex $best.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notmatch '^169\.254\.' } | Select-Object -First 1).IPAddress
    return [pscustomobject]@{ Gateway = $best.NextHop; IfIndex = $best.ifIndex; Alias = $best.InterfaceAlias; SourceIP = $ip }
}

function Get-TailscaleExitActive {
    try {
        $raw = (& $script:TsExe debug prefs 2>$null) -join "`n"
        return [bool]($raw -match '"ExitNodeID":\s*"[^"]+"')
    } catch { return $false }
}

function Get-FirewallChildren {
    Get-CimInstance Win32_Process -Filter "Name='tailscaled.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '/firewall' }
}

function Test-PhysicalLink($Uplink) {
    if (-not $Uplink -or -not $Uplink.SourceIP) { return $false }
    $sock = $null
    try {
        $sock = [Net.Sockets.TcpClient]::new([Net.IPEndPoint]::new([Net.IPAddress]::Parse($Uplink.SourceIP), 0))
        $task = $sock.ConnectAsync('223.5.5.5', 443)
        if ($task.Wait(3500) -and $sock.Connected) { return $true }
    } catch {} finally { if ($sock) { $sock.Dispose() } }
    return $false
}

# ---------------------------------------------------------------------------
# Hosts pin management
# ---------------------------------------------------------------------------
function Update-HostsPins($cfg, $Pins, [switch]$Remove) {
    $hostsPath = "$env:WINDIR\System32\drivers\etc\hosts"
    $begin = '# >>> exitlane:{0} >>>' -f $cfg.name
    $end = '# <<< exitlane:{0} <<<' -f $cfg.name
    $lines = New-Object System.Collections.Generic.List[string]
    $inBlock = $false
    foreach ($line in (Get-Content -LiteralPath $hostsPath -ErrorAction SilentlyContinue)) {
        if ($line.Trim() -eq $begin) { $inBlock = $true; continue }
        if ($inBlock) { if ($line.Trim() -eq $end) { $inBlock = $false }; continue }
        # migrate legacy pins written by the early prototype (vpn-chat-fix)
        if ($line -match 'deepseek-direct|api\.deepseek\.com|www\.deepseek\.com') { continue }
        $lines.Add($line)
    }
    if (-not $Remove -and $Pins.Count -gt 0) {
        $lines.Add('')
        $lines.Add($begin)
        foreach ($hostName in $Pins.Keys) {
            foreach ($ip in $Pins[$hostName]) { $lines.Add(('{0} {1}' -f $ip, $hostName)) }
        }
        $lines.Add($end)
    }
    [IO.File]::WriteAllLines($hostsPath, $lines, (New-Object System.Text.AsciiEncoding))
    Write-Log ("hosts: {0} pin block '{1}' ({2} domains)" -f $(if ($Remove) { 'removed' } else { 'wrote' }), $cfg.name, $Pins.Count)
}

# ---------------------------------------------------------------------------
# Route management
# ---------------------------------------------------------------------------
function Convert-IPToUInt32([string]$IP) {
    $b = [Net.IPAddress]::Parse($IP).GetAddressBytes(); [Array]::Reverse($b); return [BitConverter]::ToUInt32($b, 0)
}
function Test-IPInCidr([string]$IP, [string]$Cidr) {
    $parts = $Cidr.Split('/'); $bits = [int]$parts[1]
    if ($bits -eq 0) { return $true }
    $mask = [uint32]([uint64]4294967295 - (([uint64]1 -shl (32 - $bits)) - 1))
    return ((Convert-IPToUInt32 $IP) -band $mask) -eq ((Convert-IPToUInt32 $parts[0]) -band $mask)
}
function Get-BypassPrefixes($cfg, $Pins) {
    $set = New-Object System.Collections.Generic.List[string]
    function Add-Prefix([string]$p) { if ($p -and -not $set.Contains($p)) { $set.Add($p) } }
    foreach ($c in @($cfg.bypassCidrs)) { Add-Prefix $c }
    foreach ($hostName in $Pins.Keys) { foreach ($ip in $Pins[$hostName]) { Add-Prefix ('{0}/32' -f $ip) } }
    if ($cfg.resolveDomains) {
        foreach ($d in @($cfg.resolveDomains)) {
            try {
                $ans = Resolve-DnsName -Name $d -Type A -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' -and $_.IPAddress -match '^\d+\.\d+\.\d+\.\d+$' }
                foreach ($a in $ans) {
                    # Only trust resolved IPs that fall inside an explicitly bypassed CIDR.
                    # CDN names may geo-resolve to an overseas edge that is slower than the tunnel.
                    foreach ($c in @($cfg.bypassCidrs)) {
                        if (Test-IPInCidr $a.IPAddress $c) { Add-Prefix ('{0}/32' -f $a.IPAddress); break }
                    }
                }
            } catch {}
        }
    }
    return $set
}

function Install-Route([string]$Prefix, $Uplink) {
    $parts = $Prefix.Split('/')
    $len = [int]$parts[1]
    $mask = Get-Mask $len
    $existing = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix $Prefix -ErrorAction SilentlyContinue |
        Where-Object { $_.ifIndex -eq $Uplink.IfIndex -and $_.NextHop -eq $Uplink.Gateway }
    if (-not $existing) {
        try {
            New-NetRoute -DestinationPrefix $Prefix -InterfaceIndex $Uplink.IfIndex -NextHop $Uplink.Gateway -RouteMetric 1 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
            Write-Log "route + $Prefix -> $($Uplink.Gateway) (active)"
        } catch { Write-Log "route ! $Prefix active failed: $($_.Exception.Message)" 'WARN' }
    }
    $null = & route.exe -p add $parts[0] mask $mask $Uplink.Gateway metric 1 2>&1
    if ($LASTEXITCODE -eq 0) { Write-Log "route + $Prefix persistent" } else { Write-Log "route ~ $Prefix already persistent or unsupported" 'WARN' }
}

function Uninstall-Route([string]$Prefix, $Uplink) {
    Remove-NetRoute -DestinationPrefix $Prefix -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
    $parts = $Prefix.Split('/')
    $mask = Get-Mask ([int]$parts[1])
    $null = & route.exe delete $parts[0] mask $mask 2>$null
    if ($Uplink) {
        Remove-NetRoute -DestinationPrefix $Prefix -InterfaceIndex $Uplink.IfIndex -NextHop $Uplink.Gateway -PolicyStore PersistentStore -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
    }
    Write-Log "route - $Prefix"
}

# ---------------------------------------------------------------------------
# Probes
# ---------------------------------------------------------------------------
function Invoke-Probes($cfg, [int]$Timeout) {
    $results = @()
    $handler = [Net.Http.HttpClientHandler]::new(); $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $true
    $http = [Net.Http.HttpClient]::new($handler)
    $http.Timeout = [TimeSpan]::FromSeconds($Timeout)
    foreach ($probe in @($cfg.probes)) {
        if (-not $probe -or -not $probe.url) { continue }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $entry = [pscustomobject]@{ Label = $probe.label; Url = $probe.url; Ok = $false; Status = $null; Ms = $null; MustReach = [bool]$probe.mustReach; Error = '' }
        try {
            $resp = $http.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Head, $probe.url)).GetAwaiter().GetResult()
            $sw.Stop(); $code = [int]$resp.StatusCode
            $entry.Status = $code; $entry.Ms = $sw.ElapsedMilliseconds
            $entry.Ok = ($code -ge 200 -and $code -lt 500)
            Write-Log ("probe {0,-28} HTTP {1}  {2} ms" -f $probe.label, $code, $sw.ElapsedMilliseconds)
        } catch {
            $sw.Stop(); $entry.Ms = $sw.ElapsedMilliseconds; $entry.Error = $_.Exception.Message
            Write-Log ("probe {0,-28} FAIL  {1} ms  {2}" -f $probe.label, $sw.ElapsedMilliseconds, $_.Exception.Message) 'WARN'
        }
        $results += $entry
    }
    $http.Dispose(); $handler.Dispose()
    return $results
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
function Invoke-Status {
    $cfg = Read-Config
    $pins = Get-HostsPinMap $cfg
    Write-Log ("ExitLane {0} - profile '{1}'" -f $script:Version, $cfg.name)
    if (-not (Test-Path $script:TsExe)) { Write-Log 'Tailscale CLI not found.' 'ERROR'; return }
    $exitOn = Get-TailscaleExitActive
    $kids = @(Get-FirewallChildren)
    try { $up = Get-Uplink } catch { Write-Log $_.Exception.Message 'ERROR'; return }
    Write-Log ("uplink      : {0}  ifIndex={1}  gw={2}  src={3}" -f $up.Alias, $up.IfIndex, $up.Gateway, $up.SourceIP)
    Write-Log ("exit node   : {0}" -f $(if ($exitOn) { 'ACTIVE' } else { 'off' }))
    Write-Log ("kill-switch : {0}" -f $(if ($kids.Count -gt 0) { "ACTIVE (tailscaled /firewall PID $($kids.ProcessId -join ','))" } else { 'not running' }))
    Write-Log ("physical    : {0}" -f $(if (Test-PhysicalLink $up) { 'usable directly' } else { 'blocked / unreachable' }))
    $prefixes = Get-BypassPrefixes $cfg $pins
    $active = @(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $prefixes.Contains($_.DestinationPrefix) -and $_.ifIndex -eq $up.IfIndex })
    Write-Log ("routes      : {0}/{1} prefixes active on {2}" -f $active.Count, $prefixes.Count, $up.Alias)
    $hostsRaw = Get-Content "$env:WINDIR\System32\drivers\etc\hosts" -Raw -ErrorAction SilentlyContinue
    Write-Log ("hosts pins  : {0}" -f $(if ($hostsRaw -match ('# >>> exitlane:{0} >>>' -f [regex]::Escape($cfg.name))) { 'present' } else { 'absent' }))
    if ($cfg.probes) {
        $r = Invoke-Probes $cfg $TimeoutSec
        foreach ($x in $r) { Write-Log ("  {0,-26} {1}" -f $x.Label, $(if ($x.Ok) { "OK ($($x.Status), $($x.Ms) ms)" } else { "FAIL $($x.Error)" })) }
    }
}

function Invoke-On {
    $cfg = Read-Config
    $pins = Get-HostsPinMap $cfg
    $targetExit = if ($ExitNode) { $ExitNode } else { [string]$cfg.exitNode }
    $up = Get-Uplink
    Write-Log ("ExitLane {0} on - profile '{1}'" -f $script:Version, $cfg.name)
    Write-Log ("uplink: {0} ifIndex={1} gw={2}" -f $up.Alias, $up.IfIndex, $up.Gateway)

    $prefixes = Get-BypassPrefixes $cfg $pins
    foreach ($p in $prefixes) { Install-Route $p $up }

    $acceptDns = 'true'; if ($cfg.tailscale -and $null -ne $cfg.tailscale.acceptDns) { $acceptDns = ([string]$cfg.tailscale.acceptDns).ToLowerInvariant() }
    $allowLan = 'true'; if ($cfg.tailscale -and $null -ne $cfg.tailscale.exitNodeAllowLanAccess) { $allowLan = ([string]$cfg.tailscale.exitNodeAllowLanAccess).ToLowerInvariant() }
    $null = & $script:TsExe set --accept-dns=$acceptDns --exit-node-allow-lan-access=$allowLan 2>&1
    Write-Log "tailscale prefs: accept-dns=$acceptDns exit-node-allow-lan-access=$allowLan"

    Update-HostsPins $cfg $pins
    $null = & ipconfig /flushdns

    $wasOn = Get-TailscaleExitActive
    if ($targetExit) {
        if (-not $wasOn -or $ExitNode) {
            $null = & $script:TsExe set --exit-node=$targetExit 2>&1
            Write-Log "exit node requested: $targetExit"
            Start-Sleep -Seconds 8
        }
    } elseif (-not $wasOn) {
        Write-Log 'No exit node requested and none is active. Routes are installed; enable an exit node then run on again.' 'WARN'
    }
    $exitOn = Get-TailscaleExitActive
    Write-Log "exit node active: $exitOn"

    if ($exitOn) {
        $ok = $false
        for ($i = 0; $i -lt 3; $i++) {
            if (Test-PhysicalLink $up) { $ok = $true; break }
            $kids = @(Get-FirewallChildren)
            foreach ($k in $kids) { Write-Log "unlock: stopping tailscaled /firewall PID $($k.ProcessId)"; Stop-Process -Id $k.ProcessId -Force -ErrorAction SilentlyContinue }
            Start-Sleep -Milliseconds 1500
        }
        if (-not $ok) { $ok = Test-PhysicalLink $up }
        Write-Log ("unlock: physical link {0}" -f $(if ($ok) { 'usable' } else { 'still blocked' }))
    }

    $results = Invoke-Probes $cfg $TimeoutSec
    $failedMust = @($results | Where-Object { $_.MustReach -and -not $_.Ok })
    if ($exitOn -and $failedMust.Count -gt 0) {
        Write-Log ("mandatory probe failed ({0}); reverting exit node OFF for safety" -f $failedMust[0].Label) 'WARN'
        $null = & $script:TsExe set --exit-node= 2>&1
        Write-Log 'exit node turned off; direct connectivity restored.'
        return $false
    }
    Write-Log 'ExitLane: enabled and verified.' 'OK'
    return $true
}

function Invoke-Off {
    $cfg = Read-Config
    if (-not (Test-Path $script:TsExe)) { Write-Log 'Tailscale CLI not found.' 'ERROR'; return }
    $null = & $script:TsExe set --exit-node= 2>&1
    Write-Log 'exit node: OFF (routes and pins kept; rerun on to restore the split).'
}

function Invoke-Undo {
    $cfg = Read-Config
    $pins = Get-HostsPinMap $cfg
    $up = $null; try { $up = Get-Uplink } catch {}
    $prefixes = Get-BypassPrefixes $cfg $pins
    foreach ($p in $prefixes) { Uninstall-Route $p $up }
    Update-HostsPins $cfg $pins -Remove
    $null = & ipconfig /flushdns
    if (Test-Path $script:TsExe) {
        $null = & $script:TsExe set --exit-node= 2>&1
        $null = & $script:TsExe set --accept-dns=true 2>&1
    }
    Write-Log 'undo complete: routes removed, hosts pins removed, exit node off, Tailscale DNS restored.' 'OK'
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
if ($Command -notin @('on', 'off', 'status', 'undo', 'version', 'help')) {
    Write-Host "Unknown command '$Command'. Use: on | off | status | undo | version"
    exit 2
}
if ($Command -eq 'help') { Get-Help $PSCommandPath -Detailed; exit 0 }
if ($Command -eq 'version') { Write-Host "ExitLane $script:Version"; exit 0 }
if ($Command -in @('on', 'undo') -and -not (Test-Admin)) { Invoke-Elevated }

try {
    switch ($Command) {
        'status' { Invoke-Status }
        'on'     { [void](Invoke-On) }
        'off'    { Invoke-Off }
        'undo'   { Invoke-Undo }
    }
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    if (-not $NoPause) { Read-Host 'Press Enter to close' }
    exit 1
}
if (-not $NoPause) { Write-Host ''; Read-Host 'Finished. Press Enter to close' }
