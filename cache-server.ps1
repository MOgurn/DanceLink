param(
    [Parameter(Mandatory = $true)][string]$DataDir,
    [int]$Port = 80,
    [string]$Prefix = ''
)

# DanceLink cache server (runs in its own runspace).
# Listens on the given port; VRChat reaches it because the hosts block points
# play.udon.dance -> 127.0.0.1.
# Every request is handled in its own runspace/thread: a long proxy stream for an uncached song
# must NEVER block serving cached files or other range requests from the same player.

$ErrorActionPreference = 'Stop'
$cacheDir = Join-Path $DataDir 'cache'
if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null }
$stopFile = Join-Path $cacheDir 'server.stop'
$statusFile = Join-Path $cacheDir 'server.status'

$worker = {
    param($ctx, $cacheDir)
    $usedLog = Join-Path $cacheDir 'used.log'
    $upstreamFile = Join-Path $cacheDir 'upstream.txt'
    try {
        $req = $ctx.Request
        $resp = $ctx.Response
        $pathOnly = $req.Url.AbsolutePath
        $name = ($pathOnly -replace '[\\/:*?"<>|]', '_').TrimStart('_')
        $local = Join-Path $cacheDir $name

        if (Test-Path -LiteralPath $local) {
            try { Add-Content -LiteralPath $usedLog -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '|' + $pathOnly) -ErrorAction SilentlyContinue } catch { }
            $total = (Get-Item -LiteralPath $local).Length
            if ($req.HttpMethod -eq 'HEAD') {
                $resp.ContentType = 'video/mp4'
                $resp.Headers['Accept-Ranges'] = 'bytes'
                $resp.ContentLength64 = $total
                $resp.Close()
                return
            }
            $range = [string]$req.Headers['Range']
            $start = [int64]0; $end = [int64]($total - 1); $partial = $false
            if ($range -and ($range -match 'bytes=(\d*)-(\d*)')) {
                $partial = $true
                $a = $Matches[1]; $b = $Matches[2]
                if ($a -ne '') {
                    $start = [int64]$a
                    if ($b -ne '') { $end = [Math]::Min(($total - 1), [int64]$b) }
                } elseif ($b -ne '') {
                    $len = [int64]$b; $start = [Math]::Max([int64]0, ($total - $len))
                }
            }
            if ($start -lt 0 -or $start -gt ($total - 1) -or $end -lt $start) {
                $resp.StatusCode = 416
                $resp.Headers['Content-Range'] = "bytes */$total"
                $resp.Close()
                return
            }
            $len2 = $end - $start + 1
            $resp.ContentType = 'video/mp4'
            $resp.Headers['Accept-Ranges'] = 'bytes'
            if ($partial) { $resp.StatusCode = 206; $resp.Headers['Content-Range'] = "bytes $start-$end/$total" } else { $resp.StatusCode = 200 }
            $resp.ContentLength64 = $len2
            $fs = [IO.File]::Open($local, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                [void]$fs.Seek($start, 'Begin')
                $buf = New-Object byte[] 262144
                $rem = $len2
                while ($rem -gt 0) {
                    $want = [int][Math]::Min($buf.Length, $rem)
                    $r = $fs.Read($buf, 0, $want)
                    if ($r -le 0) { break }
                    $resp.OutputStream.Write($buf, 0, $r)
                    $rem -= $r
                }
            } finally { $fs.Close() }
            try { $resp.OutputStream.Close() } catch { }
            return
        }

        # ---- not cached: proxy to a fast edge IP ----
        $up = ''
        try {
            foreach ($l in (Get-Content -LiteralPath $upstreamFile -ErrorAction SilentlyContinue)) {
                $t = ([string]$l).Trim()
                if ($t -match '^\d{1,3}(\.\d{1,3}){3}$') { $up = $t; break }
            }
        } catch { }
        if (-not $up) { $up = '104.17.208.240' }
        $rq = [System.Net.HttpWebRequest]::Create("http://$up" + $req.Url.PathAndQuery)
        $rq.Host = [string]$req.Url.Host
        $rq.Proxy = $null
        $rq.Timeout = 15000
        $rq.ReadWriteTimeout = 60000
        $rq.KeepAlive = $false
        $rq.AllowAutoRedirect = $false
        $rng = [string]$req.Headers['Range']
        if ($rng -and ($rng -match 'bytes=(\d+)-(\d*)')) {
            if ($Matches[2] -ne '') { [void]$rq.AddRange([int64]$Matches[1], [int64]$Matches[2]) }
            else { [void]$rq.AddRange([int64]$Matches[1]) }
        }
        try {
            $r = [System.Net.HttpWebResponse]$rq.GetResponse()
            $resp.StatusCode = [int]$r.StatusCode
            $resp.ContentType = 'video/mp4'
            $resp.Headers['Accept-Ranges'] = 'bytes'
            $cr = $r.Headers['Content-Range']
            if ($cr) { $resp.Headers['Content-Range'] = $cr }
            if ($r.ContentLength -ge 0) { $resp.ContentLength64 = $r.ContentLength }
            $s = $r.GetResponseStream()
            $s.CopyTo($resp.OutputStream)
            try { $resp.OutputStream.Close() } catch { }
            try { $r.Close() } catch { }
        } catch {
            try { $resp.StatusCode = 502; $resp.Close() } catch { }
        }
    } catch {
        try { $ctx.Response.StatusCode = 500; $ctx.Response.Close() } catch { }
    }
}

$listener = $null
if (-not $Prefix) { $Prefix = "http://+:$Port/" }
try {
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add($Prefix)
    $l.Start()
    $listener = $l
} catch { }
if ($null -eq $listener) { exit 1 }
[IO.File]::WriteAllText($statusFile, 'ok', (New-Object System.Text.UTF8Encoding($false)))

$jobs = New-Object System.Collections.ArrayList
try {
    while ($listener.IsListening) {
        if (Test-Path -LiteralPath $stopFile) { break }
        $task = $listener.GetContextAsync()
        while (-not $task.Wait(80)) {
            if (Test-Path -LiteralPath $stopFile) { break }
        }
        if (-not $task.IsCompleted) { if (Test-Path -LiteralPath $stopFile) { break }; continue }
        $ctx = $task.Result
        try {
            $ps = [powershell]::Create()
            [void]$ps.AddScript($worker).AddArgument($ctx).AddArgument($cacheDir)
            $h = $ps.BeginInvoke()
            [void]$jobs.Add(@{ P = $ps; H = $h })
        } catch { try { $ctx.Response.StatusCode = 500; $ctx.Response.Close() } catch { } }
        # reap finished workers
        for ($i = $jobs.Count - 1; $i -ge 0; $i--) {
            if ($jobs[$i].H.IsCompleted) {
                try { [void]$jobs[$i].P.EndInvoke($jobs[$i].H) } catch { }
                try { $jobs[$i].P.Dispose() } catch { }
                $jobs.RemoveAt($i)
            }
        }
    }
} finally {
    try { $listener.Stop(); $listener.Close() } catch { }
    try { Remove-Item -LiteralPath $statusFile -Force -ErrorAction SilentlyContinue } catch { }
}
