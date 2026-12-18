param(
    [switch]$Elevated,
    [string]$HostsPath = '',
    [switch]$Demo,
    [switch]$Shot,
    [string]$ShotPath = '',
    [switch]$SelfTest,
    [switch]$Probe
)

# DanceLink 2.0 - desktop client (PowerShell + WinForms, fully owner-drawn dark UI)
# Automatically tests Cloudflare edge IPs for the VRChat dance-room video CDN,
# picks the fastest one and writes it into the Windows hosts file (managed block).

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:DataDir = Join-Path $script:Root 'data'
if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }
$script:SysHosts = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
if ([string]::IsNullOrWhiteSpace($HostsPath)) { $HostsPath = $script:SysHosts }
$script:HostsFile = $HostsPath
$script:IsTestHosts = ($script:HostsFile -ne $script:SysHosts)
$script:W = 1120
$script:H = 884
$script:CacheDir = Join-Path $script:DataDir 'cache'
$script:cacheServerUp = $false
$script:CachePS = $null; $script:CacheRS = $null; $script:CacheHandle = $null
$script:dlJobs = @{}
$script:cacheView = @()
$script:lastCacheTick = [datetime]::MinValue
$script:BlockStart = '# >>> DanceLink managed start'
$script:BlockEnd = '# <<< DanceLink managed end'
$script:DanceDomains = @('api.pypy.dance', 'cdn.pypy.dance', 'api.udon.dance', 'play.udon.dance')
$script:CfgPath = Join-Path $script:DataDir 'config.json'
$script:StatePath = Join-Path $script:DataDir 'state.json'
$script:LastScanFile = Join-Path $script:DataDir 'last_scan.json'
$script:LogPath = Join-Path $script:DataDir 'app.log'
$script:LastAuto = Get-Date
$script:lastStallTrigger = [datetime]::MinValue
$script:lastVrCheck = [datetime]::MinValue
$script:hover = ''
$script:toastText = ''
$script:toastUntil = [datetime]::MinValue
$script:hits = @()
$script:lastSig = ''
$script:Vr = @{ available = $false; status = 'idle'; host = ''; currentTime = 0.0; target = 0.0; time = ''; stalledForSec = 0; agoSec = -1 }
$script:directRoutes = @{}
$script:routeWatch = @{}
$script:physEgress = $null
$script:physEgressAt = [datetime]::MinValue
$script:lastRouteCheck = [datetime]::MinValue

# ---------------------------------------------------------------- palette / fonts

function Col([string]$hex) { return [Drawing.ColorTranslator]::FromHtml('#' + $hex) }
$script:P = @{
    teal   = Col '5eead4'; sky = Col '38bdf8'; violet = Col 'a78bfa'
    ok     = Col '34d399'; warn = Col 'fbbf24'; bad = Col 'fb7185'
    txt    = Col 'e9eefb'; muted = Col '8b97b8'; dim = Col '6c7a9c'
    ink    = Col '04121a'; msg = Col 'cfd9f2'; ip = Col 'c7d2ea'
}
function New-Font([string]$family, [float]$size, [bool]$bold = $false) {
    $style = if ($bold) { [Drawing.FontStyle]::Bold } else { [Drawing.FontStyle]::Regular }
    try { return (New-Object Drawing.Font($family, $size, $style, [Drawing.GraphicsUnit]::Point)) }
    catch { return (New-Object Drawing.Font([Drawing.FontFamily]::GenericSansSerif, $size, $style, [Drawing.GraphicsUnit]::Point)) }
}
$script:F = @{
    title   = New-Font 'Microsoft YaHei UI' 15.5 $true
    sub     = New-Font 'Microsoft YaHei UI' 8.5
    cardT   = New-Font 'Microsoft YaHei UI' 9 $true
    statL   = New-Font 'Microsoft YaHei UI' 8.5
    statV   = New-Font 'Microsoft YaHei UI' 15.5 $true
    statIp  = New-Font 'Consolas' 15 $true
    big     = New-Font 'Microsoft YaHei UI' 10 $true
    small   = New-Font 'Microsoft YaHei UI' 8.5
    tiny    = New-Font 'Microsoft YaHei UI' 7.9
    btn     = New-Font 'Microsoft YaHei UI' 10 $true
    btnG    = New-Font 'Microsoft YaHei UI' 8.8 $true
    mono    = New-Font 'Consolas' 8.7
    monoS   = New-Font 'Consolas' 7.8
    num     = New-Font 'Consolas' 23 $true
    logo    = New-Font 'Microsoft YaHei UI' 17 $true
}

# ---------------------------------------------------------------- gdi helpers

function New-RRPath([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    if ($r -le 0 -or $w -le 0 -or $h -le 0) { $p.AddRectangle((New-Object Drawing.RectangleF($x, $y, $w, $h))); return $p }
    $d = [Math]::Min($r * 2, [Math]::Min($w, $h))
    $p.AddArc($x, $y, $d, $d, 180, 90)
    $p.AddArc(($x + $w - $d), $y, $d, $d, 270, 90)
    $p.AddArc(($x + $w - $d), ($y + $h - $d), $d, $d, 0, 90)
    $p.AddArc($x, ($y + $h - $d), $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}
function Fill-RR($g, [float]$x, [float]$y, [float]$w, [float]$h, [float]$r, [int]$a, [Drawing.Color]$c) {
    $p = New-RRPath $x $y $w $h $r
    $b = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb($a, $c.R, $c.G, $c.B))
    $g.FillPath($b, $p); $b.Dispose(); $p.Dispose()
}
function Stroke-RR($g, [float]$x, [float]$y, [float]$w, [float]$h, [float]$r, [int]$a, [Drawing.Color]$c, [float]$lw = 1.0) {
    $p = New-RRPath $x $y $w $h $r
    $pen = New-Object Drawing.Pen ([Drawing.Color]::FromArgb($a, $c.R, $c.G, $c.B)), ([float]$lw)
    $g.DrawPath($pen, $p); $pen.Dispose(); $p.Dispose()
}
function Grad-RR($g, [float]$x, [float]$y, [float]$w, [float]$h, [float]$r, [Drawing.Color]$c1, [Drawing.Color]$c2, [float]$angle = 0) {
    $p = New-RRPath $x $y $w $h $r
    $rect = New-Object Drawing.RectangleF($x, $y, $w, $h)
    $b = New-Object Drawing.Drawing2D.LinearGradientBrush($rect, $c1, $c2, ([float]$angle))
    $g.FillPath($b, $p); $b.Dispose(); $p.Dispose()
}
function Dot($g, [float]$cx, [float]$cy, [float]$rad, [Drawing.Color]$c) {
    $b = New-Object Drawing.SolidBrush $c
    $g.FillEllipse($b, [float]($cx - $rad), [float]($cy - $rad), [float]($rad * 2), [float]($rad * 2))
    $b.Dispose()
}
function Txt($g, [string]$s, $font, [Drawing.Color]$c, [float]$x, [float]$y, [float]$w, [float]$h, [string]$ha = 'Near', [string]$va = 'Center') {
    $b = New-Object Drawing.SolidBrush $c
    $sf = New-Object Drawing.StringFormat
    $sf.FormatFlags = $sf.FormatFlags -bor [Drawing.StringFormatFlags]::NoWrap
    $sf.Trimming = [Drawing.StringTrimming]::EllipsisCharacter
    $sf.Alignment = [Drawing.StringAlignment]$ha
    $sf.LineAlignment = [Drawing.StringAlignment]$va
    $g.DrawString($s, $font, $b, (New-Object Drawing.RectangleF($x, $y, $w, $h)), $sf)
    $b.Dispose(); $sf.Dispose()
}
function DayCard($g, [float]$x, [float]$y, [float]$w, [float]$h, [float]$r = 16) {
    Fill-RR $g $x $y $w $h $r 13 ([Drawing.Color]::White)
    Stroke-RR $g $x $y $w $h $r 24 ([Drawing.Color]::White)
}
function Bullet($g, [float]$x, [float]$y, [Drawing.Color]$c) {
    Dot $g ($x + 3) ($y + 10) 3.2 $c
}
function CardTitle($g, [string]$text, [Drawing.Color]$dot, [float]$x, [float]$y) {
    Bullet $g $x $y $dot
    Txt $g $text $script:F.cardT $script:P.muted ($x + 12) ($y - 2) 300 22 'Near' 'Center'
}

# ---------------------------------------------------------------- formatting

function Fmt-Speed([int]$kb) {
    if ($kb -ge 1024) { return ('{0:F1} MB/s' -f ($kb / 1024.0)) }
    return ("$kb KB/s")
}
function Fmt-Short([string]$s) {
    if (-not $s) { return '—' }
    $p = $s.Split(' ')
    if ($p.Length -gt 1) { return $p[1] }
    return $s
}
function Fmt-Count([int]$sec) {
    if ($sec -lt 0) { return '—' }
    $m = [int][Math]::Floor($sec / 60); $s = $sec % 60
    return ('{0:00}:{1:00}' -f $m, $s)
}

# ---------------------------------------------------------------- config / log / state

function Load-Config {
    $cfg = @{
        intervalMin = 15; thresholdKBps = 600; autoScan = $true; autoApply = $true; cacheMax = 3
        testBytes = 3000000; timeoutMs = 6000; concurrency = 6
        testHost = 'cdn.pypy.dance'; testPath = '/KhlUAAndf98.mp4'; extraIps = ''; vrchatLogDir = ''
    }
    if (Test-Path -LiteralPath $script:CfgPath) {
        try {
            $j = [IO.File]::ReadAllText($script:CfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($k in @('intervalMin', 'thresholdKBps', 'autoScan', 'autoApply', 'testBytes', 'timeoutMs', 'concurrency', 'testHost', 'testPath', 'extraIps', 'cacheMax', 'vrchatLogDir')) {
                $p = $j.PSObject.Properties[$k]
                if ($null -ne $p -and $null -ne $p.Value) { $cfg[$k] = $p.Value }
            }
        } catch { }
    }
    $cfg['intervalMin'] = [Math]::Max(1, [Math]::Min(240, [int]$cfg['intervalMin']))
    $cfg['thresholdKBps'] = [Math]::Max(200, [Math]::Min(20000, [int]$cfg['thresholdKBps']))
    $cfg['autoScan'] = [bool]$cfg['autoScan']; $cfg['autoApply'] = [bool]$cfg['autoApply']
    $cfg['testBytes'] = [Math]::Max(200000, [Math]::Min(4000000, [int]$cfg['testBytes']))
    $cfg['timeoutMs'] = [Math]::Max(1500, [Math]::Min(20000, [int]$cfg['timeoutMs']))
    $cfg['concurrency'] = [Math]::Max(2, [Math]::Min(24, [int]$cfg['concurrency']))
    $cfg['cacheMax'] = [Math]::Max(1, [Math]::Min(20, [int]$cfg['cacheMax']))
    $cfg['vrchatLogDir'] = [string]$cfg['vrchatLogDir']
    return $cfg
}
function Save-Config {
    try { [IO.File]::WriteAllText($script:CfgPath, ($script:Cfg | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false))) } catch { }
}
function Add-Log([string]$msg) {
    $item = @{ t = (Get-Date).ToString('HH:mm:ss'); m = $msg }
    $log = @($sync['log'])
    if ($log.Count -eq 1 -and $null -eq $log[0]) { $log = @() }
    $log = @($item) + $log
    if ($log.Count -gt 80) { $log = $log[0..79] }
    $sync['log'] = $log
    try { Add-Content -LiteralPath $script:LogPath -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $msg) -Encoding UTF8 } catch { }
}
function Show-Toast([string]$msg) {
    $script:toastText = $msg
    $script:toastUntil = (Get-Date).AddSeconds(2.4)
    Invalidate-Now
}
function Invalidate-Now { if ($script:canvas) { $script:canvas.Invalidate() } }

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------- hosts

function Read-HostsRaw {
    if (-not (Test-Path -LiteralPath $script:HostsFile)) { return '' }
    return [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($script:HostsFile))
}
function Write-HostsRaw([string]$text) {
    [IO.File]::WriteAllText($script:HostsFile, $text, [Text.Encoding]::GetEncoding(28591))
}
function Get-ManagedBlock([string]$ip, [string]$playIp = '') {
    if (-not $playIp) { $playIp = $ip }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($script:BlockStart + "`r`n")
    foreach ($d in $script:DanceDomains) {
        # 缓存服务启动时：两个舞蹈房的视频 CDN 都指向本机缓存服务；api 仍走优选节点
        if ($d -eq 'play.udon.dance' -or $d -eq 'cdn.pypy.dance') { [void]$sb.Append("$playIp $d`r`n") }
        else { [void]$sb.Append("$ip $d`r`n") }
    }
    [void]$sb.Append($script:BlockEnd + "`r`n")
    return $sb.ToString()
}
function Remove-ManagedBlock([string]$text) {
    $pattern = '(?ms)^' + [regex]::Escape($script:BlockStart) + '.*?^' + [regex]::Escape($script:BlockEnd) + '\r?\n?'
    return [regex]::Replace($text, $pattern, '')
}
function Get-ActiveIpFromHosts {
    $m = [regex]::Match((Read-HostsRaw), '(?m)^' + [regex]::Escape($script:BlockStart) + '\r?\n\s*(\d{1,3}(?:\.\d{1,3}){3})\s')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}
function Backup-Hosts {
    try {
        $dir = Join-Path $script:DataDir 'backups'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if (Test-Path -LiteralPath $script:HostsFile) {
            $dst = Join-Path $dir ('hosts_{0}.bak' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            Copy-Item -LiteralPath $script:HostsFile -Destination $dst -Force
            Get-ChildItem -LiteralPath $dir -Filter 'hosts_*.bak' | Sort-Object Name -Descending | Select-Object -Skip 20 | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}
function Save-StateFile {
    try {
        $obj = @{ activeIp = [string]$sync['activeIp']; activeSince = [string]$sync['activeSince'] }
        [IO.File]::WriteAllText($script:StatePath, ($obj | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}
function Update-Upstream([string]$ip) {
    try {
        if (-not (Test-Path -LiteralPath $script:CacheDir)) { return }
        $lines = @()
        if ($sync['best'] -and $sync['best']['ip']) { $lines += [string]$sync['best']['ip'] }
        if ($ip) { $lines += $ip }
        $lines += @('104.17.208.240', '104.17.209.240')
        $lines = @($lines | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -Unique)
        [IO.File]::WriteAllText((Join-Path $script:CacheDir 'upstream.txt'), ($lines -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        foreach ($l in $lines) { $script:routeWatch[$l] = 1; Ensure-DirectRoute $l }
    } catch { }
}

# ---- 直连路由：加速器（如奇游）会往虚拟网卡里塞一大片路由（实测 3700+ 条，含 104.0.0.0/7、172.x 等，Cloudflare 全被吸走），
#      导致我们的测速/缓存下载/API 解析都走它那条 ~100-200KB/s 的隧道。给我们要用的 IP 加一条 /32 主机路由指向物理网关，
#      Windows 按最长前缀匹配会优先选 /32，于是这些 IP 直连（1~4MB/s），而游戏本体流量仍走加速器。 ----
function Get-PhysicalEgress {
    if ($null -ne $script:physEgress -and ((Get-Date) - $script:physEgressAt).TotalSeconds -lt 20) { return $script:physEgress }
    try {
        $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' -and $_.InterfaceAlias -notmatch '加速|TAP|Wintun|WireGuard|VPN' } |
            Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } | Select-Object -First 1
        if ($r) {
            $script:physEgress = @{ ifIndex = [int]$r.ifIndex; nextHop = [string]$r.NextHop; alias = [string]$r.InterfaceAlias }
            $script:physEgressAt = Get-Date
            return $script:physEgress
        }
    } catch { }
    return $null
}

function Ensure-DirectRoute([string]$ip) {
    try {
        if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return }
        if ($script:directRoutes.ContainsKey($ip) -and [bool]$script:directRoutes[$ip]) { return }
        $e = Get-PhysicalEgress
        if (-not $e) { return }
        $cur = $null
        try { $cur = Find-NetRoute -RemoteIPAddress $ip -ErrorAction SilentlyContinue | Where-Object { $_.DestinationPrefix } | Select-Object -First 1 } catch { }
        if ($cur -and [int]$cur.InterfaceIndex -eq [int]$e.ifIndex) { $script:directRoutes[$ip] = $false; return }
        & route.exe ADD $ip MASK 255.255.255.255 $e.nextHop METRIC 1 IF $e.ifIndex 2>$null | Out-Null
        $script:directRoutes[$ip] = $true
        $via = if ($cur) { [string]$cur.InterfaceAlias } else { '未知' }
        Add-Log ("已为 {0} 添加直连路由（绕开 {1} 的隧道，经 {2}）" -f $ip, $via, $e.alias)
    } catch { }
}

function Remove-DirectRoute([string]$ip) {
    try {
        if (-not $script:directRoutes.ContainsKey($ip)) { return }
        $added = [bool]$script:directRoutes[$ip]
        $script:directRoutes.Remove($ip)
        if ($added) { & route.exe DELETE $ip 2>$null | Out-Null }
    } catch { }
}

function Clear-DirectRoutes {
    try { foreach ($k in @($script:directRoutes.Keys)) { Remove-DirectRoute ([string]$k) } } catch { }
    try { $script:routeWatch.Clear() } catch { }
}
function Apply-HostsIp([string]$ip, [string]$source) {
    if ([string]::IsNullOrWhiteSpace($ip)) { throw '没有可用的 IP' }
    if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw 'IP 格式不正确' }
    if (-not (Test-IsAdmin) -and -not $script:IsTestHosts) { throw '需要管理员权限：请退出后右键 DanceLink.vbs 用管理员身份运行' }
    $script:routeWatch[$ip] = 1
    Ensure-DirectRoute $ip
    $text = (Read-HostsRaw).TrimStart([char]0xFEFF)
    $clean = (Remove-ManagedBlock $text).TrimEnd([char]13, [char]10)
    $playIp = if ($script:cacheServerUp) { '127.0.0.1' } else { $ip }
    if ([string]::IsNullOrEmpty($clean)) { $new = Get-ManagedBlock $ip $playIp } else { $new = $clean + "`r`n`r`n" + (Get-ManagedBlock $ip $playIp) }
    Backup-Hosts
    Write-HostsRaw $new
    try { & ipconfig /flushdns | Out-Null } catch { }
    $sync['activeIp'] = $ip
    $sync['activeSince'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Save-StateFile
    Update-Upstream $ip
    Add-Log ("已把 hosts 指向 $ip（$source）")
}
function Restore-Hosts {
    if (-not (Test-IsAdmin) -and -not $script:IsTestHosts) { throw '需要管理员权限' }
    $text = (Read-HostsRaw).TrimStart([char]0xFEFF)
    $clean = (Remove-ManagedBlock $text).TrimEnd([char]13, [char]10)
    Backup-Hosts
    if ([string]::IsNullOrEmpty($clean)) { Write-HostsRaw '' } else { Write-HostsRaw ($clean + "`r`n") }
    try { & ipconfig /flushdns | Out-Null } catch { }
    $sync['activeIp'] = ''
    $sync['activeSince'] = ''
    Save-StateFile
    Clear-DirectRoutes
    Add-Log '已清除 DanceLink 的 hosts 记录（恢复原样）'
}

# ---------------------------------------------------------------- vrchat log status

function Get-TailLines([string]$path, [int]$maxBytes) {
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        $len = $fs.Length
        $start = [Math]::Max(0, $len - $maxBytes)
        [void]$fs.Seek($start, 'Begin')
        $buf = New-Object byte[] ($len - $start)
        $read = 0
        while ($read -lt $buf.Length) { $r = $fs.Read($buf, $read, $buf.Length - $read); if ($r -le 0) { break }; $read += $r }
        $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
        $lines = $txt -split "`r?`n"
        if ($start -gt 0 -and $lines.Count -gt 1) { $lines = $lines[1..($lines.Count - 1)] }
        return $lines
    } finally { $fs.Close() }
}
# 增量读取 VRChat 日志：每次只解析新追加的字节，避免每秒重读/重扫整个日志（之前识别队列慢的原因之一）
$script:LogSt = @{
    path = ''; pos = [int64]0; carry = (New-Object byte[] 0); available = $false
    qJson = ''; queue = @(); curId = 0; lastPlay = 0; lastPlayTs = ''; playing = $false
    pQJson = ''; pQueue = @(); qType = ''; pendingSn = 0
    opened = $false; startTs = ''; host = ''
    hits = (New-Object System.Collections.ArrayList)
}
$script:lastLogRead = [datetime]::MinValue
$script:vrRunning = $false
$script:vrProcAt = [datetime]::MinValue
$script:needFirstScan = $false

# VRChat 日志目录：默认 %USERPROFILE%\AppData\LocalLow\VRChat\VRChat；用户可在界面「选择日志目录」自定义
function Get-VrLogDir {
    $custom = [string]$script:Cfg['vrchatLogDir']
    if ($custom -and (Test-Path -LiteralPath $custom)) { return $custom }
    return (Join-Path $env:USERPROFILE 'AppData\LocalLow\VRChat\VRChat')
}

# 容忍用户选到上级目录（VRChat / LocalLow / 甚至 output_log 文件本身）
function Resolve-VrLogDir([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    $p = $p.Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $p)) { return $p }
    if (Test-Path -LiteralPath $p -PathType Leaf) { return (Split-Path -Parent $p) }
    $seen = @{}
    $queue = New-Object System.Collections.ArrayList
    [void]$queue.Add($p)
    foreach ($d in @('VRChat', 'VRChat\VRChat', 'LocalLow\VRChat\VRChat')) { [void]$queue.Add((Join-Path $p $d)) }
    while ($queue.Count -gt 0) {
        $c = [string]$queue[0]; $queue.RemoveAt(0)
        if ($seen.ContainsKey($c)) { continue }
        $seen[$c] = 1
        if (-not (Test-Path -LiteralPath $c -PathType Container)) { continue }
        try {
            $hit = Get-ChildItem -LiteralPath $c -Filter 'output_log_*.txt' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $c }
        } catch { }
    }
    return $p
}

function Reset-LogSt {
    $stt = $script:LogSt
    $stt.carry = (New-Object byte[] 0)
    $stt.qJson = ''; $stt.queue = @(); $stt.curId = 0; $stt.lastPlay = 0; $stt.lastPlayTs = ''
    $stt.pQJson = ''; $stt.pQueue = @(); $stt.qType = ''; $stt.pendingSn = 0
    $stt.playing = $false; $stt.opened = $false; $stt.startTs = ''; $stt.host = ''
    $stt.hits.Clear()
}

function Update-LogState {
    $stt = $script:LogSt
    $now = Get-Date
    # VRChat 进程是否在运行（2 秒查一次）：关掉游戏后不应再显示"播放中"，也不应继续预下载旧队列
    if (($now - $script:vrProcAt).TotalSeconds -ge 2.0) {
        $script:vrProcAt = $now
        try { $script:vrRunning = [bool](Get-Process -Name 'VRChat' -ErrorAction SilentlyContinue) } catch { }
    }
    if (($now - $script:lastLogRead).TotalMilliseconds -lt 200) { return }
    $script:lastLogRead = $now
    try {
        $dir = Get-VrLogDir
        if (-not (Test-Path -LiteralPath $dir)) { $stt.available = $false; return }
        $f = Get-ChildItem -LiteralPath $dir -Filter 'output_log_*.txt' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $f) { $stt.available = $false; return }
        $stt.available = $true
        if (-not $script:vrRunning) {
            # 游戏没开：清空上一次会话残留的队列/播放状态（日志文件里的旧行不再生效）
            $stt.playing = $false; $stt.opened = $false; $stt.queue = @(); $stt.qJson = ''; $stt.curId = 0
            $stt.pQueue = @(); $stt.pQJson = ''; $stt.qType = ''; $stt.pendingSn = 0
            $stt.hits.Clear()
            return
        }
        $path = $f.FullName
        $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        try {
            $len = $fs.Length
            if ($stt.path -ne $path) {
                $stt.path = $path
                Reset-LogSt
                $stt.pos = [int64][Math]::Max(0, $len - 400000)
            } elseif ($len -lt $stt.pos) {
                Reset-LogSt
                $stt.pos = [int64][Math]::Max(0, $len - 400000)
            }
            if ($len -le $stt.pos) { return }
            $toRead = [int][Math]::Min(($len - $stt.pos), 8388608)
            [void]$fs.Seek($stt.pos, 'Begin')
            $buf = New-Object byte[] $toRead
            $read = 0
            while ($read -lt $toRead) { $r = $fs.Read($buf, $read, $toRead - $read); if ($r -le 0) { break }; $read += $r }
            if ($read -le 0) { return }
            $stt.pos = $stt.pos + $read
            $carryLen = $stt.carry.Length
            $all = New-Object byte[] ($carryLen + $read)
            if ($carryLen -gt 0) { [Array]::Copy($stt.carry, 0, $all, 0, $carryLen) }
            [Array]::Copy($buf, 0, $all, $carryLen, $read)
            $lastNl = -1
            for ($k = $all.Length - 1; $k -ge 0; $k--) { if ($all[$k] -eq 10) { $lastNl = $k; break } }
            if ($lastNl -lt 0) { $stt.carry = $all; return }
            $completeLen = $lastNl + 1
            $restLen = $all.Length - $completeLen
            if ($restLen -gt 0) {
                $carry2 = New-Object byte[] $restLen
                [Array]::Copy($all, $completeLen, $carry2, 0, $restLen)
                $stt.carry = $carry2
            } else { $stt.carry = (New-Object byte[] 0) }
            $txt = [Text.Encoding]::UTF8.GetString($all, 0, $completeLen)
            foreach ($l in ($txt -split "`r?`n")) {
                if ($l.Length -lt 10) { continue }
                if ($l -match 'queue info serialized: (\[.*\])') {
                    $j2 = $Matches[1]
                    if ($j2 -ne $stt.qJson) {
                        $stt.qJson = $j2
                        $lst = @()
                        try {
                            $arr = $j2 | ConvertFrom-Json
                            foreach ($it in @($arr)) { if ($null -ne $it -and $it.songId) { $lst += @{ id = [int]$it.songId; title = [string]$it.title } } }
                        } catch { }
                        $stt.queue = $lst
                        $stt.qType = 'udon'
                    }
                    continue
                }
                # PyPyDance 队列：[PyPyDanceQueue] [{"songNum":4931,"videoName":"...",...}, ...]
                if ($l -match '\[PyPyDanceQueue\] (\[.*\])') {
                    $pj = $Matches[1]
                    if ($pj -ne $stt.pQJson) {
                        $stt.pQJson = $pj
                        $pl = @()
                        try {
                            $arr2 = $pj | ConvertFrom-Json
                            foreach ($it in @($arr2)) {
                                if ($null -ne $it -and $it.songNum) {
                                    $sn2 = [int]$it.songNum
                                    $pl += @{ id = (2000000000 + $sn2); sn = $sn2; title = [string]$it.videoName }
                                }
                            }
                        } catch { }
                        $stt.pQueue = $pl
                        $stt.qType = 'pypy'
                    }
                    continue
                }
                if ($l -match "resolved to '(https?://[^/']+)") { $stt.host = $Matches[1] }
                # PyPyDance 播放解析：Attempting to resolve URL 'http://api.pypy.dance/video?id=N'
                if ($l -match "Attempting to resolve URL 'https?://api\.pypy\.dance/video\?id=(\d+)'") { $stt.pendingSn = [int]$Matches[1]; continue }
                if ($l -match "resolved to 'https?://cdn\.pypy\.dance/") {
                    if ($stt.pendingSn -gt 0) {
                        $pid3 = 2000000000 + $stt.pendingSn
                        $stt.curId = $pid3; $stt.lastPlay = $pid3; $stt.playing = $true
                        if ($l -match '^(\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2})') { $stt.lastPlayTs = $Matches[1]; $stt.startTs = $Matches[1] }
                        $stt.opened = $true
                        $stt.hits.Clear()
                    }
                    continue
                }
                # 离开房间：两个舞蹈房的共享队列都失效，避免在别的世界里继续预下载旧歌曲
                if ($l -match '\[Behaviour\] OnLeftRoom') {
                    $stt.playing = $false; $stt.opened = $false
                    $stt.qJson = ''; $stt.queue = @(); $stt.pQJson = ''; $stt.pQueue = @(); $stt.qType = ''
                    $stt.curId = 0; $stt.pendingSn = 0
                    continue
                }
                if ($l -match '^(\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2}).*Syncing video to ([\d\.]+), current time = ([\d\.]+)') {
                    [void]$stt.hits.Add(@{ ts = $Matches[1]; target = [double]$Matches[2]; cur = [double]$Matches[3] })
                    if ($stt.hits.Count -gt 40) { $stt.hits.RemoveAt(0) }
                    continue
                }
                if ($l -match 'PlayVideoInternal: Playing video http://api\.udon\.dance/Api/Songs/play\?id=(\d+)') {
                    $stt.curId = [int]$Matches[1]; $stt.lastPlay = [int]$Matches[1]
                    $stt.playing = $true
                    if ($l -match '^(\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2})') { $stt.lastPlayTs = $Matches[1]; $stt.startTs = $Matches[1] }
                    $stt.opened = $true
                    $stt.hits.Clear()
                    continue
                }
                if ($l -match 'OnVideoEnd|OnVideoStop|OnUSharpVideoStop') { $stt.playing = $false; $stt.opened = $false; continue }
                if ($l -match 'Started video load for URL|OnVideoStart: Started video') {
                    if (-not $stt.opened) { $stt.opened = $true }
                    if ($l -match '^(\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2})') { $stt.startTs = $Matches[1] }
                }
            }
        } finally { $fs.Close() }
    } catch { }
}

function Get-VrStatus {
    Update-LogState
    $stt = $script:LogSt
    $res = @{ available = [bool]$stt.available; status = 'idle'; host = [string]$stt.host; currentTime = 0.0; target = 0.0; time = ''; stalledForSec = 0; agoSec = -1; inSession = $false; running = [bool]$script:vrRunning }
    try {
        if (-not $stt.available) { return $res }
        if (-not $script:vrRunning) { $res.status = 'idle'; $res['inSession'] = $false; return $res }
        $inSession = $false
        if ($stt.opened -and $stt.startTs) {
            try { $s0 = [datetime]::ParseExact($stt.startTs, 'yyyy.MM.dd HH:mm:ss', $null); if (((Get-Date) - $s0).TotalMinutes -lt 30) { $inSession = $true } } catch { }
        }
        $res['inSession'] = $inSession
        $hits = $stt.hits
        if ($hits.Count -gt 0) {
            $last = $hits[$hits.Count - 1]
            $res.time = $last.ts; $res.currentTime = $last.cur; $res.target = $last.target
            $delta = 0.0
            if ($hits.Count -ge 2) { $delta = $last.cur - $hits[$hits.Count - 2].cur }
            $age = 999999.0
            try { $dt = [datetime]::ParseExact($last.ts, 'yyyy.MM.dd HH:mm:ss', $null); $age = ((Get-Date) - $dt).TotalSeconds } catch { }
            $res.agoSec = [int]$age
            if ($age -gt 180) { $res.status = if ($inSession) { 'playing' } else { 'idle' } }
            elseif ($hits.Count -lt 2) { if ($age -lt 20) { $res.status = 'playing' } else { $res.status = 'stalled'; $res.stalledForSec = [int]$age } }
            elseif ($delta -gt 0.15) { $res.status = 'playing' }
            else { $res.status = 'stalled'; $res.stalledForSec = [int][Math]::Max(0, $age) }
        } elseif ($inSession) { $res.status = 'playing' }
    } catch { }
    return $res
}

# ---------------------------------------------------------------- scanning

$script:ScanPS = $null; $script:ScanRS = $null; $script:ScanHandle = $null
$script:scanManual = $false

function Start-ScanRunspace {
    param([bool]$Manual = $false)
    if ($sync['scanning']) { return }
    $script:scanManual = $Manual
    $sync['scanning'] = $true; $sync['phase'] = 'starting'; $sync['done'] = 0; $sync['total'] = 0; $sync['lastError'] = ''
    $script:LastAuto = Get-Date
    try {
        $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
        $ps = [powershell]::Create(); $ps.Runspace = $rs
        [void]$ps.AddCommand((Join-Path $script:Root 'scan.ps1')).AddArgument($sync).AddArgument($script:Cfg).AddArgument($script:DataDir)
        $script:ScanPS = $ps; $script:ScanRS = $rs; $script:ScanHandle = $ps.BeginInvoke()
        Add-Log '开始测速：并发测试候选节点…'
    } catch {
        $sync['scanning'] = $false; $sync['phase'] = 'error'; $sync['lastError'] = $_.Exception.Message
        Add-Log ('启动测速失败：' + $_.Exception.Message)
    }
}
function Complete-Scan {
    $err = ''
    try { [void]$script:ScanPS.EndInvoke($script:ScanHandle) } catch { $err = $_.Exception.Message }
    try { $script:ScanPS.Dispose() } catch { }
    try { $script:ScanRS.Close(); $script:ScanRS.Dispose() } catch { }
    $script:ScanHandle = $null; $script:ScanPS = $null; $script:ScanRS = $null
    if ($err -and -not $sync['lastError']) { $sync['lastError'] = $err }
    if ($sync['lastError']) { Add-Log ('测速异常：' + $sync['lastError']); return }
    $best = $sync['best']
    if ($null -eq $best) { Add-Log '本轮没有可用的节点'; return }
    $th = [int]$script:Cfg['thresholdKBps']
    $def = [int]$sync['defaultKBps']
    $active = [string]$sync['activeIp']
    $bSpeed = [int]$best['speedKBps']
    $defTxt = if ($def -gt 0) { Fmt-Speed $def } else { '未知' }
    $good = $best['ok'] -and $bSpeed -ge $th -and ($def -le 0 -or $bSpeed -ge [int]($def * 1.8))
    Add-Log ("本轮最快：{0}  {1}（默认线路 {2}）" -f $best['ip'], (Fmt-Speed $bSpeed), $defTxt)
    $locked = [bool]$script:Vr['inSession'] -and -not [bool]$script:scanManual
    if (-not $good) {
        Add-Log ("没有明显优于默认线路的节点（阈值 {0}），不改 hosts" -f (Fmt-Speed $th))
        if (-not $locked -and (([bool]$script:Cfg['autoApply']) -or [bool]$script:scanManual) -and -not [string]::IsNullOrEmpty($active)) {
            try { Restore-Hosts; Add-Log '已恢复默认 hosts' } catch { }
        }
        return
    }
    if ($locked) { Add-Log '正在播放中：本轮结果只记录，不切换节点（保持当前 hosts 不变）'; return }
    $allowApply = [bool]$script:Cfg['autoApply'] -or [bool]$script:scanManual
    if (-not $allowApply) { Add-Log '自动写入已关闭，本轮只测速不写 hosts'; return }
    if ([string]::IsNullOrEmpty($active)) {
        try { Apply-HostsIp $best['ip'] '自动应用' } catch { Add-Log ('写入 hosts 失败：' + $_.Exception.Message) }
    } elseif ($active -ne $best['ip']) {
        $curSpeed = -1
        foreach ($r in $sync['results']) { if ($r['ip'] -eq $active) { $curSpeed = [int]$r['speedKBps']; break } }
        if ($curSpeed -lt 0 -or $curSpeed -lt $th -or $bSpeed -ge ($curSpeed * 1.3)) {
            try { Apply-HostsIp $best['ip'] '自动切换' } catch { Add-Log ('写入 hosts 失败：' + $_.Exception.Message) }
        } else {
            Add-Log ("当前节点仍达标（{0}），保持不动" -f (Fmt-Speed $curSpeed))
        }
    } else {
        Add-Log ("当前节点就是本轮最快（{0}），保持不变" -f (Fmt-Speed $bSpeed))
    }
}

# ---------------------------------------------------------------- drawing

function Draw-Bg($g) {
    $rect = New-Object Drawing.RectangleF(0, 0, $script:W, $script:H)
    $bg = New-Object Drawing.Drawing2D.LinearGradientBrush($rect, (Col '0d152a'), (Col '070b16'), ([float]90))
    $g.FillRectangle($bg, $rect); $bg.Dispose()
    foreach ($spec in @(@(-140, -180, 780, 500, 56, 189, 248, 46), @(($script:W - 620), -190, 820, 520, 167, 139, 250, 38))) {
        $p = New-Object Drawing.Drawing2D.GraphicsPath
        $p.AddEllipse([float]$spec[0], [float]$spec[1], [float]$spec[2], [float]$spec[3])
        $pb = New-Object Drawing.Drawing2D.PathGradientBrush($p)
        $pb.CenterColor = [Drawing.Color]::FromArgb([int]$spec[7], [int]$spec[4], [int]$spec[5], [int]$spec[6])
        $pb.SurroundColors = [Drawing.Color[]]@([Drawing.Color]::FromArgb(0, [int]$spec[4], [int]$spec[5], [int]$spec[6]))
        $g.FillPath($pb, $p); $pb.Dispose(); $p.Dispose()
    }
}

function Measure-W($g, [string]$s, $font) {
    return $g.MeasureString($s, $font).Width
}

function Draw-Header($g) {
    Grad-RR $g 24 16 42 42 12 $script:P.teal $script:P.sky 40
    Txt $g '♪' $script:F.logo $script:P.ink 24 15 42 42 'Center' 'Center'
    Txt $g 'DanceLink' $script:F.title $script:P.txt 78 12 300 26
    Txt $g 'VRChat 舞蹈房视频加速 · 自动优选 Cloudflare 节点 · 管理 hosts' $script:F.sub $script:P.muted 78 38 520 20

    # badges, right aligned
    $items = @()
    $isAdminOk = (Test-IsAdmin) -and -not $script:IsTestHosts
    if ($script:IsTestHosts) { $items += @{ t = '测试 hosts 模式'; on = $true; c = $script:P.sky } }
    elseif ($isAdminOk) { $items += @{ t = '管理员权限'; on = $true; c = $script:P.sky } }
    else { $items += @{ t = '非管理员 · 无法写 hosts'; on = $false; c = $script:P.warn } }
    if ($script:Cfg['autoScan']) { $items += @{ t = ('自动巡检 · 每 {0} 分钟' -f $script:Cfg['intervalMin']); on = $true; c = $script:P.teal } }
    else { $items += @{ t = '自动巡检已关闭'; on = $false; c = $script:P.warn } }
    if ($sync['activeIp']) { $items += @{ t = ('hosts 已指向 ' + $sync['activeIp']); on = $true; c = $script:P.teal } }
    else { $items += @{ t = 'hosts 未配置'; on = $false; c = $script:P.warn } }

    $right = [float]($script:W - 24)
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $it = $items[$i]
        $tw = Measure-W $g $it.t $script:F.small
        $w = [float]($tw + 34)
        $x = $right - $w
        if ($it.on) { Fill-RR $g $x 24 $w 26 13 22 $it.c; Stroke-RR $g $x 24 $w 26 13 90 $it.c }
        else { Fill-RR $g $x 24 $w 26 13 20 $it.c; Stroke-RR $g $x 24 $w 26 13 90 $it.c }
        Dot $g ($x + 14) 37 3.2 $it.c
        $tc = if ($it.on) { [Drawing.Color]::FromArgb(230, $script:P.txt.R, $script:P.txt.G, $script:P.txt.B) } else { $it.c }
        Txt $g $it.t $script:F.small $tc ($x + 22) 25 ($w - 28) 24
        $right = $x - 8
    }
}

function Draw-Stats($g) {
    $th = [int]$script:Cfg['thresholdKBps']
    $cards = @()
    # active
    if ($sync['activeIp']) { $cards += @{ l = '当前生效 IP'; v = [string]$sync['activeIp']; vs = 'statIp'; sub = ('写入于 ' + (Fmt-Short ([string]$sync['activeSince']))); vc = $script:P.teal; accent = $true } }
    else { $cards += @{ l = '当前生效 IP'; v = '未配置'; vs = 'statV'; sub = '点「立即测速并优选」自动写入'; vc = $script:P.txt; accent = $true } }
    # best
    $best = $sync['best']
    if ($best -and $best['ip']) {
        $sp = [int]$best['speedKBps']
        $vc = if ($sp -ge $th) { $script:P.ok } elseif ($sp -ge $th * 0.5) { $script:P.warn } else { $script:P.bad }
        $cards += @{ l = '最佳节点速度'; v = (Fmt-Speed $sp); vs = 'statV'; sub = ($best['ip'] + ' · ' + $(if (-not $best['ok']) { '失败' } elseif ($sp -ge $th) { '达标' } else { '低于阈值' })); vc = $vc; accent = $false }
    } else { $cards += @{ l = '最佳节点速度'; v = '—'; vs = 'statV'; sub = '等待测速'; vc = $script:P.txt; accent = $false } }
    # last scan
    $rs = @($sync['results'])
    $subT = if ($sync['lastScan']) { '共测试 ' + $rs.Count + ' 个节点' } else { '还没有测过' }
    if ($sync['lastError']) { $subT = '异常：' + [string]$sync['lastError'] }
    $cards += @{ l = '最近一次测速'; v = (Fmt-Short ([string]$sync['lastScan'])); vs = 'statV'; sub = $subT; vc = $script:P.txt; accent = $false }
    # next
    $nx = '—'; $nxSub = '自动巡检已关闭'
    if ($sync['scanning']) { $nx = '测速中' }
    elseif ($script:Cfg['autoScan']) {
        $due = $script:LastAuto.AddMinutes([int]$script:Cfg['intervalMin'])
        $left = [int][Math]::Max(0, ($due - (Get-Date)).TotalSeconds)
        $nx = Fmt-Count $left; $nxSub = '到点自动测速并切换'
    }
    $cards += @{ l = '下次自动巡检'; v = $nx; vs = 'statV'; sub = $nxSub; vc = $script:P.txt; accent = $false }

    $cw = 259; $gap = 12; $y = 74; $h = 92
    for ($i = 0; $i -lt 4; $i++) {
        $x = 24 + $i * ($cw + $gap)
        if ($cards[$i].accent) { Fill-RR $g $x $y $cw $h 16 26 $script:P.teal; Stroke-RR $g $x $y $cw $h 16 100 $script:P.teal }
        else { DayCard $g $x $y $cw $h 16 }
        Txt $g $cards[$i].l $script:F.statL $script:P.muted ($x + 16) ($y + 12) ($cw - 32) 18
        Txt $g $cards[$i].v $script:F[$cards[$i].vs] $cards[$i].vc ($x + 16) ($y + 30) ($cw - 32) 34
        Txt $g $cards[$i].sub $script:F.tiny $script:P.muted ($x + 16) ($y + 64) ($cw - 32) 18
    }
}

function Draw-ScanCard($g) {
    $x = 24; $y = 178; $w = 640; $h = 186
    DayCard $g $x $y $w $h 16
    CardTitle $g '节点测速' $script:P.sky ($x + 16) ($y + 12)
    Txt $g ('测试对象 ' + [string]$script:Cfg['testHost']) $script:F.tiny $script:P.muted ($x + 300) ($y + 10) 324 22 'Far'
    $scanning = [bool]$sync['scanning']
    $rs = @($sync['results'])
    $th = [int]$script:Cfg['thresholdKBps']

    # button
    $bx = $x + 16; $by = $y + 44; $bw = 176; $bh = 38
    $hov = ($script:hover -eq 'scan') -and -not $scanning
    if ($scanning) {
        Grad-RR $g $bx $by $bw $bh 10 ([Drawing.Color]::FromArgb(60, $script:P.teal.R, $script:P.teal.G, $script:P.teal.B)) ([Drawing.Color]::FromArgb(60, $script:P.sky.R, $script:P.sky.G, $script:P.sky.B)) 0
        Txt $g '测速中…' $script:F.btn ([Drawing.Color]::FromArgb(200, 255, 255, 255)) $bx $by $bw $bh 'Center' 'Center'
    } else {
        $c1 = if ($hov) { $script:P.teal } else { $script:P.teal }
        Grad-RR $g $bx $by $bw $bh 10 $c1 $script:P.sky 0
        if ($hov) { Fill-RR $g $bx $by $bw $bh 10 28 ([Drawing.Color]::White) }
        Txt $g '立即测速并优选' $script:F.btn $script:P.ink $bx $by $bw $bh 'Center' 'Center'
    }

    # progress
    $px = $x + 192 + 0; $px = 216; $py = $y + 58; $pw = 416; $ph = 10
    Fill-RR $g $px $py $pw $ph 5 20 ([Drawing.Color]::White)
    $pct = 0.0
    if ($scanning) { $tot = [int]$sync['total']; $dn = [int]$sync['done']; if ($tot -gt 0) { $pct = $dn / $tot } else { $pct = 0.04 }; if ($pct -lt 0.04) { $pct = 0.04 } }
    elseif ($rs.Count -gt 0) { $pct = 1.0 }
    if ($pct -gt 0) {
        $fw = [Math]::Max(10.0, $pw * [Math]::Min(1.0, $pct))
        if ($sync['phase'] -eq 'error') { Grad-RR $g $px $py $fw $ph 5 $script:P.bad ([Drawing.Color]::FromArgb(180, $script:P.bad.R, $script:P.bad.G, $script:P.bad.B)) 0 }
        else { Grad-RR $g $px $py $fw $ph 5 $script:P.teal $script:P.sky 0 }
    }

    # status line
    if ($scanning) {
        $phTxt = '正在测试候选节点'
        $phNote = ('每个节点下载 ' + [string][Math]::Round([int]$script:Cfg['testBytes'] / 1000000.0) + 'MB 测速')
        if ($sync['phase'] -eq 'latency') { $phTxt = '正在预筛候选节点延迟'; $phNote = '先筛低延迟节点，再下载实测' }
        elseif ($sync['phase'] -eq 'screening') { $phTxt = '正在初筛下载速度'; $phNote = '每个节点先试 600KB' }
        Txt $g ($phTxt + ('  {0} / {1}' -f $sync['done'], $sync['total'])) $script:F.small $script:P.txt $px ($y + 74) 260 18
        Txt $g $phNote $script:F.tiny $script:P.muted 420 ($y + 74) 212 18 'Far'
    } else {
        $best = $sync['best']
        if ($rs.Count -gt 0) {
            $okN = 0; foreach ($r in $rs) { if ($r['ok']) { $okN++ } }
            Txt $g ('测速完成 · 可用节点 {0} / {1}' -f $okN, $rs.Count) $script:F.small $script:P.txt $px ($y + 74) 250 18
            if ($best -and $best['ok'] -and [int]$best['speedKBps'] -ge $th) { Txt $g ('最佳 ' + $best['ip'] + ' · ' + (Fmt-Speed ([int]$best['speedKBps']))) $script:F.tiny $script:P.muted 430 ($y + 74) 202 18 'Far' }
            else { Txt $g '没有达到阈值的节点' $script:F.tiny $script:P.warn 430 ($y + 74) 202 18 'Far' }
        } else {
            Txt $g '空闲' $script:F.small $script:P.muted $px ($y + 74) 200 18
        }
    }

    # settings labels + dropdown placeholders (real ComboBox controls sit on top of the same rects)
    Txt $g '自动巡检间隔' $script:F.tiny $script:P.muted ($x + 16) ($y + 108) 130 16
    Txt $g '切换阈值' $script:F.tiny $script:P.muted ($x + 146) ($y + 108) 160 16
    Txt $g '自动巡检并切换' $script:F.tiny $script:P.muted ($x + 376) ($y + 108) 180 16

    foreach ($ph in @(
            @(($x + 16), ($y + 130), 118, ('每 ' + [string][int]$script:Cfg['intervalMin'] + ' 分钟')),
            @(($x + 146), ($y + 130), 148, (([string][int]$script:Cfg['thresholdKBps']) + ' KB/s')))) {
        $hx = [float]$ph[0]; $hy = [float]$ph[1]; $hw = [float]$ph[2]
        Fill-RR $g $hx $hy $hw 26 6 255 (Col '101a30')
        Stroke-RR $g $hx $hy $hw 26 6 46 ([Drawing.Color]::White)
        Txt $g ([string]$ph[3]) $script:F.small $script:P.txt ($hx + 9) ($hy + 1) ($hw - 28) 26 'Near' 'Center'
        Txt $g '▾' $script:F.small $script:P.muted ($hx + $hw - 22) ($hy + 1) 16 26 'Center' 'Center'
    }

    # toggle
    $tx = $x + 378; $ty = $y + 136
    $on = [bool]$script:Cfg['autoScan']
    if ($on) { Fill-RR $g $tx $ty 34 20 10 130 $script:P.teal } else { Fill-RR $g $tx $ty 34 20 10 40 ([Drawing.Color]::White) }
    if ($script:hover -eq 'auto') { Stroke-RR $g ($tx - 2) ($ty - 2) 38 24 12 90 $script:P.teal }
    $kx = if ($on) { $tx + 21 } else { $tx + 10 }
    $kc = if ($on) { [Drawing.Color]::White } else { Col 'cbd5e1' }
    Dot $g $kx ($ty + 10) 7 $kc
}

function Draw-Chart($g) {
    $x = 24; $y = 376; $w = 640; $h = 232
    DayCard $g $x $y $w $h 16
    CardTitle $g '候选节点实测速度' $script:P.teal ($x + 16) ($y + 12)
    $rs = @($sync['results'])
    $th = [int]$script:Cfg['thresholdKBps']
    if ($rs.Count -gt 0) {
        Txt $g ('按速度排序 · 阈值 ' + (Fmt-Speed $th) + ' · 共 ' + $rs.Count + ' 个') $script:F.tiny $script:P.muted ($x + 300) ($y + 10) 324 22 'Far'
    }
    if ($rs.Count -eq 0) {
        Txt $g '还没有测速结果，点上面的「立即测速并优选」' $script:F.small $script:P.muted $x ($y + 96) $w 24 'Center' 'Center'
        return
    }
    $top = @($rs | Select-Object -First 8)
    $max = 1; foreach ($r in $top) { $sp = [int]$r['speedKBps']; if ($sp -gt $max) { $max = $sp } }
    $activeIp = [string]$sync['activeIp']; $best = $sync['best']; $bestIp = ''
    if ($best) { $bestIp = [string]$best['ip'] }
    $rowH = 22.0; $y0 = $y + 40
    for ($i = 0; $i -lt $top.Count; $i++) {
        $r = $top[$i]; $ry = $y0 + $i * $rowH
        $sp = [int]$r['speedKBps']; $ok = [bool]$r['ok']
        $ip = [string]$r['ip']
        Txt $g ([string]($i + 1)) $script:F.monoS $script:P.dim ($x + 16) $ry 22 $rowH 'Far'
        Txt $g $ip $script:F.mono $script:P.ip ($x + 46) $ry 124 $rowH
        # track
        $bx = $x + 172; $by = $ry + 7; $bw = 248; $bhh = 8
        Fill-RR $g $bx $by $bw $bhh 4 16 ([Drawing.Color]::White)
        $ratio = 0.0
        if ($max -gt 0) { $ratio = $sp / $max }
        $fw = [Math]::Max(6.0, $bw * [Math]::Min(1.0, $ratio))
        if ($ok -and $sp -gt 0) {
            if ($ip -eq $activeIp) { Grad-RR $g $bx $by $fw $bhh 4 $script:P.ok $script:P.teal 0 }
            elseif ($sp -ge $th) { Grad-RR $g $bx $by $fw $bhh 4 ([Drawing.Color]::FromArgb(150, $script:P.teal.R, $script:P.teal.G, $script:P.teal.B)) $script:P.teal 0 }
            else { Grad-RR $g $bx $by $fw $bhh 4 ([Drawing.Color]::FromArgb(160, $script:P.warn.R, $script:P.warn.G, $script:P.warn.B)) $script:P.warn 0 }
        } else {
            Fill-RR $g $bx $by $fw $bhh 4 120 $script:P.bad
        }
        if ($ok) { Txt $g (Fmt-Speed $sp) $script:F.mono $script:P.txt ($x + 428) $ry 88 $rowH 'Far' }
        else { Txt $g ([string]$r['err']) $script:F.monoS $script:P.bad ($x + 416) $ry 100 $rowH 'Far' }
        # tag
        $tag = ''; $tagBg = $null; $tagC = $script:P.muted
        if ($ip -eq $activeIp) { $tag = '已生效'; $tagBg = @(40, $script:P.teal.R, $script:P.teal.G, $script:P.teal.B); $tagC = $script:P.teal }
        elseif ($ip -eq $bestIp) { $tag = '最快'; $tagBg = @(38, $script:P.sky.R, $script:P.sky.G, $script:P.sky.B); $tagC = $script:P.sky }
        elseif (-not $ok -or $sp -lt $th) { $tag = if ($ok) { '低于阈值' } else { '不可用' }; $tagBg = @(30, $script:P.warn.R, $script:P.warn.G, $script:P.warn.B); $tagC = $script:P.warn }
        if ($tag) {
            Fill-RR $g ($x + 548) ($ry + 3) 72 17 8 $tagBg[0] ([Drawing.Color]::FromArgb(255, $tagBg[1], $tagBg[2], $tagBg[3]))
            Txt $g $tag $script:F.tiny $tagC ($x + 548) ($ry + 2) 72 17 'Center' 'Center'
        }
    }
}

function Draw-VrCard($g, $v) {
    $x = 676; $y = 178; $w = 420; $h = 186
    DayCard $g $x $y $w $h 16
    CardTitle $g 'VRChat 播放状态' $script:P.violet ($x + 16) ($y + 12)

    $txt = '等待读取日志'; $cls = 'idle'; $dotC = $script:P.muted
    if (-not $v['available']) { $txt = '没找到 VRChat 日志' }
    elseif ($v.ContainsKey('running') -and -not $v['running']) { $txt = 'VRChat 未运行' }
    elseif ($v['status'] -eq 'playing') { $txt = '播放正常 · 进度在走'; $dotC = $script:P.ok }
    elseif ($v['status'] -eq 'stalled') { $txt = '又卡住了 · 进度不动'; $dotC = $script:P.bad }
    elseif ($v['time']) { $txt = '已结束 / 空闲' } else { $txt = '还没有播放记录' }

    # 日志目录选择（右上角小按钮）
    $customDir = [string]$script:Cfg['vrchatLogDir']
    $lbx = $x + 252; $lby = $y + 7
    Fill-RR $g $lbx $lby 92 24 6 10 ([Drawing.Color]::White); Stroke-RR $g $lbx $lby 92 24 6 40 ([Drawing.Color]::White)
    if ($script:hover -eq 'logdir') { Stroke-RR $g $lbx $lby 92 24 6 120 $script:P.teal }
    Txt $g '选择日志目录' $script:F.tiny $script:P.txt $lbx $lby 92 24 'Center' 'Center'
    if ($customDir) {
        Fill-RR $g ($lbx + 96) $lby 56 24 6 10 ([Drawing.Color]::White); Stroke-RR $g ($lbx + 96) $lby 56 24 6 40 ([Drawing.Color]::White)
        if ($script:hover -eq 'logdirAuto') { Stroke-RR $g ($lbx + 96) $lby 56 24 6 120 $script:P.teal }
        Txt $g '自动' $script:F.tiny $script:P.txt ($lbx + 96) $lby 56 24 'Center' 'Center'
    }
    Dot $g ($x + 24) ($y + 48) 4.2 $dotC
    Txt $g $txt $script:F.big $dotC ($x + 34) ($y + 36) 366 24

    if ($v['time']) {
        $curS = [double]$v['currentTime']
        Txt $g ('{0:F2}' -f $curS) $script:F.num $script:P.txt ($x + 16) ($y + 60) 184 42
        Txt $g '秒 · 画面当前进度' $script:F.tiny $script:P.muted ($x + 196) ($y + 72) 210 22
    } else {
        Txt $g '—' $script:F.num $script:P.dim ($x + 16) ($y + 60) 184 42
        Txt $g '秒 · 画面当前进度' $script:F.tiny $script:P.muted ($x + 196) ($y + 72) 210 22
    }

    $c1 = $x + 16; $c2 = $x + 214
    Txt $g '视频源' $script:F.tiny $script:P.muted $c1 ($y + 106) 180 14
    Txt $g $(if ($v['host']) { [string]$v['host'] } else { '—' }) $script:F.monoS $script:P.ip $c1 ($y + 120) 190 18
    Txt $g '世界时钟目标' $script:F.tiny $script:P.muted $c2 ($y + 106) 180 14
    if ($v['time']) { Txt $g ('已走到 {0:F1} 秒' -f [double]$v['target']) $script:F.monoS $script:P.ip $c2 ($y + 120) 190 18 }
    else { Txt $g '—' $script:F.monoS $script:P.ip $c2 ($y + 120) 190 18 }

    Txt $g '日志时间' $script:F.tiny $script:P.muted $c1 ($y + 140) 180 14
    Txt $g $(if ($v['time']) { (Fmt-Short ([string]$v['time'])) } else { '—' }) $script:F.monoS $script:P.ip $c1 ($y + 154) 190 18
    Txt $g '距今' $script:F.tiny $script:P.muted $c2 ($y + 140) 180 14
    $agoTxt = '—'
    if ($v['status'] -eq 'stalled') { $agoTxt = ('已停 ' + $v['stalledForSec'] + ' 秒') }
    elseif ($v['agoSec'] -ge 0) { $agoTxt = ($v['agoSec'].ToString() + ' 秒前更新') }
    Txt $g $agoTxt $script:F.monoS $script:P.ip $c2 ($y + 154) 190 18
}

function Draw-Logs($g) {
    $x = 676; $y = 378; $w = 420; $h = 230
    DayCard $g $x $y $w $h 16
    CardTitle $g '运行日志' $script:P.sky ($x + 16) ($y + 12)
    $lg = @($sync['log'])
    if ($lg.Count -eq 0 -or $null -eq $lg[0]) { Txt $g '—' $script:F.small $script:P.muted ($x + 16) ($y + 46) 300 20; return }
    $n = [Math]::Min(8, $lg.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $ly = $y + 40 + $i * 22
        Txt $g ([string]$lg[$i]['t']) $script:F.monoS $script:P.dim ($x + 16) $ly 58 18
        Txt $g ([string]$lg[$i]['m']) $script:F.tiny $script:P.msg ($x + 76) $ly 330 18
    }
}

function Draw-CacheCard($g) {
    $x = 24; $y = 620; $w = 1072; $h = 186
    DayCard $g $x $y $w $h 16
    CardTitle $g '视频缓存' $script:P.sky ($x + 16) ($y + 12)
    $mx = [int]$script:Cfg['cacheMax']
    $px = $x + 130; $py = $y + 8; $pw2 = 128; $ph2 = 26
    Fill-RR $g $px $py $pw2 $ph2 6 255 (Col '101a30'); Stroke-RR $g $px $py $pw2 $ph2 6 46 ([Drawing.Color]::White)
    Txt $g ('上限 ' + $mx + ' 首') $script:F.small $script:P.txt ($px + 9) ($py + 1) ($pw2 - 28) $ph2 'Near' 'Center'
    Txt $g '▾' $script:F.small $script:P.muted ($px + $pw2 - 22) ($py + 1) 16 $ph2 'Center' 'Center'
    $st = $script:cacheStats
    if ($script:cacheServerUp) {
        $meta = ('缓存服务 正常 · 已缓存 {0}/{1} 首 · 下载中 {2} · 占用 {3} MB · 本地命中 {4} 次' -f $st['done'], $mx, $st['dl'], [Math]::Round([double]$st['used'] / 1MB, 1), [int]$st['hits'])
    } else { $meta = '缓存服务 未启动（80 端口不可用或非管理员）' }
    Txt $g $meta $script:F.tiny $(if ($script:cacheServerUp) { $script:P.muted } else { $script:P.warn }) ($x + 276) ($y + 10) ($w - 276 - 16) 22 'Far'
    $rows = @($script:cacheView)
    if ($rows.Count -eq 0) {
        Txt $g '队列里出现下一首歌时会自动缓存到本地；轮到你时直接读本地缓存；退出软件自动清空缓存' $script:F.small $script:P.muted $x ($y + 92) $w 24 'Center' 'Center'
        return
    }
    $y0 = $y + 52; $rowH = 31
    for ($i = 0; $i -lt [Math]::Min(4, $rows.Count); $i++) {
        $r = $rows[$i]; $ry = $y0 + $i * $rowH
        $stt = [string]$r['state']; $col = $script:P.muted; $txt = ''; $pct = 0.0
        switch ($stt) {
            'playing' { $col = $script:P.ok; $pct = 1.0; $txt = '播放中 · 本地' }
            'done' { $col = $script:P.ok; $pct = 1.0; $txt = ('已缓存 {0} MB' -f [Math]::Round([double]$r['total'] / 1MB, 1)) }
            'downloading' {
                $col = $script:P.sky
                if ([double]$r['total'] -gt 0) { $pct = [double]$r['bytes'] / [double]$r['total'] }
                $spd = [int]$r['speed']
                $txt = ('{0}% · {1}/s' -f [int]($pct * 100), (Fmt-Speed $spd))
            }
            'resolving' { $col = $script:P.sky; $txt = '解析地址…' }
            'queued' { $col = $script:P.dim; $txt = '等待中' }
            'error' { $col = $script:P.bad; $txt = '失败' }
            default { $txt = $stt }
        }
        Dot $g ($x + 22) ($ry + 15) 4 $col
        $rid2 = [int]$r['id']
        $ridTxt = if ($rid2 -ge 2000000000) { 'Py#' + ($rid2 - 2000000000) } else { '#' + $rid2 }
        Txt $g $ridTxt $script:F.mono $script:P.ip ($x + 34) $ry 66 $rowH
        Txt $g ([string]$r['title']) $script:F.small $script:P.txt ($x + 104) $ry 478 $rowH
        $bx = $x + 590; $byy = $ry + 11; $bw = 236; $bhh = 8
        Fill-RR $g $bx $byy $bw $bhh 4 16 ([Drawing.Color]::White)
        if ($pct -gt 0) {
            $fw = [Math]::Max(6.0, $bw * [Math]::Min(1.0, $pct))
            if ($stt -eq 'done') { Grad-RR $g $bx $byy $fw $bhh 4 $script:P.ok $script:P.teal 0 } else { Grad-RR $g $bx $byy $fw $bhh 4 $script:P.teal $script:P.sky 0 }
        }
        Txt $g $txt $script:F.monoS $col ($x + 836) $ry 140 $rowH 'Far'
        $dx = $x + 994; $dy = $ry + 4; $dw = 62; $dh = 24
        $dhov = ($script:hover -eq ('cdel:' + $r['id']))
        Fill-RR $g $dx $dy $dw $dh 8 10 $script:P.bad; Stroke-RR $g $dx $dy $dw $dh 8 80 $script:P.bad
        if ($dhov) { Fill-RR $g $dx $dy $dw $dh 8 30 $script:P.bad }
        Txt $g '删除' $script:F.tiny $script:P.bad $dx $dy $dw $dh 'Center' 'Center'
    }
}

function Draw-Bottom($g) {
    $defs = @(
        @{ id = 'apply'; x = 24; w = 176; t = '手动应用最佳节点'; style = 'ghost' },
        @{ id = 'restore'; x = 212; w = 236; t = '恢复 hosts（清除记录）'; style = 'ghost' },
        @{ id = 'quit'; x = 460; w = 96; t = '退出程序'; style = 'danger' }
    )
    foreach ($d in $defs) {
        $bx = [float]$d.x; $by = 820; $bw = [float]$d.w; $bh = 38
        $hov = ($script:hover -eq $d.id)
        if ($d.style -eq 'danger') {
            Fill-RR $g $bx $by $bw $bh 10 12 $script:P.bad; Stroke-RR $g $bx $by $bw $bh 10 96 $script:P.bad
            if ($hov) { Fill-RR $g $bx $by $bw $bh 10 26 $script:P.bad }
            Txt $g $d.t $script:F.btnG $script:P.bad $bx $by $bw $bh 'Center' 'Center'
        } else {
            Fill-RR $g $bx $by $bw $bh 10 14 ([Drawing.Color]::White); Stroke-RR $g $bx $by $bw $bh 10 30 ([Drawing.Color]::White)
            if ($hov) { Stroke-RR $g $bx $by $bw $bh 10 120 $script:P.teal }
            Txt $g $d.t $script:F.btnG $script:P.txt $bx $by $bw $bh 'Center' 'Center'
        }
    }
    Txt $g '只改动 hosts 里的 DanceLink 标记块 · 写入前自动备份到 data\backups' $script:F.tiny $script:P.muted 590 820 506 38 'Far' 'Center'
}

function Draw-All($g) {
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $g.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    Draw-Bg $g
    Draw-Header $g
    Draw-Stats $g
    Draw-ScanCard $g
    Draw-Chart $g
    Draw-VrCard $g $script:Vr
    Draw-Logs $g
    Draw-CacheCard $g
    Draw-Bottom $g
    if ((Get-Date) -lt $script:toastUntil) {
        $tw = Measure-W $g $script:toastText $script:F.small
        $w = [float]($tw + 36); $tx = [float](($script:W - $w) / 2); $ty = 812
        Fill-RR $g $tx $ty $w 26 13 240 (Col '0f1a30'); Stroke-RR $g $tx $ty $w 26 13 70 ([Drawing.Color]::White)
        Txt $g $script:toastText $script:F.small $script:P.txt $tx $ty $w 26 'Center' 'Center'
    }
}

# ---------------------------------------------------------------- hits / interactions

# ---------------------------------------------------------------- dropdown controls (real WinForms ComboBox)

$script:suppressCombo = $false

function New-DarkCombo([int]$left, [int]$top, [int]$width) {
    $cb = New-Object Windows.Forms.ComboBox
    $cb.DropDownStyle = [Windows.Forms.ComboBoxStyle]::DropDownList
    $cb.FlatStyle = [Windows.Forms.FlatStyle]::Flat
    $cb.BackColor = (Col '101a30')
    $cb.ForeColor = $script:P.txt
    $cb.Font = New-Font 'Microsoft YaHei UI' 8.5
    $cb.DrawMode = [Windows.Forms.DrawMode]::OwnerDrawFixed
    $cb.ItemHeight = 18
    $cb.Location = New-Object Drawing.Point($left, $top)
    $cb.Width = $width
    $cb.Add_DrawItem({
            param($sender, $e)
            if ($e.Index -lt 0) { return }
            $isEdit = (($e.State -band [Windows.Forms.DrawItemState]::ComboBoxEdit) -ne 0)
            $isSel = (($e.State -band [Windows.Forms.DrawItemState]::Selected) -ne 0) -and -not $isEdit
            $bg = if ($isSel) { Col '1f3b61' } else { Col '101a30' }
            $fg = if ($isSel) { [Drawing.Color]::White } else { $script:P.txt }
            $b = New-Object Drawing.SolidBrush $bg
            $e.Graphics.FillRectangle($b, $e.Bounds); $b.Dispose()
            $sf = New-Object Drawing.StringFormat
            $sf.LineAlignment = [Drawing.StringAlignment]::Center
            $sf.Alignment = [Drawing.StringAlignment]::Near
            $sf.FormatFlags = [Drawing.StringFormatFlags]::NoWrap
            $sf.Trimming = [Drawing.StringTrimming]::EllipsisCharacter
            $tb = New-Object Drawing.SolidBrush $fg
            $e.Graphics.DrawString([string]$sender.Items[$e.Index], $e.Font, $tb, (New-Object Drawing.RectangleF(($e.Bounds.X + 4), $e.Bounds.Y, ($e.Bounds.Width - 6), $e.Bounds.Height)), $sf)
            $tb.Dispose(); $sf.Dispose()
        })
    return $cb
}

function Save-ComboSettings {
    try {
        $iv = [int]$script:ivals[$script:cbInterval.SelectedIndex]
        $tv = [int]$script:thvals[$script:cbThreshold.SelectedIndex]
        $cv = [int]$script:cachevals[$script:cbCache.SelectedIndex]
        $chg = @()
        if ($iv -ne [int]$script:Cfg['intervalMin']) { $script:Cfg['intervalMin'] = $iv; $script:LastAuto = Get-Date; $chg += ('自动巡检间隔 → 每 ' + $iv + ' 分钟') }
        if ($tv -ne [int]$script:Cfg['thresholdKBps']) { $script:Cfg['thresholdKBps'] = $tv; $chg += ('切换阈值 → ' + (Fmt-Speed $tv)) }
        if ($cv -ne [int]$script:Cfg['cacheMax']) { $script:Cfg['cacheMax'] = $cv; $chg += ('缓存上限 → ' + $cv + ' 首') }
        if ($chg.Count -gt 0) {
            Save-Config
            foreach ($c in $chg) { Add-Log $c }
            Show-Toast ($chg -join '；')
        }
    } catch { }
    Invalidate-Now
}

function Init-Combos {
    $script:suppressCombo = $true
    try {
        $script:cbInterval = New-DarkCombo 41 310 116
        $ivals = New-Object System.Collections.ArrayList
        foreach ($v in @(5, 10, 15, 20, 30, 60)) { [void]$ivals.Add($v); [void]$script:cbInterval.Items.Add(('每 ' + $v + ' 分钟')) }
        if (-not $ivals.Contains([int]$script:Cfg['intervalMin'])) { [void]$ivals.Add([int]$script:Cfg['intervalMin']); [void]$script:cbInterval.Items.Add(('每 ' + [string]$script:Cfg['intervalMin'] + ' 分钟')) }
        $script:cbInterval.SelectedIndex = $ivals.IndexOf([int]$script:Cfg['intervalMin'])
        $script:ivals = $ivals
        $script:cbInterval.Add_SelectedIndexChanged({ if (-not $script:suppressCombo) { Save-ComboSettings } })
        $script:canvas.Controls.Add($script:cbInterval)

        $script:cbThreshold = New-DarkCombo 171 310 146
        $thv = New-Object System.Collections.ArrayList
        foreach ($v in @(300, 600, 1000, 1600, 2400, 4000)) { [void]$thv.Add($v); [void]$script:cbThreshold.Items.Add(('' + $v + ' KB/s')) }
        if (-not $thv.Contains([int]$script:Cfg['thresholdKBps'])) { [void]$thv.Add([int]$script:Cfg['thresholdKBps']); [void]$script:cbThreshold.Items.Add(('' + [string]$script:Cfg['thresholdKBps'] + ' KB/s')) }
        $script:cbThreshold.SelectedIndex = $thv.IndexOf([int]$script:Cfg['thresholdKBps'])
        $script:thvals = $thv
        $script:cbThreshold.Add_SelectedIndexChanged({ if (-not $script:suppressCombo) { Save-ComboSettings } })
        $script:canvas.Controls.Add($script:cbThreshold)

        $script:cbCache = New-DarkCombo 155 629 126
        $cvals = New-Object System.Collections.ArrayList
        foreach ($v in @(1, 2, 3, 5, 10)) { [void]$cvals.Add($v); [void]$script:cbCache.Items.Add(('上限 ' + $v + ' 首')) }
        if (-not $cvals.Contains([int]$script:Cfg['cacheMax'])) { [void]$cvals.Add([int]$script:Cfg['cacheMax']); [void]$script:cbCache.Items.Add(('上限 ' + [string]$script:Cfg['cacheMax'] + ' 首')) }
        $script:cbCache.SelectedIndex = $cvals.IndexOf([int]$script:Cfg['cacheMax'])
        $script:cachevals = $cvals
        $script:cbCache.Add_SelectedIndexChanged({ if (-not $script:suppressCombo) { Save-ComboSettings } })
        $script:canvas.Controls.Add($script:cbCache)
    } catch { }
}

function Build-Hits {
    $script:hits = @(
        @{ id = 'scan'; r = (New-Object Drawing.RectangleF(40, 222, 176, 38)) },
        @{ id = 'auto'; r = (New-Object Drawing.RectangleF(370, 302, 180, 56)) },
        @{ id = 'logdir'; r = (New-Object Drawing.RectangleF(928, 185, 92, 24)) },
        @{ id = 'apply'; r = (New-Object Drawing.RectangleF(24, 820, 176, 38)) },
        @{ id = 'restore'; r = (New-Object Drawing.RectangleF(212, 820, 236, 38)) },
        @{ id = 'quit'; r = (New-Object Drawing.RectangleF(460, 820, 96, 38)) }
    )
    if ([string]$script:Cfg['vrchatLogDir']) { $script:hits += @{ id = 'logdirAuto'; r = (New-Object Drawing.RectangleF(1024, 185, 56, 24)) } }
    $rows = @($script:cacheView)
    for ($i = 0; $i -lt [Math]::Min(4, $rows.Count); $i++) {
        $rid = [int]$rows[$i]['id']
        $ry = 672 + $i * 31
        $script:hits += @{ id = ('cdel:' + $rid); r = (New-Object Drawing.RectangleF(1012, ($ry + 2), 72, 28)) }
    }
}
function Hit-Test($pt) {
    $px = [float]$pt.X; $py = [float]$pt.Y
    foreach ($h in $script:hits) { if ($h.r.Contains($px, $py)) { return $h.id } }
    return ''
}
function Cycle-Interval {
    $seq = @(5, 10, 15, 20, 30, 60)
    $cur = [int]$script:Cfg['intervalMin']
    $idx = 0; for ($i = 0; $i -lt $seq.Count; $i++) { if ($seq[$i] -le $cur) { $idx = $i } }
    $next = $seq[($idx + 1) % $seq.Count]
    if ($cur -gt 60) { $next = 5 }
    $script:Cfg['intervalMin'] = $next
    $script:LastAuto = Get-Date
    Save-Config
    Add-Log ('自动巡检间隔改为 每 ' + $next + ' 分钟')
    Show-Toast ('自动巡检间隔：每 ' + $next + ' 分钟')
}
function Do-Action([string]$id) {
    switch ($id) {
        'scan' { if (-not $sync['scanning']) { Start-ScanRunspace $true } }
        'auto' { $on = -not [bool]$script:Cfg['autoScan']; $script:Cfg['autoScan'] = $on; $script:Cfg['autoApply'] = $on; $script:LastAuto = Get-Date; Save-Config; Add-Log ('自动巡检并切换：' + $(if ($on) { '已开启' } else { '已关闭' })); Show-Toast ('自动巡检并切换：' + $(if ($on) { '开' } else { '关' })) }
        'apply' {
            $best = $sync['best']
            if ($null -eq $best -or -not $best['ip']) { Show-Toast '还没有测速结果，先点「立即测速并优选」'; return }
            try { Apply-HostsIp ([string]$best['ip']) '手动应用'; Show-Toast ('已应用 ' + $best['ip']) } catch { Show-Toast ('失败：' + $_.Exception.Message) }
        }
        'restore' {
            $r = [Windows.Forms.MessageBox]::Show($script:form, '确定清除 DanceLink 写入的 hosts 记录吗？（恢复成原来的 hosts）', 'DanceLink', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Question)
            if ($r -eq [Windows.Forms.DialogResult]::Yes) {
                try { Restore-Hosts; Show-Toast '已恢复 hosts' } catch { Show-Toast ('失败：' + $_.Exception.Message) }
            }
        }
        'quit' {
            $r = [Windows.Forms.MessageBox]::Show($script:form, '退出 DanceLink？（hosts 里已写入的记录会保留，可用「恢复 hosts」清除）', 'DanceLink', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Question)
            if ($r -eq [Windows.Forms.DialogResult]::Yes) { $sync['quit'] = $true; $script:form.Close() }
        }
        'cacheMax' { }
        'logdir' {
            try {
                $dlg = New-Object Windows.Forms.FolderBrowserDialog
                $dlg.Description = '选择 VRChat 日志目录（里面有 output_log_*.txt 的文件夹）'
                $dlg.ShowNewFolderButton = $false
                $curDir = Get-VrLogDir
                if (Test-Path -LiteralPath $curDir) { $dlg.SelectedPath = $curDir }
                if ($dlg.ShowDialog($script:form) -eq [Windows.Forms.DialogResult]::OK) {
                    $res2 = Resolve-VrLogDir $dlg.SelectedPath
                    $script:Cfg['vrchatLogDir'] = $res2
                    Save-Config
                    $script:LogSt.path = ''; $script:LogSt.pos = [int64]0; $script:LogSt.carry = (New-Object byte[] 0)
                    $script:lastLogRead = [datetime]::MinValue
                    Build-Hits
                    $script:Vr = Get-VrStatus
                    Add-Log ('VRChat 日志目录已设为：' + $res2)
                    Show-Toast '日志目录已更新'
                }
            } catch { Add-Log ('选择日志目录失败：' + $_.Exception.Message) }
        }
        'logdirAuto' {
            $script:Cfg['vrchatLogDir'] = ''
            Save-Config
            $script:LogSt.path = ''; $script:LogSt.pos = [int64]0; $script:LogSt.carry = (New-Object byte[] 0)
            $script:lastLogRead = [datetime]::MinValue
            Build-Hits
            $script:Vr = Get-VrStatus
            Add-Log 'VRChat 日志目录恢复为自动识别'
            Show-Toast '日志目录：自动识别'
        }
        default {
            if ($id -like 'cdel:*') {
                $sid2 = [int]($id.Substring(5))
                Remove-CacheItem $sid2
                $script:cacheView = @($script:cacheView | Where-Object { [int]$_['id'] -ne $sid2 })
                Add-Log ("已手动删除缓存 " + (Fmt-SongTag $sid2))
                Show-Toast ("已删除缓存 " + (Fmt-SongTag $sid2))
            }
        }
    }
    Invalidate-Now
}
function Get-Signature {
    $v = $script:Vr
    $nextSec = -1
    if ($script:Cfg['autoScan'] -and -not $sync['scanning']) {
        $due = $script:LastAuto.AddMinutes([int]$script:Cfg['intervalMin'])
        $nextSec = [int][Math]::Max(0, ($due - (Get-Date)).TotalSeconds)
    }
    $toast = ''
    if ((Get-Date) -lt $script:toastUntil) { $toast = $script:toastText }
    $lg0 = ''
    $lg = @($sync['log'])
    if ($lg.Count -gt 0 -and $null -ne $lg[0]) { $lg0 = [string]$lg[0]['t'] + [string]$lg[0]['m'] }
    $bestIp = ''
    if ($sync['best']) { $bestIp = [string]$sync['best']['ip'] }
    $cacheSig = ''
    foreach ($cr in @($script:cacheView)) { $cacheSig += ([string]$cr['id'] + ':' + [string]$cr['state'] + ':' + [string][int]([double]$cr['bytes'] / 262144) + ';') }
    $cacheSig += ('|' + $script:cacheStats['done'] + '|' + $script:cacheStats['dl'] + '|' + [string]$script:cacheServerUp + '|' + $script:cacheStats['hits'] + '|' + $script:cacheStats['used'])
    return (@($sync['scanning'], $sync['phase'], $sync['done'], $sync['total'], @($sync['results']).Count, $bestIp, $sync['activeIp'], $sync['activeSince'], $sync['lastScan'], $sync['lastError'], $lg0,
            $script:Cfg['intervalMin'], $script:Cfg['thresholdKBps'], $script:Cfg['autoScan'], $script:Cfg['vrchatLogDir'],
            $v['status'], $v['host'], $v['currentTime'], $v['target'], $v['time'], $v['stalledForSec'], $v['agoSec'],
            $nextSec, $script:hover, $toast, $script:IsTestHosts, (Test-IsAdmin), $cacheSig) -join '|')
}

# ---------------------------------------------------------------- video cache

$script:cacheSkip = @{}
$script:cacheRetry = @{}
$script:lastCacheErr = ''
$script:lastCacheErrAt = [datetime]::MinValue
$script:cacheStats = @{ used = 0; done = 0; dl = 0; hits = 0 }

function Fmt-SongTag([int]$id) {
    if ($id -ge 2000000000) { return ('PyPy#' + ($id - 2000000000)) }
    return ('#' + $id)
}

function Get-VrQueue {
    Update-LogState
    $stt = $script:LogSt
    # 当前所在舞蹈房决定用哪套队列：pypy = PyPyDance（id 为 2000000000+songNum）；否则 WannaDance
    $activeQ = if ($stt.qType -eq 'pypy') { @($stt.pQueue) } else { @($stt.queue) }
    $res = @{ currentId = 0; queue = $activeQ; lastPlayId = [int]$stt.lastPlay; lastPlayAgeSec = 999999; running = [bool]$script:vrRunning }
    try {
        if ($stt.playing) { $res.currentId = [int]$stt.curId }
        if ($stt.lastPlayTs) {
            try { $res['lastPlayAgeSec'] = [int]((Get-Date) - [datetime]::ParseExact($stt.lastPlayTs, 'yyyy.MM.dd HH:mm:ss', $null)).TotalSeconds } catch { }
        }
    } catch { }
    return $res
}

function Start-CacheServer {
    if ($script:CachePS) { return $script:cacheServerUp }
    try {
        $script:CacheRS = [runspacefactory]::CreateRunspace(); $script:CacheRS.Open()
        $script:CachePS = [powershell]::Create(); $script:CachePS.Runspace = $script:CacheRS
        [void]$script:CachePS.AddCommand((Join-Path $script:Root 'cache-server.ps1')).AddArgument($script:DataDir).AddArgument(80)
        $script:CacheHandle = $script:CachePS.BeginInvoke()
        $sf = Join-Path $script:CacheDir 'server.status'
        for ($i = 0; $i -lt 30; $i++) {
            if (Test-Path -LiteralPath $sf) { $script:cacheServerUp = $true; break }
            if ($script:CacheHandle.IsCompleted) { break }
            Start-Sleep -Milliseconds 100
        }
        if (-not $script:cacheServerUp) { Add-Log '缓存服务未能在 80 端口启动（可能被占用或权限不足），本次不启用本地缓存' }
    } catch {
        Add-Log ('缓存服务启动异常：' + $_.Exception.Message)
    }
    return $script:cacheServerUp
}

function Stop-CacheAll {
    try {
        if (Test-Path -LiteralPath $script:CacheDir) {
            [IO.File]::WriteAllText((Join-Path $script:CacheDir 'server.stop'), '1')
            foreach ($id in @($script:dlJobs.Keys)) { try { [IO.File]::WriteAllText((Join-Path $script:CacheDir ("cancel_$id.flag")), '1') } catch { } }
            Start-Sleep -Milliseconds 400
            try {
                foreach ($id in @($script:dlJobs.Keys)) { $j = $script:dlJobs[$id]; try { [void]$j.PS.EndInvoke($j.Handle) } catch { }; try { $j.PS.Dispose(); $j.RS.Close(); $j.RS.Dispose() } catch { } }
                $script:dlJobs.Clear()
            } catch { }
            try { $script:CachePS.Dispose(); $script:CacheRS.Close() } catch { }
            $script:CachePS = $null; $script:CacheRS = $null; $script:CacheHandle = $null; $script:cacheServerUp = $false
            try { Remove-Item -LiteralPath $script:CacheDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    } catch { }
}

function Start-CacheDL([int]$id, [string]$title) {
    try {
        $up = ''
        $uf = Join-Path $script:CacheDir 'upstream.txt'
        if (Test-Path -LiteralPath $uf) { $up = ((Get-Content -LiteralPath $uf -ErrorAction SilentlyContinue) -join ',') }
        $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
        $ps = [powershell]::Create(); $ps.Runspace = $rs
        $src = if ($id -ge 2000000000) { 'pypy' } else { 'udon' }
        [void]$ps.AddCommand((Join-Path $script:Root 'cache-dl.ps1')).AddArgument($id).AddArgument($title).AddArgument($script:DataDir).AddArgument($up).AddArgument($src)
        $h = $ps.BeginInvoke()
        $script:dlJobs[$id] = @{ PS = $ps; RS = $rs; Handle = $h }
        Add-Log ("开始缓存：{0} {1}" -f (Fmt-SongTag $id), $title)
    } catch { Add-Log ('启动缓存下载失败：' + $_.Exception.Message) }
}

function Remove-CacheItem([int]$id) {
    try {
        $script:cacheSkip[$id] = 1
        [IO.File]::WriteAllText((Join-Path $script:CacheDir ("cancel_$id.flag")), '1')
        $sf = Join-Path $script:CacheDir ("status_$id.json")
        if (Test-Path -LiteralPath $sf) {
            try {
                $j = [IO.File]::ReadAllText($sf, [Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($j.file) { $fp = Join-Path $script:CacheDir ([string]$j.file); if (Test-Path -LiteralPath $fp) { Remove-Item -LiteralPath $fp -Force -ErrorAction SilentlyContinue } }
            } catch { }
            Remove-Item -LiteralPath $sf -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Update-Cache {
    try {
        if (-not $script:cacheServerUp) { $script:cacheView = @(); return }
        if (-not (Test-Path -LiteralPath $script:CacheDir)) { return }
        $q = Get-VrQueue
        $st = @{}
        foreach ($f in [IO.Directory]::GetFiles($script:CacheDir, 'status_*.json')) {
            try {
                $j = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) | ConvertFrom-Json
                $sid = [int]$j.id
                $st[$sid] = @{ id = $sid; title = [string]$j.title; state = [string]$j.state; bytes = [int64]$j.bytes; total = [int64]$j.total; err = [string]$j.err; file = [string]$j.file; speed = [int]$j.speedKBps }
            } catch { }
        }
        foreach ($id in @($script:dlJobs.Keys)) {
            $job = $script:dlJobs[$id]
            if ($job.Handle.IsCompleted) {
                try { [void]$job.PS.EndInvoke($job.Handle) } catch { }
                try { $job.PS.Dispose(); $job.RS.Close(); $job.RS.Dispose() } catch { }
                $script:dlJobs.Remove($id)
                $s2 = if ($st.ContainsKey([int]$id)) { $st[[int]$id] } else { $null }
                if ($s2) {
                    if ($s2.state -eq 'done') { Add-Log ("缓存完成：{0} {1}（{2} MB）" -f (Fmt-SongTag ([int]$id)), $s2.title, [Math]::Round($s2.total / 1MB, 1)) }
                    elseif ($s2.state -ne 'cancelled') { Add-Log ("缓存失败：{0} {1}" -f (Fmt-SongTag ([int]$id)), $s2.err) }
                }
            }
        }
        foreach ($id in @($st.Keys)) {
            if ($st[$id].state -eq 'cancelled') { Remove-Item -LiteralPath (Join-Path $script:CacheDir ("status_$id.json")) -Force -ErrorAction SilentlyContinue; $st.Remove($id) }
        }
        if (-not $q['running']) {
            # VRChat 已关闭/未启动：旧日志里的队列不算数 —— 停止预下载、清空列表，但不删已缓存文件（下次进房还能直接用）
            foreach ($id in @($script:dlJobs.Keys)) {
                try { [IO.File]::WriteAllText((Join-Path $script:CacheDir ("cancel_$id.flag")), '1') } catch { }
            }
            $script:cacheView = @()
            $used0 = 0; $done0 = 0
            foreach ($v in $st.Values) { if ($v.state -eq 'done') { $done0++; $used0 += [int64]$v.total } }
            $hits0 = 0
            try { $uf0 = Join-Path $script:CacheDir 'used.log'; if (Test-Path -LiteralPath $uf0) { $hits0 = @([IO.File]::ReadAllLines($uf0)).Count } } catch { }
            $script:cacheStats = @{ used = $used0; done = $done0; dl = @($script:dlJobs.Keys).Count; hits = $hits0 }
            return
        }
        $max = [Math]::Max(1, [Math]::Min(20, [int]$script:Cfg['cacheMax']))
        $queueIds = @(); foreach ($it in @($q.queue)) { $queueIds += [int]$it.id }
        $protect = @($queueIds | Select-Object -First $max)
        if ($q.currentId -gt 0) { $protect += [int]$q.currentId }
        # the song that just got popped from the queue is now PLAYING -> must never be evicted while it plays
        $lp = [int]$q['lastPlayId']
        if ($lp -gt 0 -and (([int]$q['lastPlayAgeSec'] -lt 90) -or [bool]$script:Vr['inSession'])) { $protect += $lp }
        # evict cache entries that are no longer part of the queue (already played / removed) - never touch queued or playing ones
        foreach ($id in @($st.Keys)) {
            if ($protect -contains [int]$id) { continue }
            if ($script:dlJobs.ContainsKey([int]$id)) { continue }
            if ($st[$id].file) {
                $fp = Join-Path $script:CacheDir ($st[$id].file)
                if (Test-Path -LiteralPath $fp) { Remove-Item -LiteralPath $fp -Force -ErrorAction SilentlyContinue }
            }
            Remove-Item -LiteralPath (Join-Path $script:CacheDir ("status_$id.json")) -Force -ErrorAction SilentlyContinue
            $st.Remove($id)
        }
        foreach ($k in @($script:cacheSkip.Keys)) { if (-not ($protect -contains [int]$k)) { $script:cacheSkip.Remove($k); $script:cacheRetry.Remove([int]$k) } }
        # prefetch plan: first $max songs of the queue
        $want = @()
        $curNow = [int]$q['currentId']
        foreach ($it in @($q.queue)) {
            if ($script:cacheSkip.ContainsKey([int]$it.id)) { continue }
            if ($curNow -gt 0 -and [int]$it.id -eq $curNow) { continue }   # 正在播的歌不用再预下载（PyPyDance 队列会把当前曲放第一项）
            if ($want.Count -lt $max) { $want += $it }
        }
        $activeDl = 0
        foreach ($v in $st.Values) { if ($v.state -eq 'downloading' -or $v.state -eq 'resolving') { $activeDl++ } }
        foreach ($w in $want) {
            $sid = [int]$w.id
            if ($st.ContainsKey($sid) -and $st[$sid].state -eq 'error') {
                # allow ONE automatic retry for a failed song that is still next in queue
                $rc = 0; if ($script:cacheRetry.ContainsKey($sid)) { $rc = [int]$script:cacheRetry[$sid] }
                if ($rc -lt 1) {
                    $script:cacheRetry[$sid] = $rc + 1
                    Remove-Item -LiteralPath (Join-Path $script:CacheDir ("status_$sid.json")) -Force -ErrorAction SilentlyContinue
                    $st.Remove($sid)
                }
            }
            if ($st.ContainsKey($sid) -or $script:dlJobs.ContainsKey($sid) -or $script:cacheSkip.ContainsKey($sid)) { continue }
            if ($activeDl -ge 1) { break }
            Start-CacheDL $sid $w.title
            $activeDl++
        }
        # view rows（$shown 必须是哈希表；之前误写为 @() 数组，导致有队列时这里抛异常、整段刷新被跳过 → 列表一直空白）
        $rows = @(); $shown = @{}
        try {
            if ($lp -gt 0 -and $st.ContainsKey($lp)) {
                $e0 = $st[$lp]
                $shown[$lp] = 1
                $rows += @{ id = $lp; title = $e0.title; state = $(if ($e0.state -eq 'done') { 'playing' } else { [string]$e0.state }); bytes = $e0.bytes; total = $e0.total; speed = [int]$e0.speed }
            }
            foreach ($it in @($q.queue)) {
                $sid = [int]$it.id
                if ($script:cacheSkip.ContainsKey($sid)) { continue }
                if ($shown.ContainsKey($sid)) { continue }
                $shown[$sid] = 1
                if ($rows.Count -ge 4) { break }
                $e = if ($st.ContainsKey($sid)) { $st[$sid] } else { $null }
                $rows += @{ id = $sid; title = [string]$it.title; state = $(if ($e) { [string]$e.state } else { 'queued' }); bytes = $(if ($e) { [int64]$e.bytes } else { [int64]0 }); total = $(if ($e) { [int64]$e.total } else { [int64]0 }); speed = $(if ($e) { [int]$e.speed } else { 0 }) }
            }
            if ($rows.Count -eq 0) {
                foreach ($id in @($st.Keys)) {
                    if ($rows.Count -ge 4) { break }
                    $e = $st[$id]
                    $rows += @{ id = [int]$id; title = $e.title; state = [string]$e.state; bytes = $e.bytes; total = $e.total; speed = [int]$e.speed }
                }
            }
        } catch { }
        $script:cacheView = $rows
        $used = 0; $doneN = 0; $dlN = 0
        foreach ($v in $st.Values) {
            if ($v.state -eq 'done') { $doneN++; $used += $v.total }
            elseif ($v.state -eq 'downloading' -or $v.state -eq 'resolving') { $dlN++ }
        }
        $hitsN = 0
        try { $uf2 = Join-Path $script:CacheDir 'used.log'; if (Test-Path -LiteralPath $uf2) { $hitsN = @([IO.File]::ReadAllLines($uf2)).Count } } catch { }
        $script:cacheStats = @{ used = $used; done = $doneN; dl = $dlN; hits = $hitsN }
    } catch {
        try {
            $emsg = $_.Exception.Message
            if ($emsg -ne $script:lastCacheErr -or ((Get-Date) - $script:lastCacheErrAt).TotalSeconds -gt 120) {
                $script:lastCacheErr = $emsg; $script:lastCacheErrAt = Get-Date
                Add-Log ('缓存面板刷新异常：' + $emsg)
            }
        } catch { }
    }
}

# ---------------------------------------------------------------- boot

$script:Cfg = Load-Config

# single instance
if (-not $Shot -and -not $Demo -and -not $SelfTest -and -not $Probe) {
    $created = $false
    $script:Mutex = New-Object System.Threading.Mutex($true, 'DanceLink_Client_SingleInstance', [ref]$created)
    if (-not $created) { exit 0 }
}

# elevate when needed (skipped in Shot/Demo/test-hosts modes)
if (-not $Shot -and -not $Demo -and -not $SelfTest -and -not $Probe -and -not $script:IsTestHosts -and -not (Test-IsAdmin) -and -not $Elevated) {
    try {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $PSCommandPath + '"'), '-Elevated')
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -WindowStyle Hidden | Out-Null
        exit 0
    } catch { }
}

$script:sync = [hashtable]::Synchronized(@{
        scanning = $false; phase = 'idle'; done = 0; total = 0; results = @(); best = $null
        lastScan = ''; lastError = ''; defaultKBps = 0; activeIp = ''; activeSince = ''; log = @(); quit = $false
    })
$sync = $script:sync
$sync['activeIp'] = Get-ActiveIpFromHosts
if ($sync['activeIp']) {
    $script:routeWatch[[string]$sync['activeIp']] = 1
    try { Ensure-DirectRoute ([string]$sync['activeIp']) } catch { }
    # 旧版本把 api.vrchat.cloud / api.vrchat.com 也映射到了舞蹈节点：真实地址是 104.18.26.36/27.36，
    # 写死到 104.17.x 会导致 VRChat 登录态被拒（401 Missing Credentials）且奇游加速不到；启动时自动清掉。
    try {
        if ((Read-HostsRaw) -match 'api\.vrchat\.(cloud|com)') {
            Apply-HostsIp ([string]$sync['activeIp']) '移除 VRChat 官方域名映射'
        }
    } catch { }
}
if ($sync['activeIp'] -and (Test-Path -LiteralPath $script:StatePath)) {
    try { $sj = [IO.File]::ReadAllText($script:StatePath, [Text.Encoding]::UTF8) | ConvertFrom-Json; if ($sj.activeIp -eq $sync['activeIp']) { $sync['activeSince'] = [string]$sj.activeSince } } catch { }
}
if (Test-Path -LiteralPath $script:LastScanFile) {
    try {
        $lj = [IO.File]::ReadAllText($script:LastScanFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($lj.time) { $sync['lastScan'] = [string]$lj.time }
        if ($lj.results) { $sync['results'] = @($lj.results | ForEach-Object { @{ ip = [string]$_.ip; speedKBps = [int]$_.speedKBps; ok = [bool]$_.ok; err = [string]$_.err; ms = [int]$_.ms } }) }
        if ($lj.best) { $sync['best'] = @{ ip = [string]$lj.best.ip; speedKBps = [int]$lj.best.speedKBps; ok = [bool]$lj.best.ok; err = [string]$lj.best.err; ms = [int]$lj.best.ms } }
        if ($null -ne $lj.defKBps) { $sync['defaultKBps'] = [int]$lj.defKBps }
    } catch { }
}

# local video cache (cache server on port 80 + hosts -> play.udon.dance maps to 127.0.0.1)
if (-not $Shot -and -not $Probe -and -not $SelfTest) {
    try {
        if (Test-Path -LiteralPath $script:CacheDir) { Remove-Item -LiteralPath $script:CacheDir -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $script:CacheDir -Force | Out-Null
        $srvOk = Start-CacheServer
        if ($srvOk) {
            Update-Upstream ([string]$sync['activeIp'])
            $bootIp = [string]$sync['activeIp']
            if (-not $bootIp -and $sync['best'] -and $sync['best']['ok'] -and [int]$sync['best']['speedKBps'] -ge [int]$script:Cfg['thresholdKBps']) { $bootIp = [string]$sync['best']['ip'] }
            if ($bootIp) {
                try { Apply-HostsIp $bootIp '启动' } catch { Add-Log ('启动写入 hosts 失败：' + $_.Exception.Message) }
            } else {
                # 首次使用 / 没有本机有效的测速记录：不写死任何 IP（不同宽带最优节点不一样），
                # 窗口出现后立刻自动跑一轮测速，达标才写 hosts。
                $script:LastAuto = Get-Date
                $script:needFirstScan = $true
                Add-Log '尚无可用的测速结果：窗口打开后自动开始首轮测速，达标后再写入 hosts'
            }
        }
    } catch { }
}

if ($Demo) {
    $sync['results'] = @(
        @{ ip = '104.17.208.240'; speedKBps = 6310; ok = $true; err = ''; ms = 320 },
        @{ ip = '104.17.209.240'; speedKBps = 2489; ok = $true; err = ''; ms = 610 },
        @{ ip = '104.18.42.50'; speedKBps = 2376; ok = $true; err = ''; ms = 840 },
        @{ ip = '104.17.208.230'; speedKBps = 997; ok = $true; err = ''; ms = 1500 },
        @{ ip = '104.17.208.13'; speedKBps = 748; ok = $true; err = ''; ms = 1900 },
        @{ ip = '104.18.40.250'; speedKBps = 684; ok = $true; err = ''; ms = 2200 },
        @{ ip = '104.17.208.250'; speedKBps = 242; ok = $true; err = ''; ms = 3200 },
        @{ ip = '104.20.20.68'; speedKBps = 112; ok = $true; err = ''; ms = 6000 },
        @{ ip = '104.21.84.19'; speedKBps = 115; ok = $true; err = ''; ms = 5900 },
        @{ ip = '172.66.157.15'; speedKBps = 81; ok = $true; err = ''; ms = 6000 }
    )
    $sync['best'] = @{ ip = '104.17.208.240'; speedKBps = 6310; ok = $true; err = ''; ms = 320 }
    $sync['lastScan'] = '2026-12-17 19:31:40'
    $sync['activeIp'] = '104.17.208.240'
    $sync['activeSince'] = '2026-12-17 19:20:35'
    $sync['log'] = @(
        @{ t = '19:31:42'; m = '已把 hosts 指向 104.17.208.240（自动切换）' },
        @{ t = '19:31:40'; m = '本轮最快：104.17.208.240  6.2 MB/s' },
        @{ t = '19:31:39'; m = '开始测速：并发测试候选节点…' },
        @{ t = '19:20:35'; m = '已把 hosts 指向 104.17.208.240（自动应用）' },
        @{ t = '19:20:31'; m = '本轮最快：104.17.208.240  6.2 MB/s' },
        @{ t = '19:20:31'; m = '开始测速：并发测试候选节点…' },
        @{ t = '19:20:05'; m = 'DanceLink 已启动；管理员权限：是' },
        @{ t = '19:20:05'; m = '自动巡检已开启：每 15 分钟测速，阈值 1.2 MB/s' }
    )
    $script:Vr = @{ available = $true; running = $true; status = 'playing'; host = 'http://play.udon.dance'; currentTime = 12.42; target = 12.62; time = '2026.12.17 19:31:54'; stalledForSec = 0; agoSec = 4 }
    $script:LastAuto = (Get-Date).AddMinutes(-11)
    $script:cacheServerUp = $true
    $script:cacheStats = @{ used = 46123 * 1024; done = 1; dl = 1 }
    $script:cacheView = @(
        @{ id = 8534; title = "8534. I'll Be There - Jin | Golfy"; state = 'downloading'; bytes = 19400000; total = 31500000 },
        @{ id = 11318; title = '11318. Mi Chico - JP Dj Goja & Jason Derulo & Melody | Golfy'; state = 'queued'; bytes = 0; total = 0 }
    )
}
elseif (-not $Shot) {
    $script:Vr = Get-VrStatus
    $script:lastVrCheck = Get-Date
}

if ($Probe) {
    Write-Output ((Get-VrStatus) | ConvertTo-Json -Compress)
    Write-Output ((Get-VrQueue) | ConvertTo-Json -Compress -Depth 5)
    exit 0
}

if ($SelfTest) {
    & (Join-Path $script:Root 'scan.ps1') -State $sync -Cfg $script:Cfg -DataDir $script:DataDir
    $best = $sync['best']
    $summary = @{ error = [string]$sync['lastError']; count = @($sync['results']).Count; best = $best; isAdmin = (Test-IsAdmin); testHosts = $script:IsTestHosts }
    if ($best -and $script:IsTestHosts) {
        try {
            Apply-HostsIp ([string]$best['ip']) '自测'
            $summary['hostsAfterApply'] = (Read-HostsRaw)
            $ag = @()
            foreach ($r in @($sync['results'])) { if ($r['ip'] -eq $sync['activeIp']) { $ag = $r } }
            Restore-Hosts
            $summary['hostsAfterRestore'] = (Read-HostsRaw)
            $summary['logTop'] = @($sync['log'] | Select-Object -First 4 | ForEach-Object { $_['m'] })
        } catch { $summary['hostsError'] = $_.Exception.Message }
    }
    $summary | ConvertTo-Json -Depth 5
    exit 0
}

if ($Shot) {
    Build-Hits
    $bmp = New-Object Drawing.Bitmap($script:W, $script:H)
    $g = [Drawing.Graphics]::FromImage($bmp)
    Draw-All $g
    $g.Dispose()
    if (-not $ShotPath) { $ShotPath = Join-Path $script:DataDir 'preview.png' }
    $bmp.Save($ShotPath, [Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    exit 0
}

if (-not $Demo) { Add-Log ("DanceLink 已启动；管理员权限：" + $(if (Test-IsAdmin) { '是' } else { '否' }) + '；源：' + [string]$script:Cfg['testHost']) }
if (-not $Demo -and $sync['activeIp']) { Add-Log ('当前 hosts 指向 ' + $sync['activeIp']) }
if (-not $Demo -and $script:Cfg['autoScan']) { Add-Log ('自动巡检已开启：每 ' + $script:Cfg['intervalMin'] + ' 分钟测速，阈值 ' + (Fmt-Speed ([int]$script:Cfg['thresholdKBps']))) }

# ---------------------------------------------------------------- form

$form = New-Object Windows.Forms.Form
$script:form = $form
$form.Text = 'DanceLink · VRChat 舞蹈房视频加速'
$form.ClientSize = New-Object Drawing.Size($script:W, $script:H)
$form.FormBorderStyle = [Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.StartPosition = [Windows.Forms.FormStartPosition]::CenterScreen
$form.BackColor = Col '070b16'
$form.Icon = $null

$canvas = New-Object Windows.Forms.Panel
$script:canvas = $canvas
$canvas.Dock = [Windows.Forms.DockStyle]::Fill
$canvas.BackColor = Col '070b16'
$doubleProp = [Windows.Forms.Control].GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic')
if ($doubleProp) { $doubleProp.SetValue($canvas, $true, $null) }

$canvas.Add_Paint({ param($sender, $e) Draw-All $e.Graphics })
$canvas.Add_MouseMove({
        param($sender, $e)
        $id = Hit-Test $e.Location
        if ($id -ne $script:hover) { $script:hover = $id; $script:canvas.Cursor = $(if ($id) { [Windows.Forms.Cursors]::Hand } else { [Windows.Forms.Cursors]::Default }); $script:canvas.Invalidate() }
    })
$canvas.Add_MouseLeave({ if ($script:hover) { $script:hover = ''; $script:canvas.Invalidate() } })
$canvas.Add_MouseDown({
        param($sender, $e)
        if ($e.Button -ne [Windows.Forms.MouseButtons]::Left) { return }
        $id = Hit-Test $e.Location
        if ($id) { Do-Action $id }
    })

$form.Controls.Add($canvas)

$script:timer = New-Object Windows.Forms.Timer
$script:timer.Interval = 250
$script:timer.Add_Tick({
        $now = Get-Date
        try {
            if ($script:ScanHandle -and $script:ScanHandle.IsCompleted) { Complete-Scan }
            if ($script:Cfg['autoScan'] -and -not $sync['scanning'] -and -not $sync['quit']) {
                if ([bool]$script:Vr['inSession']) {
                    # 正在放视频：巡检让路，倒计时顺延，绝不打扰当前播放
                    $script:LastAuto = $now
                }
                elseif (($now - $script:LastAuto).TotalMinutes -ge [int]$script:Cfg['intervalMin']) {
                    Add-Log '到达自动巡检时间，开始新一轮测速'
                    Start-ScanRunspace
                }
            }
            if (($now - $script:lastVrCheck).TotalSeconds -ge 1.2) {
                $script:lastVrCheck = $now
                $script:Vr = Get-VrStatus
            }
            if (($now - $script:lastCacheTick).TotalSeconds -ge 0.5) {
                $script:lastCacheTick = $now
                if ($script:cacheServerUp) { Update-Cache; Build-Hits }
            }
            if (($now - $script:lastRouteCheck).TotalSeconds -ge 3) {
                $script:lastRouteCheck = $now
                # 加速器中途开启时会给虚拟网卡补路由（覆盖 Cloudflare 网段）；定期复核，必要时补 /32 直连路由
                foreach ($rip in @($script:routeWatch.Keys)) { try { Ensure-DirectRoute ([string]$rip) } catch { } }
            }
            $sig = Get-Signature
            if ($sig -ne $script:lastSig) { $script:lastSig = $sig; $script:canvas.Invalidate() }
        } catch { }
    })

$form.Add_Shown({
        Build-Hits
        Init-Combos
        $script:timer.Start()
        $script:canvas.Invalidate()
        if ($script:needFirstScan) {
            $script:needFirstScan = $false
            try { Start-ScanRunspace $true } catch { }
        }
    })
$form.Add_FormClosing({
        try { $script:timer.Stop() } catch { }
        $sync['quit'] = $true
        try { Stop-CacheAll } catch { }
        try { if ((Test-IsAdmin) -and -not $script:IsTestHosts) { Restore-Hosts } } catch { }
        try { Clear-DirectRoutes } catch { }
    })

[void]$form.ShowDialog()
