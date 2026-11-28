<# :
@echo off
setlocal
title ping logger
rem pings your router, the internet (1.1.1.1 + 8.8.8.8) and optional a game server at the same time, once a second,
rem logs everything and tells you where lag / drops come from: you (wifi / cable / router), your provider or the server
rem only reads + pings, changes nothing on the pc, needs no admin
rem the only thing it writes is the folder "ping-logs" next to this file
rem
rem   ping-logger.bat                  router + internet, until you press Q
rem   ping-logger.bat 185.1.2.3        + a game server (ip or hostname)
rem   ping-logger.bat 185.1.2.3 30     + stops after 30 minutes
rem   ping-logger.bat clean            deletes the logs again (shows them + asks first)

:: extra host that gets pinged too, e.g. the ip of a game server (empty = only router + internet)
set "server="
:: how long it runs in minutes, 0 = until you press Q
set "minutes=0"
:: a ping counts as lag spike when it is this many ms above normal (normal = median of the last 60 s)
set "spike=50"
:: after how many ms without an answer a ping counts as lost
set "timeout_ms=1000"

set "PL_SELF=%~f0"
set "PL_DIR=%~dp0ping-logs"
set "PL_ARGS=%*"
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText($env:PL_SELF))"
exit /b
#>

# ---------------- PowerShell part ----------------
# only reads (route + adapter info) and pings - the only thing it writes is the folder ping-logs next to this file
$ErrorActionPreference = 'Stop'
$interactive = -not [Console]::IsInputRedirected
$live        = $interactive -and -not [Console]::IsOutputRedirected
$inv         = [Globalization.CultureInfo]::InvariantCulture

function Ok($t)   { Write-Host "   [OK] $t" -ForegroundColor Green }
function Bad($t)  { Write-Host "   [!]  $t" -ForegroundColor Yellow }
function Info($t) { Write-Host "        $t" -ForegroundColor Gray }
function Done     { if ($interactive) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null } }

function Get-Num($str, $def) {
    $n = 0.0
    if ([double]::TryParse(("$str" -replace ',', '.'), [Globalization.NumberStyles]::Float, $inv, [ref]$n)) { return $n }
    $def
}

# ---- settings (top of the file) + arguments ---------------------------------
$server  = "$env:server".Trim()
$minutes = Get-Num $env:minutes 0
$spike   = [int](Get-Num $env:spike 50)
$timeout = [int](Get-Num $env:timeout_ms 1000)
$mode    = 'run'
foreach ($a in ("$env:PL_ARGS" -split '\s+')) {
    $a = $a.Trim('"')
    if (-not $a) { continue }
    if ($a -match '^(clean|aufraeumen)$')            { $mode = 'clean' }   # aufraeumen = old name, still works
    elseif ($a -match '^\d+([.,]\d+)?$')             { $minutes = Get-Num $a 0 }
    else                                             { $server = $a }
}
if ($minutes -lt 0) { $minutes = 0 }   # no [Math]::Max here, it picks the int version and turns 0.25 into 0
$spike   = [Math]::Min(1000, [Math]::Max(5, $spike))
$timeout = [Math]::Min(5000, [Math]::Max(200, $timeout))

# ---- look ---------------------------------------------------------------------
$SPARK  = [char[]](0x2581..0x2588)        # 8 bar heights for the graph
$LEVELS = 5, 10, 20, 35, 50, 80, 120      # ms limits between the 8 heights
$LOST   = [char]0x00D7                    # lost ping in the graph

# what a second can be (checked in this order, first match wins)
$KINDS = [ordered]@{
    'local-down'  = @{ Cat = 'local';  Down = $true;  Text = 'Connection to router lost'; Why = 'even the router is gone -> your side: wifi/cable/router' }
    'all-down'    = @{ Cat = 'all';    Down = $true;  Text = 'No connection';             Why = 'router does not answer ping -> cause unclear' }
    'inet-down'   = @{ Cat = 'inet';   Down = $true;  Text = 'Internet down';             Why = 'router ok -> provider/line' }
    'server-down' = @{ Cat = 'server'; Down = $true;  Text = 'Server not answering';      Why = 'internet ok -> server or the route to it' }
    'local-lag'   = @{ Cat = 'local';  Down = $false; Text = 'Lag';                       Why = 'already at the router -> your side: wifi/cable/router' }
    'inet-lag'    = @{ Cat = 'inet';   Down = $false; Text = 'Lag';                       Why = 'router ok -> provider/line' }
    'server-lag'  = @{ Cat = 'server'; Down = $false; Text = 'Lag only to the server';    Why = 'internet ok -> server or the route to it' }
}

function Ms-Text($ms)  { if ($ms -lt 0) { 'lost' } elseif ($ms -eq 0) { '<1 ms' } else { "$ms ms" } }
function Num-Text($n)  { if ($n -lt 0) { '-' } elseif ($n -eq 0) { '<1' } else { "$n" } }
function Ms-Color($ms) { if ($ms -lt 0) { 'Red' } elseif ($ms -lt 50) { 'Green' } elseif ($ms -lt 100) { 'Yellow' } else { 'Red' } }
function Spark-Char($ms) {
    if ($ms -lt 0) { return $LOST }
    $i = 0
    while ($i -lt 7 -and $ms -ge $LEVELS[$i]) { $i++ }
    $SPARK[$i]
}
function Dur-Text([int]$sec) {
    if ($sec -lt 60)   { return "$sec s" }
    if ($sec -lt 3600) { return ('{0}:{1:00} min' -f [int][Math]::Floor($sec / 60), ($sec % 60)) }
    '{0}:{1:00} h' -f [int][Math]::Floor($sec / 3600), [int][Math]::Floor(($sec % 3600) / 60)
}
function Clock([TimeSpan]$ts) { '{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds }

# ---- clean up: deletes only the log files this script made ---------------------
function Clear-Logs {
    Write-Host '=== Ping Logger: clean up logs ===' -ForegroundColor White
    $dir  = [IO.Path]::GetFullPath($env:PL_DIR)
    $base = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($env:PL_SELF))
    # safety: only ever the folder "ping-logs" right next to this file
    if ([IO.Path]::GetFileName($dir) -ne 'ping-logs' -or [IO.Path]::GetDirectoryName($dir) -ne $base) {
        Bad "Unexpected folder: $dir - nothing gets deleted."
        return
    }
    if (-not [IO.Directory]::Exists($dir)) { Ok 'There is no ping-logs folder - nothing to delete.'; return }

    $all   = @(Get-ChildItem -LiteralPath $dir -Force)
    # _zusammenfassung.txt = summary name of the old german version, gets cleaned up too
    $mine  = @($all | Where-Object { -not $_.PSIsContainer -and $_.Name -match '^ping_\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d(\.csv|_summary\.txt|_zusammenfassung\.txt)$' })
    $other = $all.Count - $mine.Count
    if (-not $mine.Count) {
        Ok 'No logs from the ping logger here - nothing to delete.'
        if ($other) { Info "($other other files in the folder stay as they are)" }
        return
    }
    $size = ($mine | Measure-Object Length -Sum).Sum
    Info "Folder: $dir"
    foreach ($f in ($mine | Sort-Object Name | Select-Object -First 15)) { Info ('{0}   {1:N0} KB' -f $f.Name, [Math]::Ceiling($f.Length / 1KB)) }
    if ($mine.Count -gt 15) { Info "... and $($mine.Count - 15) more" }
    Info ('{0} files, {1:N1} MB in total' -f $mine.Count, ($size / 1MB))
    if ($other) { Bad "$other other files/folders are in there too - those will NOT be deleted." }
    Write-Host ''
    $ans = Read-Host 'Delete these logs? (y/n)'
    if ("$ans".Trim() -notmatch '^y') { Info 'Cancelled - nothing deleted.'; return }
    foreach ($f in $mine) { Remove-Item -LiteralPath $f.FullName -Force }
    if (-not @(Get-ChildItem -LiteralPath $dir -Force).Count) {
        Remove-Item -LiteralPath $dir -Force
        Ok 'Logs deleted, the empty ping-logs folder too.'
    } else {
        Ok 'Logs deleted (the folder stays because there is other stuff in it).'
    }
}

# ---- network: read only ----------------------------------------------------------
function Get-NetInfo {
    $n = [pscustomobject]@{ Gateway = $null; Adapter = ''; Wifi = $false; Kind = 'Network'; Vpn = '' }
    try {
        # default route with the lowest metric = the way windows takes into the internet
        $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
             Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' } |
             Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
        if ($r) {
            $n.Gateway = [Net.IPAddress]::Parse($r.NextHop)
            $ad = Get-NetAdapter -InterfaceIndex $r.InterfaceIndex -ErrorAction Stop
            $n.Adapter = $ad.InterfaceDescription
            $n.Wifi = ("$($ad.PhysicalMediaType)" -match '802\.11') -or ($ad.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN')
            $n.Kind = if ($n.Wifi) { 'Wi-Fi' } else { 'LAN' }
        }
    } catch {}
    try {
        $v = Get-NetAdapter -ErrorAction Stop |
             Where-Object { $_.Status -eq 'Up' -and "$($_.Name) $($_.InterfaceDescription)" -match 'WireGuard|Wintun|TAP-Windows|OpenVPN|NordLynx|Proton|Mullvad|VPN' } |
             Select-Object -First 1
        if ($v) { $n.Vpn = $v.InterfaceDescription }
    } catch {}
    $n
}

function New-Target($label, $addr, $role) {
    [pscustomobject]@{
        Label = $label; Addr = $addr; IP = "$addr"; Role = $role
        Pinger = New-Object Net.NetworkInformation.Ping; Task = $null
        Sent = 0; Recv = 0; Min = -1; Max = 0; Sum = 0.0
        JitSum = 0.0; JitN = 0; PrevOk = -1; Spikes = 0
        Last = -1; Lost = $false; IsSpike = $false; Status = ''
        Recent = New-Object 'System.Collections.Generic.List[int]'   # last 60 s, -1 = lost
    }
}

function Get-Median($list) {
    $ok = @($list | Where-Object { $_ -ge 0 } | Sort-Object)
    if ($ok.Count -lt 5) { return -1 }
    $ok[[int][Math]::Floor($ok.Count / 2)]
}

function Get-Stats($t) {
    $avg = -1; $max = -1; $jit = -1; $loss = 0.0
    if ($t.Recv) { $avg = [int][Math]::Round($t.Sum / $t.Recv); $max = $t.Max }
    if ($t.JitN) { $jit = [int][Math]::Round($t.JitSum / $t.JitN) }
    if ($t.Sent) { $loss = 100.0 * ($t.Sent - $t.Recv) / $t.Sent }
    [pscustomobject]@{ Avg = $avg; Min = $t.Min; Max = $max; Jit = $jit; Loss = $loss; Blocked = ($t.Recv -eq 0 -and $t.Sent -ge 5) }
}

# ---- one second: ping everything at once ------------------------------------------
function Invoke-Tick {
    $now = Get-Date
    foreach ($t in $targets) {
        # a ping that still runs blocks its Ping object -> take a new one
        if ($t.Task -and -not $t.Task.IsCompleted) { $t.Pinger = New-Object Net.NetworkInformation.Ping }
        try { $t.Task = $t.Pinger.SendPingAsync($t.Addr, $timeout, $buffer, $popts) } catch { $t.Task = $null }
    }
    $tasks = @($targets | Where-Object { $_.Task } | ForEach-Object { $_.Task })
    if ($tasks.Count) { try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$tasks, $timeout + 1500) } catch {} }

    foreach ($t in $targets) {
        $ms = -1; $st = 'error'; $task = $t.Task
        if ($task -and $task.IsCompleted) {
            if (-not $task.IsFaulted -and -not $task.IsCanceled) {
                $r = $task.Result
                if ($r.Status -eq [Net.NetworkInformation.IPStatus]::Success)      { $ms = [int]$r.RoundtripTime; $st = 'ok' }
                elseif ($r.Status -eq [Net.NetworkInformation.IPStatus]::TimedOut) { $st = 'timeout' }
                else                                                               { $st = "$($r.Status)".ToLower() }
            }
        } elseif ($task) { $st = 'timeout' }

        # lag spike = clearly slower than this target normally is (median of the last 60 s)
        $med = Get-Median $t.Recent
        $isSpike = ($ms -ge 0 -and $med -ge 0 -and ($ms - $med) -gt $spike)
        if ($isSpike) { $st = 'spike' }

        $t.Sent++
        if ($ms -ge 0) {
            $t.Recv++
            $t.Sum += $ms
            if ($t.Min -lt 0 -or $ms -lt $t.Min) { $t.Min = $ms }
            if ($ms -gt $t.Max) { $t.Max = $ms }
            if ($t.PrevOk -ge 0) { $t.JitSum += [Math]::Abs($ms - $t.PrevOk); $t.JitN++ }
            $t.PrevOk = $ms
        } else { $t.PrevOk = -1 }
        if ($isSpike) { $t.Spikes++ }
        $t.Last = $ms; $t.Lost = ($ms -lt 0); $t.IsSpike = $isSpike; $t.Status = $st
        $t.Recent.Add($ms)
        if ($t.Recent.Count -gt 60) { $t.Recent.RemoveAt(0) }
        $S.Csv.WriteLine(('{0};{1};{2};{3};{4}' -f $now.ToString('yyyy-MM-dd HH:mm:ss'), $t.Label, $t.IP, $(if ($ms -ge 0) { $ms } else { '' }), $st))
    }

    $S.Ticks++
    $kind = Get-Kind
    if ($kind) { $S.KindTicks[$kind]++ }
    if ($S.Cur -and $S.Cur.Kind -eq $kind) {
        $S.Cur.Secs++; $S.Cur.End = $now
    } else {
        if ($S.Cur) { Close-Event }
        if ($kind) {
            $S.Cur = [pscustomobject]@{ Kind = $kind; Start = $now; End = $now; Secs = 1 }
            if (-not $live) { $k = $KINDS[$kind]; Write-Host ('   >> {0}  ({1})' -f $k.Text, $k.Why) -ForegroundColor $(if ($k.Down) { 'Red' } else { 'Yellow' }) }
        }
    }
}

function Close-Event {
    if (-not $S.Cur) { return }
    $S.Events.Add($S.Cur)
    if (-not $live) { Write-Host ('   << over after {0}' -f (Dur-Text $S.Cur.Secs)) -ForegroundColor DarkGray }
    $S.Cur = $null
}

# what this second was: two independent internet targets failing at the SAME time is no accident
function Get-Kind {
    $inetUse = @($inet | Where-Object { $_.Recv -gt 0 })
    if (-not $inetUse.Count) { $inetUse = $inet }
    $inetDown = -not @($inetUse | Where-Object { -not $_.Lost }).Count
    $inetLag  = (-not $inetDown) -and (-not @($inetUse | Where-Object { -not $_.IsSpike }).Count)
    $rOk = $router -and $router.Recv -gt 0
    $sOk = $srv -and $srv.Recv -gt 0
    if ($inetDown) {
        if ($rOk -and $router.Lost)        { return 'local-down' }
        if ($router -and -not $router.Lost) { return 'inet-down' }
        return 'all-down'
    }
    if ($sOk -and $srv.Lost) { return 'server-down' }
    if ($inetLag) {
        if ($rOk -and $router.IsSpike) { return 'local-lag' }
        return 'inet-lag'
    }
    if ($sOk -and $srv.IsSpike) { return 'server-lag' }
    $null
}

function Get-Diagnosis {
    $k = $S.KindTicks
    $score = @{
        local  = 2 * $k['local-down'] + $k['local-lag']
        inet   = 2 * $k['inet-down'] + $k['inet-lag']
        server = 2 * $k['server-down'] + $k['server-lag']
        all    = 2 * $k['all-down']
    }
    $problem = 0; foreach ($v in $k.Values) { $problem += $v }
    $downs = $k['local-down'] + $k['inet-down'] + $k['server-down'] + $k['all-down']
    $d = [pscustomobject]@{
        Text = ''; Color = 'Green'; Detail = ''
        Tips  = New-Object 'System.Collections.Generic.List[string]'
        Notes = New-Object 'System.Collections.Generic.List[string]'
    }

    $d.Detail = 'Measured {0} s:  your side {1} s down / {2} s lag   |   provider {3} s down / {4} s lag' -f $S.Ticks, $k['local-down'], $k['local-lag'], $k['inet-down'], $k['inet-lag']
    if ($srv -and $srv.Recv -gt 0) { $d.Detail += '   |   server {0} s down / {1} s lag' -f $k['server-down'], $k['server-lag'] }
    if ($k['all-down']) { $d.Detail += '   |   unclear {0} s down' -f $k['all-down'] }

    if ($net.Vpn) { $d.Notes.Add("VPN active ($($net.Vpn)): a higher ping is normal, drops can also come from the VPN.") }
    if (-not $router) { $d.Notes.Add('No router found - so it can not tell apart whether it is you or your provider.') }
    elseif ((Get-Stats $router).Blocked) { $d.Notes.Add('The router does not answer ping - so it can not tell apart whether it is you or your provider.') }
    if ($srv -and (Get-Stats $srv).Blocked) { $d.Notes.Add('The server does not answer ping at all - many game servers block that. Then only router + internet count.') }
    $jits = @($inet | ForEach-Object { (Get-Stats $_).Jit } | Where-Object { $_ -ge 0 })
    if ($jits.Count) {
        $j = [int](($jits | Measure-Object -Average).Average)
        if ($j -gt 15) { $d.Notes.Add("The ping to the internet jumps around a lot (jitter $j ms) - you notice that in games.") }
    }

    if ($S.Ticks -lt 10) { $d.Text = 'still collecting data ...'; $d.Color = 'DarkGray'; return $d }

    if ($downs -eq 0 -and $problem / $S.Ticks -lt 0.005) {
        $d.Text = if ($problem) { "Line is clean - only $problem single spikes" } else { 'Line is clean - no drops, no lag' }
        $d.Tips.Add("If it still lags, it is the game or the server.")
        if (-not $srv) { $d.Tips.Add('Tip: pass the server ip (ping-logger.bat <ip>), then the server gets measured too.') }
        return $d
    }

    $top = 'local'
    foreach ($c in 'inet', 'server', 'all') { if ($score[$c] -gt $score[$top]) { $top = $c } }
    $d.Color = if ($downs) { 'Red' } else { 'Yellow' }
    switch ($top) {
        'local' {
            $d.Text = 'Problem on your side: wifi / cable / router'
            if ($net.Wifi) { $d.Tips.Add('You are on wifi: for a test, use a LAN cable or move closer to the router.') }
            else           { $d.Tips.Add('Try another LAN cable or another port on the router.') }
            $d.Tips.Add('Restart the router once.')
            $d.Tips.Add('Is something downloading in your network right now (Steam, updates, cloud backup)? That can max out the router.')
        }
        'inet' {
            $d.Text = 'Problem at the provider / the line (your router was ok)'
            $d.Tips.Add('Test at different times of day - in the evening the line is often busier.')
            $d.Tips.Add('Check in the router menu (e.g. fritz.box / 192.168.1.1) whether the internet connection got reconnected.')
            if ($k['inet-lag'] -gt $k['inet-down']) { $d.Tips.Add('Lag without drops: is a big upload/download running? A full line means high ping.') }
            $d.Tips.Add('If it stays like this: call your provider - the summary shows time and duration of every drop.')
        }
        'server' {
            $d.Text = 'Problem at the server or the route to it - your line is ok'
            $d.Tips.Add('Pick another server / region in the game or test again later.')
        }
        'all' {
            $d.Text = 'Connection drops - router does not answer ping, cause unclear'
            $d.Tips.Add('Check the lights on the router / modem, restart the router once.')
        }
    }
    $d
}

# ---- summary (file + end screen) -------------------------------------------------------
function Get-Summary([bool]$final) {
    $L = New-Object 'System.Collections.Generic.List[string]'
    $now = Get-Date
    $L.Add('Ping Logger - Summary' + $(if ($final) { '' } else { '   (interim result, still running)' }))
    $L.Add('=' * 72)
    $L.Add('Start:     ' + $S.Start.ToString('dd.MM.yyyy HH:mm:ss'))
    $L.Add('As of:     ' + $now.ToString('dd.MM.yyyy HH:mm:ss') + '   (duration ' + (Clock ($now - $S.Start)) + ')')
    $L.Add('Network:   ' + $S.NetText)
    if ($net.Vpn) { $L.Add('VPN:       ' + $net.Vpn) }
    if ($S.ServerHost) { $L.Add('Server:    ' + $S.ServerHost + ' (' + $srv.IP + ')') }
    $L.Add("Limits:    spike = more than $spike ms above normal, lost = no answer after $timeout ms")
    $L.Add('')
    $L.Add(('{0,-11}{1,-16}{2,9}{3,10}{4,9}{5,6}{6,6}{7,6}{8,9}{9,11}' -f 'Target', 'IP', 'sent', 'lost', 'loss', 'avg', 'min', 'max', 'jitter', 'spikes'))
    foreach ($t in $targets) {
        $st = Get-Stats $t
        $line = '{0,-11}{1,-16}{2,9}{3,10}{4,9}{5,6}{6,6}{7,6}{8,9}{9,11}' -f $t.Label, $t.IP, $t.Sent, ($t.Sent - $t.Recv),
            ($st.Loss.ToString('N1') + ' %'), (Num-Text $st.Avg), (Num-Text $st.Min), (Num-Text $st.Max),
            $(if ($st.Jit -ge 0) { "$($st.Jit) ms" } else { '-' }), $t.Spikes
        if ($st.Blocked) { $line += '   <- does not answer ping (blocks ICMP), not counted' }
        $L.Add($line)
    }
    $L.Add('')

    $d = Get-Diagnosis
    $L.Add('Diagnosis')
    $L.Add('---------')
    $L.Add('>> ' + $d.Text)
    $L.Add('   ' + $d.Detail)
    foreach ($x in $d.Tips)  { $L.Add('   - ' + $x) }
    foreach ($x in $d.Notes) { $L.Add('   * ' + $x) }
    $L.Add('')

    $evs = $S.Events.ToArray()
    if ($S.Cur) { $evs += $S.Cur }
    $L.Add("Events ($($evs.Count))")
    $L.Add('----------')
    if (-not $evs.Count) { $L.Add('(none)') }
    foreach ($e in $evs) {
        $k = $KINDS[$e.Kind]
        $L.Add(('{0:HH:mm:ss} - {1:HH:mm:ss}  {2,9}   {3}  ({4})' -f $e.Start, $e.End, (Dur-Text $e.Secs), $k.Text, $k.Why))
    }
    $L.Add('')

    $L.Add('How to read this')
    $L.Add('----------------')
    $L.Add('Router      = path PC -> router (wifi/cable). If it already stutters here, it is on your side.')
    $L.Add('Cloudflare  = PC -> router -> provider -> internet. Google the same, as a second opinion.')
    $L.Add('  + Google    Stutters here but not at the router: provider / line.')
    $L.Add('Server      = your game server (if given). If only that one stutters, your line is ok.')
    $L.Add('Ping        = how long a packet takes there and back. Games: under 30 ms great, from 100 ms you notice it.')
    $L.Add('Jitter      = how much the ping jumps from second to second. Under 5 ms great, from 15 ms you notice it.')
    $L.Add('Loss        = pings without an answer. 0 % is normal, even 1-2 % is noticeable in games.')
    $L.Add("Spikes      = ping more than $spike ms above normal (median of the last 60 s) = lag spike.")
    $L.Add('Events      = seconds in which Cloudflare AND Google were down / lagging at the same time.')
    $L.Add('              Two independent targets at the same time is no accident, it is your line.')
    $L.Add('Single lost router pings with otherwise good internet are harmless: routers only answer pings on the side.')
    $L.Add("Raw data:   $($S.CsvName) (one line per ping, opens directly in Excel)")
    $L
}

function Write-Summary([bool]$final) {
    [IO.File]::WriteAllLines($S.SumPath, [string[]]@(Get-Summary $final), $S.Enc)
}

# ---- live view ---------------------------------------------------------------------------
function W([string]$text, [string]$color = 'Gray') {
    $room = $S.Width - 1 - $S.Col
    if ($room -le 0 -or -not $text) { return }
    if ($text.Length -gt $room) { $text = $text.Substring(0, $room) }
    Write-Host $text -NoNewline -ForegroundColor $color
    $S.Col += $text.Length
}
function NL {
    $pad = $S.Width - 1 - $S.Col
    if ($pad -gt 0) { Write-Host (' ' * $pad) -NoNewline }
    Write-Host ''
    $S.Col = 0; $S.Lines++
}

function Write-Spark($t, [int]$w) {
    $vals = $t.Recent; $n = $vals.Count
    $from = [Math]::Max(0, $n - $w)
    $pad = $w - ($n - $from)                  # newest second is always on the right
    if ($pad -gt 0) { W (' ' * $pad) }
    $run = ''; $runC = ''
    for ($i = $from; $i -lt $n; $i++) {
        $v = $vals[$i]; $c = Ms-Color $v
        if ($run -and $c -ne $runC) { W $run $runC; $run = '' }
        $runC = $c; $run += Spark-Char $v
    }
    if ($run) { W $run $runC }
}

function Show-Frame {
    $w = [Console]::WindowWidth; $h = [Console]::WindowHeight
    if ($w -ne $S.Width -or $h -ne $S.Height) { $S.Width = $w; $S.Height = $h; Clear-Host; $S.PrevLines = 0 }
    [Console]::SetCursorPosition(0, 0)
    $S.Lines = 0; $S.Col = 0

    W ' Ping Logger' 'White'
    W "   running for $(Clock ((Get-Date) - $S.Start))"
    if ($S.EndAt) {
        $left = $S.EndAt - (Get-Date)
        if ($left -lt [TimeSpan]::Zero) { $left = [TimeSpan]::Zero }
        W "  ($(Clock $left) left)"
    }
    W "   $($S.NetText)"
    W '   Q = quit' 'DarkGray'
    NL
    W " Log: ping-logs\$($S.CsvName)" 'DarkGray'
    if ($S.ServerHost) { W "   Server: $($S.ServerHost)" 'DarkGray' }
    NL
    if ($net.Vpn) { W " VPN active: $($net.Vpn) - a higher ping is normal" 'DarkYellow' }
    NL

    $sw = [Math]::Min(60, $S.Width - 86)
    W (' {0,-26}{1,7}{2,6}{3,6}{4,6}{5,9}{6,9}{7,11}' -f 'Target', 'Ping', 'avg', 'min', 'max', 'Jitter', 'Loss', 'Spikes') 'DarkGray'
    if ($sw -ge 8) { W "   last $sw s" 'DarkGray' }
    NL
    foreach ($t in $targets) {
        $st = Get-Stats $t
        W (' {0,-11}{1,-15}' -f $t.Label, $t.IP) 'White'
        W ('{0,7}' -f $(if ($t.Sent) { Ms-Text $t.Last } else { '-' })) $(if ($t.Sent) { Ms-Color $t.Last } else { 'DarkGray' })
        if ($st.Blocked) { W '   not answering - probably blocks ping (ICMP), not counted' 'DarkYellow'; NL; continue }
        W ('{0,6}{1,6}{2,6}' -f (Num-Text $st.Avg), (Num-Text $st.Min), (Num-Text $st.Max))
        W ('{0,9}' -f $(if ($st.Jit -ge 0) { "$($st.Jit) ms" } else { '-' })) $(if ($st.Jit -gt 15) { 'Yellow' } else { 'Gray' })
        W ('{0,9}' -f ($st.Loss.ToString('N1') + ' %')) $(if ($st.Loss -eq 0) { 'Green' } elseif ($st.Loss -lt 2) { 'Yellow' } else { 'Red' })
        W ('{0,11}' -f $t.Spikes) $(if ($t.Spikes) { 'Yellow' } else { 'Gray' })
        if ($sw -ge 8) { W '   '; Write-Spark $t $sw }
        NL
    }
    NL

    $d = Get-Diagnosis
    W ' Diagnosis: ' 'White'; W $d.Text $d.Color; NL
    W (' ' + $d.Detail) 'DarkGray'; NL
    NL

    $evs = $S.Events.ToArray()
    if ($S.Cur) { $evs += $S.Cur }
    $maxEv = [Math]::Max(0, [Math]::Min(8, $S.Height - 13 - $targets.Count))
    if (-not $evs.Count) { W ' Events: none yet' 'DarkGray'; NL }
    else {
        W (" Events: $($evs.Count)" + $(if ($evs.Count -gt $maxEv) { "  (the last $maxEv, all of them are in the summary)" } else { '' })) 'White'
        NL
        foreach ($e in @($evs | Select-Object -Last $maxEv)) {
            $k = $KINDS[$e.Kind]
            W ('   {0:HH:mm:ss}  {1,9}   ' -f $e.Start, (Dur-Text $e.Secs))
            W $k.Text $(if ($k.Down) { 'Red' } else { 'Yellow' })
            W "  ($($k.Why))" 'DarkGray'
            if ([object]::ReferenceEquals($e, $S.Cur)) { W '  still going ...' 'White' }
            NL
        }
    }
    NL

    $g = $SPARK
    W (" Graph: 1 char = 1 second   $($g[0]) <5  $($g[1]) <10  $($g[2]) <20  $($g[3]) <35  $($g[4]) <50  $($g[5]) <80  $($g[6]) <120  $($g[7]) more ms   $LOST = lost") 'DarkGray'
    NL
    W " Spikes = more than $spike ms above normal   Jitter = how much the ping jumps   Loss = pings without an answer" 'DarkGray'
    NL

    while ($S.Lines -lt $S.PrevLines) { NL }   # wipe leftovers of a longer previous frame
    $S.PrevLines = $S.Lines
}

# plain mode (output goes into a file / pipe): one line per second
function Write-TickLine {
    $parts = foreach ($t in $targets) {
        $v = if ($t.Lost) { 'lost' } else { Ms-Text $t.Last }
        if ($t.IsSpike) { $v += ' (spike)' }
        '{0} {1}' -f $t.Label, $v
    }
    Write-Host ('{0:HH:mm:ss}  {1}' -f (Get-Date), ($parts -join '  |  '))
}

function Test-Quit {
    if (-not $interactive) { return $false }
    while ([Console]::KeyAvailable) {
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq 'Q' -or $k.Key -eq 'Escape') { return $true }
        if ($k.Key -eq 'C' -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $true }
    }
    $false
}

# ---- main -----------------------------------------------------------------------------------
function Start-Logger {
    Write-Host '=== Ping Logger ===' -ForegroundColor White
    Info 'looking for the router ...'

    $S = @{
        Start = Get-Date; EndAt = $null; Ticks = 0; Cur = $null
        Events = New-Object 'System.Collections.Generic.List[object]'
        KindTicks = @{}; Width = 0; Height = 0; Col = 0; Lines = 0; PrevLines = 0
        Csv = $null; CsvName = ''; SumPath = ''; NetText = ''; ServerHost = ''
        Enc = New-Object Text.UTF8Encoding($true)
    }
    foreach ($k in $KINDS.Keys) { $S.KindTicks[$k] = 0 }

    $srvAddr = $null
    if ($server) {
        $ip = $null
        if ([Net.IPAddress]::TryParse($server, [ref]$ip)) { $srvAddr = $ip }
        else {
            try {
                $srvAddr = [Net.Dns]::GetHostAddresses($server) |
                           Where-Object { $_.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork } | Select-Object -First 1
            } catch {}
            if (-not $srvAddr) { Bad "Server '$server' not found - typo or no internet right now?"; return }
            $S.ServerHost = $server
        }
    }

    $net = Get-NetInfo
    $S.NetText = if ($net.Gateway) { "$($net.Kind): $($net.Adapter)" } else { 'no router found' }

    $targets = New-Object 'System.Collections.Generic.List[object]'
    $router = $null
    if ($net.Gateway) { $router = New-Target 'Router' $net.Gateway 'router'; $targets.Add($router) }
    $inet = @(
        (New-Target 'Cloudflare' ([Net.IPAddress]::Parse('1.1.1.1')) 'inet'),
        (New-Target 'Google'     ([Net.IPAddress]::Parse('8.8.8.8')) 'inet')
    )
    foreach ($t in $inet) { $targets.Add($t) }
    $srv = $null
    if ($srvAddr) { $srv = New-Target 'Server' $srvAddr 'server'; $targets.Add($srv) }

    # the only thing that gets written: ping-logs\ next to this file
    [void][IO.Directory]::CreateDirectory($env:PL_DIR)
    $stamp = $S.Start.ToString('yyyy-MM-dd_HH-mm-ss')
    $S.CsvName = "ping_$stamp.csv"
    $S.SumPath = Join-Path $env:PL_DIR "ping_${stamp}_summary.txt"
    $S.Csv = New-Object IO.StreamWriter((Join-Path $env:PL_DIR $S.CsvName), $false, $S.Enc)
    $S.Csv.AutoFlush = $true                # every line is on disk right away, even if the window gets closed
    $S.Csv.WriteLine('Time;Target;IP;ms;Status')

    $buffer = New-Object byte[] 32          # same size as windows ping
    $popts  = New-Object Net.NetworkInformation.PingOptions
    if ($minutes -gt 0) { $S.EndAt = $S.Start.AddMinutes($minutes) }

    $oldCtrlC = $null; $oldCursor = $null
    if ($live) {
        # only for this window, both get set back at the end
        try { $oldCtrlC = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch { $oldCtrlC = $null }
        try { $oldCursor = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { $oldCursor = $null }
        Clear-Host
    } else {
        Info "$($S.NetText)"
        Info ('Targets: ' + (($targets | ForEach-Object { "$($_.Label) $($_.IP)" }) -join ', '))
        Info "Log: $(Join-Path $env:PL_DIR $S.CsvName)"
        Write-Host ''
    }

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $next = 0L; $quit = $false
    try {
        while (-not $quit) {
            Invoke-Tick
            if ($live) { Show-Frame } else { Write-TickLine }
            if ($S.Ticks % 30 -eq 0) { Write-Summary $false }   # so nothing is lost if the window gets closed with X
            if ($S.EndAt -and (Get-Date) -ge $S.EndAt) { break }
            $next += 1000
            if ($next -lt $clock.ElapsedMilliseconds) { $next = $clock.ElapsedMilliseconds }
            while ($clock.ElapsedMilliseconds -lt $next) {
                if (Test-Quit) { $quit = $true; break }
                Start-Sleep -Milliseconds 30
            }
        }
    } finally {
        if ($null -ne $oldCtrlC)  { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
        if ($null -ne $oldCursor) { try { [Console]::CursorVisible = $oldCursor } catch {} }
        if ($S.Cur) { $S.Events.Add($S.Cur); $S.Cur = $null }
        try { $S.Csv.Dispose() } catch {}
        foreach ($t in $targets) { try { $t.Pinger.Dispose() } catch {} }
        try { Write-Summary $true } catch {}
    }

    if ($live) { Clear-Host } else { Write-Host '' }
    $d = Get-Diagnosis
    foreach ($l in (Get-Summary $true)) {
        $c = 'Gray'
        if ($l.StartsWith('>> ')) { $c = $d.Color }
        elseif ($l -match '^(Ping Logger|Diagnosis|Events|How to read this)') { $c = 'Cyan' }
        Write-Host $l -ForegroundColor $c
    }
    Write-Host ''
    Ok "Saved in $env:PL_DIR"
    Info $S.CsvName
    Info (Split-Path -Leaf $S.SumPath)
    Info 'Delete the logs again: ping-logger.bat clean'
}

try {
    if ($mode -eq 'clean') { Clear-Logs } else { Start-Logger }
} catch {
    Write-Host ''
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.InvocationInfo.PositionMessage -ForegroundColor DarkGray
}
Done
