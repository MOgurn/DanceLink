param(
    [Parameter(Mandatory = $true)][string]$SongId,
    [string]$Title = '',
    [Parameter(Mandatory = $true)][string]$DataDir,
    [string]$Upstreams = '',
    [string]$Source = 'udon'
)

# DanceLink cache download worker (one runspace per song).
# Source=udon : WannaDance  api.udon.dance/Api/Songs/play?id=N         -> play.udon.dance/files/...
# Source=pypy : PyPyDance   api.pypy.dance/video?id=N                  -> cdn.pypy.dance/<videoId>.mp4
#               (PyPyDance 歌曲用内部编号 2000000000+songNum，避免和 WannaDance 的歌曲编号撞车)
# 1. asks the song API (udon / pypy) for the real file URL
# 2. probes candidate edge IPs (512KB range), picks the fastest
# 3. downloads with 4 parallel Range connections (much faster than one connection on throttled lines)
# 4. reports progress + speed via data\cache\status_<id>.json

$ErrorActionPreference = 'Stop'
$cacheDir = Join-Path $DataDir 'cache'
if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null }
$statusPath = Join-Path $cacheDir ("status_$SongId.json")
$tmpPath = $statusPath + '.tmp'
$cancelFlag = Join-Path $cacheDir ("cancel_$SongId.flag")

function Save-Status([string]$state, [int64]$bytes, [int64]$total, [string]$err = '', [string]$name = '', [int]$speedKBps = 0) {
    try {
        $o = @{ id = [int]$SongId; title = $Title; state = $state; bytes = $bytes; total = $total; err = $err; file = $name; speedKBps = $speedKBps; updated = (Get-Date).ToString('HH:mm:ss') } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($tmpPath, $o, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmpPath -Destination $statusPath -Force
    } catch { }
}

try {
    Save-Status 'resolving' 0 0
    # ---- 来源（udon = WannaDance；pypy = PyPyDance）----
    $src = ([string]$Source).Trim().ToLower()
    if ($src -eq 'pypy') {
        $realId = $SongId - 2000000000
        if ($realId -le 0) { $realId = $SongId }
        $apiHost = 'api.pypy.dance'
        $resolvePath = "/video?id=$realId"
        $mediaHost = 'cdn.pypy.dance'
    } else {
        $apiHost = 'api.udon.dance'
        $resolvePath = "/Api/Songs/play?id=$SongId"
        $mediaHost = 'play.udon.dance'
    }
    $loc = ''
    $upList0 = @($Upstreams -split '[,\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
    foreach ($s in @('104.17.208.240', '104.17.209.240')) { if ($upList0 -notcontains $s) { $upList0 += $s } }
    $targets = @('') + $upList0
    $tried = @{}
    foreach ($t in $targets) {
        if ($tried.ContainsKey($t)) { continue }
        $tried[$t] = 1
        try {
            if ($t) {
                $rq = [System.Net.HttpWebRequest]::Create("http://$t$resolvePath")
                $rq.Host = $apiHost
            } else {
                $rq = [System.Net.HttpWebRequest]::Create("http://$apiHost$resolvePath")
            }
            $rq.AllowAutoRedirect = $false; $rq.Proxy = $null; $rq.Timeout = 6000; $rq.ReadWriteTimeout = 6000; $rq.KeepAlive = $false
            $rp = $null
            try { $rp = $rq.GetResponse() } catch [System.Net.WebException] { $rp = $_.Exception.Response }
            if ($rp) { $loc = [string]$rp.Headers['Location']; $rp.Close() }
            if ($loc -and $loc -match '^https?://') { break }
        } catch { }
    }
    if (-not $loc -or $loc -notmatch '^https?://') { Save-Status 'error' 0 0 '解析失败'; return }
    $u = [Uri]$loc
    $name = ($u.AbsolutePath -replace '[\\/:*?"<>|]', '_').TrimStart('_')
    if (-not $name) { Save-Status 'error' 0 0 '地址异常'; return }
    $final = Join-Path $cacheDir $name
    if (Test-Path -LiteralPath $final) {
        $sz = (Get-Item -LiteralPath $final).Length
        Save-Status 'done' $sz $sz '' $name
        return
    }

    # ---------- probe upstreams with a 512KB range request, pick the fastest ----------
    $probeSpeed = 0; $total = [int64]0; $bestUp = ''
    foreach ($up in $upList0) {
        if (Test-Path -LiteralPath $cancelFlag) { Save-Status 'cancelled' 0 0; return }
        try {
            $rq = [System.Net.HttpWebRequest]::Create("http://$up$($u.PathAndQuery)")
            $rq.Host = $mediaHost; $rq.Proxy = $null; $rq.Timeout = 6000; $rq.ReadWriteTimeout = 6000; $rq.KeepAlive = $false; $rq.AllowAutoRedirect = $false
            [void]$rq.AddRange([int64]0, [int64]524287)
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $rp = [System.Net.HttpWebResponse]$rq.GetResponse()
            if ([int]$rp.StatusCode -ne 206) { $rp.Close(); continue }
            $cr = [string]$rp.Headers['Content-Range']
            $tot = [int64]0
            if ($cr -match '/(\d+)$') { $tot = [int64]$Matches[1] }
            $st = $rp.GetResponseStream(); $buf = New-Object byte[] 65536; $n = 0
            while ($n -lt 524288) { $r = $st.Read($buf, 0, [Math]::Min($buf.Length, 524288 - $n)); if ($r -le 0) { break }; $n += $r }
            $sw.Stop(); $rp.Close()
            $sp = 0; if ($sw.Elapsed.TotalSeconds -gt 0) { $sp = [int]($n / 1024 / $sw.Elapsed.TotalSeconds) }
            if ($n -ge 200000 -and $sp -gt $probeSpeed -and $tot -gt 0) { $probeSpeed = $sp; $total = $tot; $bestUp = $up }
        } catch { }
    }
    if (-not $bestUp -or $total -le 0) { Save-Status 'error' 0 0 '没有可用的下载节点'; return }

    # ---------- 4 parallel range downloads ----------
    $workers = 4
    $segLen = [int64][Math]::Ceiling($total / $workers)
    $prog = [hashtable]::Synchronized(@{ cancel = $false })
    $partPrefix = Join-Path $cacheDir ($name + '.part')
    $worker = {
        param($idx, $start, $end, $ip, $pathQuery, $prog, $partFile, $mediaHost)
        try {
            $rq = [System.Net.HttpWebRequest]::Create("http://$ip$pathQuery")
            $rq.Host = $mediaHost; $rq.Proxy = $null; $rq.Timeout = 15000; $rq.ReadWriteTimeout = 15000
            $rq.KeepAlive = $false; $rq.AllowAutoRedirect = $false; $rq.UserAgent = 'DanceLink-Cache/2.0'
            [void]$rq.AddRange([int64]$start, [int64]$end)
            $rp = [System.Net.HttpWebResponse]$rq.GetResponse()
            if ([int]$rp.StatusCode -ne 206) { $prog['err' + $idx] = 'http ' + [int]$rp.StatusCode; $rp.Close(); return }
            $st = $rp.GetResponseStream()
            $fs = [IO.File]::Open($partFile, 'Create', 'Write', 'None')
            try {
                $buf = New-Object byte[] 131072
                $got = [int64]0
                $prog[$idx.ToString()] = [int64]0
                while ($true) {
                    $r = $st.Read($buf, 0, $buf.Length)
                    if ($r -le 0) { break }
                    $fs.Write($buf, 0, $r)
                    $got += $r
                    $prog[$idx.ToString()] = $got
                    if ($prog['cancel']) { break }
                }
            } finally { $fs.Close(); $st.Close(); $rp.Close() }
        } catch {
            $prog['err' + $idx] = 'ex'
        }
    }
    $pool = [runspacefactory]::CreateRunspacePool(1, $workers)
    $pool.Open()
    $jobs = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $workers; $i++) {
        $segStart = [int64]($i * $segLen)
        $segEnd = [int64][Math]::Min(($total - 1), ($segStart + $segLen - 1))
        if ($segStart -gt $segEnd) { continue }
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        [void]$ps.AddScript($worker).AddArgument($i).AddArgument($segStart).AddArgument($segEnd).AddArgument($bestUp).AddArgument($u.PathAndQuery).AddArgument($prog).AddArgument(($partPrefix + '.' + $i)).AddArgument($mediaHost)
        $h = $ps.BeginInvoke()
        [void]$jobs.Add(@{ P = $ps; H = $h })
    }
    $lastBytes = [int64]0; $lastT = Get-Date; $lastSave = [DateTime]::MinValue
    Save-Status 'downloading' 0 $total '' $name $probeSpeed
    while ($true) {
        $doneN = 0
        foreach ($j in $jobs) { if ($j.H.IsCompleted) { $doneN++ } }
        if ($doneN -ge $jobs.Count) { break }
        if (Test-Path -LiteralPath $cancelFlag) { $prog['cancel'] = $true }
        $bytes = [int64]0
        for ($i = 0; $i -lt $workers; $i++) { if ($prog.ContainsKey($i.ToString())) { $bytes += [int64]$prog[$i.ToString()] } }
        $now = Get-Date
        if (($now - $lastT).TotalSeconds -ge 0.6) {
            $spd = [int](($bytes - $lastBytes) / 1024 / ($now - $lastT).TotalSeconds)
            if ($spd -lt 0) { $spd = 0 }
            $lastBytes = $bytes; $lastT = $now
            if (($now - $lastSave).TotalMilliseconds -ge 400) { $lastSave = $now; Save-Status 'downloading' $bytes $total '' $name $spd }
        }
        Start-Sleep -Milliseconds 120
    }
    foreach ($j in $jobs) { try { [void]$j.P.EndInvoke($j.H) } catch { }; try { $j.P.Dispose() } catch { } }
    try { $pool.Close(); $pool.Dispose() } catch { }

    if (Test-Path -LiteralPath $cancelFlag) {
        foreach ($f in [IO.Directory]::GetFiles($cacheDir, ($name + '.part*'))) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } }
        Save-Status 'cancelled' 0 0
        return
    }
    # verify segments; retry any broken/missing segment (up to 2 extra tries)
    for ($round = 0; $round -lt 3; $round++) {
        $broken = @()
        for ($i = 0; $i -lt $workers; $i++) {
            $segStart = [int64]($i * $segLen)
            $segEnd = [int64][Math]::Min(($total - 1), ($segStart + $segLen - 1))
            if ($segStart -gt $segEnd) { continue }
            $want = $segEnd - $segStart + 1
            $pf = $partPrefix + '.' + $i
            $have = 0
            if (Test-Path -LiteralPath $pf) { $have = (Get-Item -LiteralPath $pf).Length }
            if ($have -ne $want) { $broken += $i }
        }
        if ($broken.Count -eq 0) { break }
        if ($round -ge 2) { break }
        foreach ($bi in $broken) {
            $segStart = [int64]($bi * $segLen)
            $segEnd = [int64][Math]::Min(($total - 1), ($segStart + $segLen - 1))
            $pf = $partPrefix + '.' + $bi
            $prog[$bi.ToString()] = [int64]0
            & $worker $bi $segStart $segEnd $bestUp $u.PathAndQuery $prog $pf $mediaHost
        }
    }
    $okAll = $true
    for ($i = 0; $i -lt $workers; $i++) {
        $segStart = [int64]($i * $segLen)
        $segEnd = [int64][Math]::Min(($total - 1), ($segStart + $segLen - 1))
        if ($segStart -gt $segEnd) { continue }
        $want = $segEnd - $segStart + 1
        $pf = $partPrefix + '.' + $i
        if (-not (Test-Path -LiteralPath $pf)) { $okAll = $false; break }
        if ((Get-Item -LiteralPath $pf).Length -ne $want) { $okAll = $false; break }
    }
    if ($okAll) {
        $out = [IO.File]::Open($final, 'Create', 'Write', 'None')
        try {
            $buf = New-Object byte[] 1048576
            for ($i = 0; $i -lt $workers; $i++) {
                $segStart = [int64]($i * $segLen); $segEnd = [int64][Math]::Min(($total - 1), ($segStart + $segLen - 1))
                if ($segStart -gt $segEnd) { continue }
                $in = [IO.File]::OpenRead($partPrefix + '.' + $i)
                try { while (($r = $in.Read($buf, 0, $buf.Length)) -gt 0) { $out.Write($buf, 0, $r) } } finally { $in.Close() }
            }
        } finally { $out.Close() }
        foreach ($f in [IO.Directory]::GetFiles($cacheDir, ($name + '.part*'))) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } }
        $szFinal = (Get-Item -LiteralPath $final).Length
        if ($szFinal -eq $total) { Save-Status 'done' $szFinal $szFinal '' $name; return }
        try { Remove-Item -LiteralPath $final -Force -ErrorAction SilentlyContinue } catch { }
    }
    foreach ($f in [IO.Directory]::GetFiles($cacheDir, ($name + '.part*'))) { try { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } catch { } }
    Save-Status 'error' 0 0 '分段下载失败'
} catch {
    $m = [string]$_.Exception.Message
    if ($m.Length -gt 40) { $m = $m.Substring(0, 40) }
    Save-Status 'error' 0 0 $m
}
