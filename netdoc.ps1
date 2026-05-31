#Requires -Version 5.1
<#
.SYNOPSIS
  netdoc - terminal network doctor for cellular/hotspot connections
#>

[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [string]$Command = 'diagnose',
    [switch]$Apply
)

$ErrorActionPreference = 'Continue'
$script:HomeDir  = Join-Path $env:USERPROFILE 'netdoc'
$script:StateFile = Join-Path $script:HomeDir 'state.json'
$script:LogFile   = Join-Path $script:HomeDir 'monitor.csv'

if (-not (Test-Path $script:HomeDir)) {
    New-Item -ItemType Directory -Path $script:HomeDir | Out-Null
}

# ---------- helpers ----------

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = [Security.Principal.WindowsPrincipal]::new($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Section($t) {
    Write-Host ""
    Write-Host ("--- " + $t + " ---") -ForegroundColor Cyan
}

function Get-ActiveAdapter {
    Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } |
        Where-Object { $_.InterfaceDescription -notmatch 'Loopback|Tailscale|Virtual|Tunnel' } |
        Sort-Object -Property ifIndex |
        Select-Object -First 1
}

function Get-Gateway {
    $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
         Sort-Object RouteMetric | Select-Object -First 1
    if ($r) { return $r.NextHop }
    return $null
}

function Measure-Latency {
    param([string]$Target, [int]$Count = 6)
    $pinger = [System.Net.NetworkInformation.Ping]::new()
    $times = @()
    foreach ($i in 1..$Count) {
        try {
            $reply = $pinger.Send($Target, 2500)
            if ($reply.Status -eq 'Success') { $times += [int]$reply.RoundtripTime }
        } catch {}
    }
    $pinger.Dispose()
    if ($times.Count -eq 0) {
        return [PSCustomObject]@{ Target=$Target; Avg=$null; Min=$null; Max=$null; Jitter=$null; LossPct=100 }
    }
    $avg = ($times | Measure-Object -Average).Average
    $min = ($times | Measure-Object -Minimum).Minimum
    $max = ($times | Measure-Object -Maximum).Maximum
    $jitter = 0
    if ($times.Count -gt 1) {
        $diffs = 0..($times.Count - 2) | ForEach-Object { [Math]::Abs($times[$_+1] - $times[$_]) }
        $jitter = ($diffs | Measure-Object -Average).Average
    }
    $loss = [int](100 - ($times.Count / $Count * 100))
    [PSCustomObject]@{
        Target=$Target; Avg=[int]$avg; Min=[int]$min; Max=[int]$max; Jitter=[int]$jitter; LossPct=$loss
    }
}

function Get-WifiInfo {
    $w = netsh wlan show interfaces 2>$null | Out-String
    if (-not $w) { return $null }
    $get = { param($pat) if ($w -match $pat) { $matches[1].Trim() } else { $null } }
    [PSCustomObject]@{
        SSID    = (& $get 'SSID\s+:\s+(.+)')
        Signal  = (& $get 'Signal\s+:\s+(.+)')
        Radio   = (& $get 'Radio type\s+:\s+(.+)')
        Band    = (& $get 'Band\s+:\s+(.+)')
        Channel = (& $get 'Channel\s+:\s+(.+)')
        RxMbps  = (& $get 'Receive rate.+:\s+(.+)')
        TxMbps  = (& $get 'Transmit rate.+:\s+(.+)')
    }
}

# ---------- commands ----------

function Invoke-Diagnose {
    Write-Section "Active adapter"
    $a = Get-ActiveAdapter
    if (-not $a) { Write-Host "No active adapter." -ForegroundColor Red; return }
    $a | Format-Table Name, InterfaceDescription, LinkSpeed, MediaType -AutoSize

    if ($a.MediaType -match 'Wireless|802\.11') {
        Write-Section "WiFi link"
        $w = Get-WifiInfo
        if ($w) { $w | Format-List }
    }

    Write-Section "Latency (avg/min/max/jitter/loss)"
    $gw = Get-Gateway
    $targets = @()
    if ($gw) { $targets += @{ Hop='Gateway'; IP=$gw } }
    $targets += @{ Hop='Cloudflare'; IP='1.1.1.1' }
    $targets += @{ Hop='Google';     IP='8.8.8.8' }

    $results = foreach ($t in $targets) {
        $r = Measure-Latency -Target $t.IP -Count 6
        [PSCustomObject]@{
            Hop = $t.Hop; Target = $t.IP
            'Avg(ms)' = $r.Avg; 'Min(ms)' = $r.Min; 'Max(ms)' = $r.Max
            'Jitter(ms)' = $r.Jitter; 'Loss%' = $r.LossPct
        }
    }
    $results | Format-Table -AutoSize

    Write-Section "Verdict"
    $gwR = $results | Where-Object Hop -eq 'Gateway'
    if ($gwR -and $gwR.'Avg(ms)' -ne $null -and $gwR.'Avg(ms)' -gt 30) {
        Write-Host ("! Gateway latency high ({0} ms). Local link to hotspot/router is degraded." -f $gwR.'Avg(ms)') -ForegroundColor Yellow
    }
    $internet = $results | Where-Object { $_.Hop -in @('Cloudflare','Google') }
    foreach ($r in $internet) {
        if ($r.'Max(ms)' -ne $null -and $r.'Max(ms)' -gt 1000) {
            Write-Host ("! Latency spikes to {0} ms toward {1} - unstable upstream." -f $r.'Max(ms)', $r.Hop) -ForegroundColor Yellow
        }
        if ($r.'Loss%' -gt 0) {
            Write-Host ("! Packet loss {0}% to {1}." -f $r.'Loss%', $r.Hop) -ForegroundColor Yellow
        }
    }
    Write-Host ""
    Write-Host "Next: 'netdoc dns', 'netdoc mtu', 'netdoc hogs'" -ForegroundColor DarkGray
}

function Invoke-Dns {
    Write-Section "DNS benchmark"
    $resolvers = [ordered]@{
        Cloudflare = '1.1.1.1'
        Google     = '8.8.8.8'
        Quad9      = '9.9.9.9'
        OpenDNS    = '208.67.222.222'
    }
    $current = (Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.ServerAddresses.Count -gt 0 } |
                Select-Object -First 1).ServerAddresses
    if ($current) { $resolvers['Current'] = $current[0] }

    $results = foreach ($k in $resolvers.Keys) {
        $ip = $resolvers[$k]
        if (-not $ip) { continue }
        $r = Measure-Latency -Target $ip -Count 5
        [PSCustomObject]@{ Name = $k; IP = $ip; AvgMs = $r.Avg; LossPct = $r.LossPct }
    }
    $sorted = $results | Where-Object { $_.AvgMs -ne $null } | Sort-Object AvgMs
    $sorted | Format-Table -AutoSize

    $best = $sorted | Select-Object -First 1
    if (-not $best) { Write-Host "All resolvers unreachable." -ForegroundColor Red; return }
    Write-Host ("Fastest: {0} @ {1} ({2} ms)" -f $best.Name, $best.IP, $best.AvgMs) -ForegroundColor Green

    if ($Apply) {
        if (-not (Test-IsAdmin)) { Write-Host "Need admin to apply. Re-run elevated." -ForegroundColor Red; return }
        $a = Get-ActiveAdapter
        $secondary = if ($best.IP -eq '1.1.1.1') { '1.0.0.1' } elseif ($best.IP -eq '8.8.8.8') { '8.8.4.4' } else { '1.1.1.1' }
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses @($best.IP, $secondary)
        ipconfig /flushdns | Out-Null
        Write-Host ("Applied DNS {0}, {1} on '{2}'." -f $best.IP, $secondary, $a.Name) -ForegroundColor Green
    } else {
        Write-Host "Pass -Apply to set it (needs admin)." -ForegroundColor DarkGray
    }
}

function Invoke-Mtu {
    Write-Section "MTU probe"
    Write-Host "Binary-searching optimal MTU (1200-1500)..."
    $low = 1200; $high = 1500; $best = 1200
    while ($high - $low -gt 1) {
        $mid = [Math]::Floor(($low + $high) / 2)
        $payload = $mid - 28
        $out = ping -f -l $payload -n 1 -w 2000 8.8.8.8 2>&1 | Out-String
        $ok = ($out -match 'Reply from') -and ($out -notmatch 'fragmented') -and ($out -notmatch 'timed out')
        if ($ok) { $best = $mid; $low = $mid } else { $high = $mid }
    }
    Write-Host ("Optimal MTU: {0}" -f $best) -ForegroundColor Green

    $a = Get-ActiveAdapter
    $cur = (Get-NetIPInterface -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).NlMtu
    Write-Host ("Current MTU on '{0}': {1}" -f $a.Name, $cur)

    if ($Apply) {
        if (-not (Test-IsAdmin)) { Write-Host "Need admin to apply." -ForegroundColor Red; return }
        netsh interface ipv4 set subinterface "$($a.Name)" mtu=$best store=persistent | Out-Null
        Write-Host ("Applied MTU {0} on '{1}'." -f $best, $a.Name) -ForegroundColor Green
    } else {
        Write-Host "Pass -Apply to set it (needs admin)." -ForegroundColor DarkGray
    }
}

function Invoke-Hogs {
    Write-Section "Top processes by connection count"
    $conns = Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue
    if (-not $conns) { Write-Host "No connections found." -ForegroundColor Yellow; return }
    $grouped = $conns | Group-Object OwningProcess | Sort-Object Count -Descending | Select-Object -First 15
    $rows = foreach ($g in $grouped) {
        $p = Get-Process -Id $g.Name -ErrorAction SilentlyContinue
        [PSCustomObject]@{
            PID         = $g.Name
            Process     = if ($p) { $p.ProcessName } else { '?' }
            Connections = $g.Count
            MemMB       = if ($p) { [Math]::Round($p.WorkingSet64 / 1MB, 0) } else { 0 }
        }
    }
    $rows | Format-Table -AutoSize
    Write-Host "Kill a hog: Stop-Process -Id <PID> -Force" -ForegroundColor DarkGray
}

function Invoke-PauseBg {
    if (-not (Test-IsAdmin)) { Write-Host "Need admin." -ForegroundColor Red; return }
    Write-Section "Pausing background bandwidth eaters"
    $paused = @()
    foreach ($s in @('DoSvc','wuauserv','BITS')) {
        $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            try { Stop-Service -Name $s -Force -ErrorAction Stop; $paused += $s; Write-Host "  stopped: $s" -ForegroundColor Yellow }
            catch { Write-Host "  failed: $s ($($_.Exception.Message))" -ForegroundColor DarkGray }
        }
    }
    $od = Get-Process -Name OneDrive -ErrorAction SilentlyContinue
    if ($od) { $od | Stop-Process -Force -ErrorAction SilentlyContinue; $paused += 'OneDrive'; Write-Host "  stopped: OneDrive" -ForegroundColor Yellow }
    @{ Paused = $paused; At = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content $script:StateFile
    Write-Host "Done. 'netdoc resume-bg' to restore." -ForegroundColor Green
}

function Invoke-ResumeBg {
    if (-not (Test-IsAdmin)) { Write-Host "Need admin." -ForegroundColor Red; return }
    Write-Section "Resuming background services"
    if (-not (Test-Path $script:StateFile)) { Write-Host "Nothing to resume." -ForegroundColor Yellow; return }
    $state = Get-Content $script:StateFile | ConvertFrom-Json
    foreach ($s in $state.Paused) {
        if ($s -eq 'OneDrive') {
            $exe = "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDrive.exe"
            if (Test-Path $exe) { Start-Process $exe; Write-Host "  started: OneDrive" -ForegroundColor Green }
        } else {
            try { Start-Service -Name $s -ErrorAction Stop; Write-Host "  started: $s" -ForegroundColor Green }
            catch { Write-Host "  failed: $s" -ForegroundColor DarkGray }
        }
    }
    Remove-Item $script:StateFile -ErrorAction SilentlyContinue
}

function Invoke-Monitor {
    Write-Section "Latency monitor (Ctrl+C to stop)"
    Write-Host ("Log: {0}" -f $script:LogFile)
    if (-not (Test-Path $script:LogFile)) {
        "timestamp,target,avg_ms,max_ms,loss_pct" | Out-File $script:LogFile -Encoding utf8
    }
    while ($true) {
        foreach ($t in @('1.1.1.1','8.8.8.8')) {
            $r = Measure-Latency -Target $t -Count 3
            $ts = Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'
            $avg = if ($r.Avg -ne $null) { $r.Avg } else { '' }
            $max = if ($r.Max -ne $null) { $r.Max } else { '' }
            "$ts,$t,$avg,$max,$($r.LossPct)" | Out-File $script:LogFile -Append -Encoding utf8
            $color = 'Green'
            if ($r.Avg -eq $null) { $color = 'Red' }
            elseif ($r.Avg -gt 500) { $color = 'Red' }
            elseif ($r.Avg -gt 200) { $color = 'Yellow' }
            Write-Host ("[{0}] {1,-9} avg={2,5} ms  max={3,5} ms  loss={4}%" -f $ts, $t, $avg, $max, $r.LossPct) -ForegroundColor $color
        }
        Start-Sleep -Seconds 10
    }
}

function Show-Help {
    Write-Host ""
    Write-Host "netdoc - terminal network doctor" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Commands:"
    Write-Host "  diagnose          full diagnostic (default)"
    Write-Host "  dns [-Apply]      benchmark DNS, optionally set fastest"
    Write-Host "  mtu [-Apply]      probe + optionally set optimal MTU"
    Write-Host "  hogs              processes by connection count"
    Write-Host "  pause-bg          stop Win Update / Delivery Opt / OneDrive (admin)"
    Write-Host "  resume-bg         restore the above (admin)"
    Write-Host "  monitor           continuous latency log to CSV"
    Write-Host "  help              this screen"
    Write-Host ""
    Write-Host "Examples:"
    Write-Host "  netdoc"
    Write-Host "  netdoc dns -Apply"
    Write-Host "  netdoc mtu -Apply"
    Write-Host "  netdoc monitor"
    Write-Host ""
}

# ---------- dispatch ----------

switch ($Command.ToLower()) {
    'diagnose'  { Invoke-Diagnose }
    'dns'       { Invoke-Dns }
    'mtu'       { Invoke-Mtu }
    'hogs'      { Invoke-Hogs }
    'pause-bg'  { Invoke-PauseBg }
    'resume-bg' { Invoke-ResumeBg }
    'monitor'   { Invoke-Monitor }
    'help'      { Show-Help }
    default     { Write-Host "Unknown command: $Command" -ForegroundColor Red; Show-Help }
}
