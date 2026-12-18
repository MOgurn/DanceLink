param(
    [Parameter(Mandatory = $true)]$State,
    [Parameter(Mandatory = $true)]$Cfg,
    [Parameter(Mandatory = $true)][string]$DataDir
)

# DanceLink scan worker:
#   Phase 0 (latency)   : cheap TCP-connect latency pre-screen over candidates (idea borrowed from CloudflareSpeedTest)
#   Phase 1 (screen)    : test the lowest-latency candidates with a few parallel workers, small slice, coarse ranking
#   Phase 2 (verify)    : re-test the top candidates ONE BY ONE with a larger slice -> true steady speed
# (parallel testing shares the local link, so only the sequential pass gives honest per-IP numbers)

$ErrorActionPreference = 'Stop'

# 加速器（奇游等）会给虚拟网卡注入大片路由，把候选 Cloudflare IP 全吸进隧道（~100-200KB/s）。
# 测速前先给候选 IP 加 /32 直连路由（经物理网关），测完删掉——否则测到的全是隧道速度，选不出真正快的节点。
$tmpRoutes = New-Object System.Collections.ArrayList

try {
    $State['scanning'] = $true
    $State['phase'] = 'screening'
    $State['done'] = 0
    $State['total'] = 0
    $State['results'] = @()
    $State['best'] = $null
    $State['lastError'] = ''

    $testHost = [string]$Cfg['testHost']
    $testPath = [string]$Cfg['testPath']
    $verifyBytes = [int]$Cfg['testBytes']
    $verifyTimeout = [int]$Cfg['timeoutMs']
    $workers = [Math]::Max(2, [Math]::Min(24, [int]$Cfg['concurrency']))

    $screenBytes = 600000
    $screenTimeout = 4000
    $verifyTop = 5

    $seeds = @(
        '104.17.208.240', '104.17.209.240', '104.18.42.50', '104.18.42.200', '104.18.40.250',
        '104.18.40.150', '104.18.40.77', '104.17.208.230', '104.17.208.250', '104.17.208.1',
        '104.17.208.13', '104.18.42.10', '104.18.42.100', '104.18.42.240', '104.18.43.50',
        '104.18.41.50', '104.20.20.68', '104.21.84.19', '172.66.157.15', '172.67.184.197',
        '162.159.135.42', '190.93.244.9', '104.16.208.240'
    )

    $list = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($s in $seeds) { if ($seen.Add($s)) { $list.Add($s) } }

    $rnd = New-Object System.Random
    foreach ($base in @('104.17.208', '104.17.209', '104.18.42', '104.18.40')) {
        for ($k = 0; $k -lt 3; $k++) {
            $ip = "$base." + $rnd.Next(2, 254)
            if ($seen.Add($ip)) { $list.Add($ip) }
        }
    }

    # 借鉴 CloudflareSpeedTest 的候选池做法：不只靠固定邻居段，也从 Cloudflare 公开 IPv4 网段里随机抽样
    # （发给不同运营商/地区的电脑时，最优边缘节点可能不在 104.17.x 附近）
    $cfRanges = @(
        '104.16.0.0/13', '104.24.0.0/14', '172.64.0.0/13', '162.158.0.0/15',
        '141.101.64.0/18', '108.162.192.0/18', '190.93.240.0/20', '188.114.96.0/20',
        '198.41.128.0/17', '173.245.48.0/20', '103.21.244.0/22', '103.22.200.0/22',
        '103.31.4.0/22', '131.0.72.0/22', '197.234.240.0/22'
    )
    foreach ($cidr in $cfRanges) {
        $parts = $cidr.Split('/')
        if ($parts.Count -ne 2) { continue }
        try {
            $len = [int]$parts[1]; $b = $parts[0].Split('.')
            $base = ([uint64]$b[0] -shl 24) -bor ([uint64]$b[1] -shl 16) -bor ([uint64]$b[2] -shl 8) -bor [uint64]$b[3]
            $size = [uint64]1 -shl (32 - $len)
            if ($size -lt 4) { continue }
            $take = if ($len -le 14) { 3 } else { 2 }
            for ($k = 0; $k -lt $take; $k++) {
                $off = [uint64]$rnd.Next(1, [int]$size - 1)
                $v = $base + $off
                $ip3 = '{0}.{1}.{2}.{3}' -f (($v -shr 24) -band 255), (($v -shr 16) -band 255), (($v -shr 8) -band 255), ($v -band 255)
                if ($seen.Add($ip3)) { $list.Add($ip3) }
            }
        } catch { }
    }

    $extra = [string]$Cfg['extraIps']
    if ($extra) {
        foreach ($e in ($extra -split '[,\s]+')) {
            $t = $e.Trim()
            if ($t -match '^\d{1,3}(\.\d{1,3}){3}$' -and $seen.Add($t)) { $list.Add($t) }
        }
    }

    $cands = $list.ToArray()
    if ($cands.Length -gt 140) { $cands = $cands[0..139] }

    # ---- temp /32 direct routes so measurements reflect the real direct path ----
    try {
        $phys = $null
        $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' -and $_.InterfaceAlias -notmatch '加速|TAP|Wintun|WireGuard|VPN' } |
            Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } | Select-Object -First 1
        if ($r) { $phys = @{ ifIndex = [int]$r.ifIndex; nextHop = [string]$r.NextHop } }
        if ($phys) {
            $allIps = @($cands) + @('104.20.20.68', '104.21.84.19')
            foreach ($tip in $allIps) {
                try {
                    $cur = Find-NetRoute -RemoteIPAddress $tip -ErrorAction SilentlyContinue | Where-Object { $_.DestinationPrefix } | Select-Object -First 1
                    if ($cur -and [int]$cur.InterfaceIndex -eq $phys.ifIndex) { continue }
                    & route.exe ADD $tip MASK 255.255.255.255 $phys.nextHop METRIC 1 IF $phys.ifIndex 2>$null | Out-Null
                    [void]$tmpRoutes.Add($tip)
                } catch { }
            }
        }
    } catch { }

    $worker = {
        param($ip, $hostName, $path, $bytes, $timeoutMs)
        $r = @{ ip = $ip; speedKBps = 0; ok = $false; err = ''; ms = 0 }
        try {
            $req = [System.Net.HttpWebRequest]::Create("http://$ip$path")
            $req.Host = $hostName
            $req.Proxy = $null
            $req.Timeout = $timeoutMs
            $req.ReadWriteTimeout = $timeoutMs
            $req.KeepAlive = $false
            $req.AllowAutoRedirect = $false
            $req.UserAgent = 'DanceLink/2.0'
            [void]$req.AddRange(0, ($bytes - 1))
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -ne 206 -and $code -ne 200) { $r['err'] = "http $code"; $resp.Close(); return $r }
            $stream = $resp.GetResponseStream()
            $buf = New-Object byte[] 65536
            $n = 0
            while ($n -lt $bytes) {
                $want = [Math]::Min($buf.Length, ($bytes - $n))
                $read = $stream.Read($buf, 0, $want)
                if ($read -le 0) { break }
                $n += $read
            }
            $sw.Stop()
            $r['ms'] = [int]$sw.Elapsed.TotalMilliseconds
            if ($n -gt 0 -and $sw.Elapsed.TotalSeconds -gt 0) {
                $r['speedKBps'] = [int]($n / 1024 / $sw.Elapsed.TotalSeconds)
                $r['ok'] = ($n -ge [int]($bytes * 0.6))
            }
            if (-not $r['ok'] -and -not $r['err']) { $r['err'] = 'short read' }
            try { $resp.Close() } catch { }
        } catch {
            $r['err'] = $_.Exception.Message
            if ($r['err'].Length -gt 60) { $r['err'] = $r['err'].Substring(0, 60) }
        }
        return $r
    }

    # ---------- phase 0: cheap TCP latency pre-screen (port 80, same as video) ----------
    # 借鉴 CloudflareSpeedTest 的「先延迟后下载」策略：先花几秒筛掉大量死节点/高延迟节点，
    # 再对延迟最低的一批做下载测速，候选池因此可以扩大很多（含全局 CF 随机段）。
    $latWorker = {
        param($ip, $port, $timeoutMs)
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $ar = $c.BeginConnect($ip, $port, $null, $null)
            if (-not $ar.AsyncWaitHandle.WaitOne($timeoutMs, $false)) { return 60000 }
            $c.EndConnect($ar)
            $sw.Stop()
            return [int]$sw.ElapsedMilliseconds
        } catch { return 60000 } finally { try { $c.Close() } catch { } }
    }
    $State['phase'] = 'latency'
    $State['total'] = $cands.Length
    $State['done'] = 0
    $latPool = [runspacefactory]::CreateRunspacePool(1, 32)
    $latPool.Open()
    $latJobs = New-Object System.Collections.ArrayList
    foreach ($ip in $cands) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $latPool
        [void]$ps.AddScript($latWorker).AddArgument($ip).AddArgument(80).AddArgument(700)
        $h = $ps.BeginInvoke()
        [void]$latJobs.Add([pscustomobject]@{ P = $ps; H = $h; IP = $ip; Done = $false; Ms = 60000 })
    }
    $latDone = 0
    while ($true) {
        $pending = 0
        foreach ($j in $latJobs) {
            if ($j.Done) { continue }
            if ($j.H.IsCompleted) {
                $o = $null
                try { $o = $j.P.EndInvoke($j.H) } catch { }
                try { $j.P.Dispose() } catch { }
                $j.Done = $true
                if ($o -and $o.Count -gt 0 -and [int]$o[0] -lt $j.Ms) { $j.Ms = [int]$o[0] }
                $latDone++
                $State['done'] = $latDone
            } else { $pending++ }
        }
        if ($pending -eq 0) { break }
        Start-Sleep -Milliseconds 25
    }
    try { $latPool.Close(); $latPool.Dispose() } catch { }
    $latOk = @($latJobs | Where-Object { $_.Ms -lt 60000 } | Sort-Object Ms)
    $screenLimit = 40
    if ($latOk.Count -ge 6) {
        $screenIps = @($latOk | Select-Object -First $screenLimit | ForEach-Object { $_.IP })
    } else {
        # 延迟预筛异常（全超时/被拦）：回退原候选顺序，不让整轮测速失败
        $screenIps = @($cands | Select-Object -First $screenLimit)
    }
    $State['latencyOk'] = $latOk.Count

    # ---------- phase 1: coarse screen (parallel, small slice) ----------
    $State['phase'] = 'screening'
    $State['total'] = $screenIps.Length
    $State['done'] = 0
    $pool = [runspacefactory]::CreateRunspacePool(1, $workers)
    $pool.Open()
    $jobs = New-Object System.Collections.ArrayList
    foreach ($ip in $screenIps) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($worker).AddArgument($ip).AddArgument($testHost).AddArgument($testPath).AddArgument($screenBytes).AddArgument($screenTimeout)
        $h = $ps.BeginInvoke()
        [void]$jobs.Add([pscustomobject]@{ P = $ps; H = $h; IP = $ip; Done = $false })
    }
    $screened = New-Object System.Collections.ArrayList
    while ($true) {
        $pending = 0
        foreach ($j in $jobs) {
            if ($j.Done) { continue }
            if ($j.H.IsCompleted) {
                $out = $null
                try { $out = $j.P.EndInvoke($j.H) } catch { }
                try { $j.P.Dispose() } catch { }
                $j.Done = $true
                $res = $null
                if ($out -and $out.Count -gt 0) { $res = $out[0] }
                if ($null -eq $res) { $res = @{ ip = $j.IP; speedKBps = 0; ok = $false; err = 'no result'; ms = 0 } }
                [void]$screened.Add($res)
                $State['done'] = $screened.Count
            } else { $pending++ }
        }
        if ($pending -eq 0) { break }
        Start-Sleep -Milliseconds 60
    }
    try { $pool.Close(); $pool.Dispose() } catch { }

    # ---------- phase 2: honest sequential verification of the top candidates ----------
    $top = @($screened | Where-Object { $_.ok -and $_.speedKBps -gt 0 } | Sort-Object -Property @{ Expression = { $_.speedKBps }; Descending = $true } | Select-Object -First $verifyTop)
    if ($top.Count -eq 0) {
        $top = @($screened | Where-Object { -not $_.err -or $_.err -eq 'short read' } | Sort-Object -Property @{ Expression = { $_.speedKBps }; Descending = $true } | Select-Object -First 4)
    }
    $State['phase'] = 'verifying'
    $State['total'] = $screenIps.Length + $top.Count * 2 + 2
    $doneBase = $screenIps.Length
    $verified = New-Object System.Collections.ArrayList
    foreach ($t in $top) {
        # measure twice in a row, keep the LOWER number -> only nodes that stay fast get picked
        $r1 = & $worker $t.ip $testHost $testPath $verifyBytes $verifyTimeout
        $doneBase++
        $State['done'] = $doneBase
        $r2 = & $worker $t.ip $testHost $testPath $verifyBytes $verifyTimeout
        $doneBase++
        $State['done'] = $doneBase
        if ($null -eq $r1) { $r1 = @{ ip = $t.ip; speedKBps = 0; ok = $false; err = 'no result'; ms = 0 } }
        if ($null -eq $r2) { $r2 = @{ ip = $t.ip; speedKBps = 0; ok = $false; err = 'no result'; ms = 0 } }
        $stable = $r1
        if ([int]$r2['speedKBps'] -lt [int]$r1['speedKBps']) { $stable = $r2 }
        $bothOk = [bool]$r1['ok'] -and [bool]$r2['ok'] -and ([int]$stable['speedKBps'] -gt 0)
        $stable['ok'] = $bothOk
        if (-not $bothOk -and -not $stable['err']) { $stable['err'] = 'unstable' }
        [void]$verified.Add($stable)
    }

    # ---------- baseline: how fast is the DEFAULT path (no hosts entry) right now ----------
    $State['phase'] = 'baseline'
    $defBest = 0
    foreach ($dip in @('104.20.20.68', '104.21.84.19')) {
        $r = & $worker $dip $testHost $testPath 1500000 5000
        if ($r -and [int]$r['speedKBps'] -gt $defBest) { $defBest = [int]$r['speedKBps'] }
        $doneBase++
        $State['done'] = $doneBase
    }
    $State['defaultKBps'] = $defBest

    $sorted = @($verified | Sort-Object -Property @{ Expression = { $_.speedKBps }; Descending = $true })
    $best = $null
    foreach ($r in $sorted) { if ($r['ok']) { $best = $r; break } }

    $State['results'] = $sorted
    $State['best'] = $best
    $State['lastScan'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $State['phase'] = 'idle'
    $State['scanning'] = $false

    if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    $payload = @{ time = $State['lastScan']; best = $best; results = $sorted; testHost = $testHost; screened = $screened.Count; defKBps = $defBest } | ConvertTo-Json -Depth 6
    $tmp = Join-Path $DataDir 'last_scan.json.tmp'
    $dst = Join-Path $DataDir 'last_scan.json'
    [IO.File]::WriteAllText($tmp, $payload, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $dst -Force
}
catch {
    $State['lastError'] = $_.Exception.Message
    $State['phase'] = 'error'
    $State['scanning'] = $false
}
finally {
    foreach ($rip in @($tmpRoutes)) { try { & route.exe DELETE $rip 2>$null | Out-Null } catch { } }
}
