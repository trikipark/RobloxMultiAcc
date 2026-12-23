# One foreground client at a time. Named accounts keep their deadline across rejoins.
$script:BossNext = @{}
$script:RaidChoices = @('Infinite', 'Arsenal Horror', 'Siege Golem', 'Twin Devils')
$script:RaidChecks = @{}
function Get-RaidIndex($value) {
    if ([string]$value -match '^[1-3]$') { return [int]$value }
    return 0
}
function Test-BossRushEnabled($account) {
    if ($null -eq $account) { return $true }
    if ($account -is [hashtable]) {
        if (!$account.ContainsKey('BossRush') -or $null -eq $account['BossRush']) { return $true }
        return [bool]$account['BossRush']
    }
    if ($null -eq $account.PSObject.Properties['BossRush'] -or $null -eq $account.BossRush) { return $true }
    return [bool]$account.BossRush
}
$script:BossLayout = $null
$script:BossWorker = Join-Path $PSScriptRoot 'BossRush.ahk'
$script:BossExe = Join-Path $env:ProgramFiles 'AutoHotkey\v2\AutoHotkey64.exe'

function Import-BossDeadlines($saved, $utc) {
    foreach ($entry in $saved.PSObject.Properties) {
        $ticks = 0L
        if ($entry.Name -notmatch '^(account/.+|raid/.+|client/\d+/\d+)$') { continue }
        if ([long]::TryParse([string]$entry.Value, [ref]$ticks) -and $ticks -gt $utc.Ticks) {
            $script:BossNext[$entry.Name] = $ticks
        }
    }
}

function Get-BossClientKey($client) {
    $started = Get-StartTime $client
    if ($started) { return "client/$($client.Id)/$($started.ToUniversalTime().Ticks)" }
}

function Sync-BossBinding($name, $client, $utc) {
    $deadline = $script:BossNext["account/$name"]
    if ($deadline -le $utc.Ticks) { return }
    $clientKey = Get-BossClientKey $client
    if ($clientKey -and $script:BossNext[$clientKey] -lt $deadline) {
        $script:BossNext[$clientKey] = $deadline
        Save-Config
    }
}

function Get-BossTarget($clients, $utc) {
    $raidTarget = $null
    foreach ($client in ($clients | Sort-Object { Get-StartTime $_ })) {
        if ($client.MainWindowHandle -eq [IntPtr]::Zero -or $script:Logs[$client.Id].Reason) { continue }
        $name = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $client.Id } | Select-Object -First 1).Key
        $acct = if ($name) { Find-Account $name } else { $null }
        if ($acct -and !(Test-BossRushEnabled $acct)) { continue }
        $clientKey = Get-BossClientKey $client
        if (!$name -and !$clientKey) { continue }
        $key = if ($name) { "account/$name" } else { $clientKey }
        $target = @{ Key = $key; ClientKey = $clientKey; Label = $(if ($name) { $name } else { "PID $($client.Id)" }); Handle = [long]$client.MainWindowHandle; Raid = 0 }
        if ($script:BossNext[$key] -le $utc.Ticks -and (!$clientKey -or $script:BossNext[$clientKey] -le $utc.Ticks)) { return $target }
        # Give all due Rush checks priority. Only a bound account can start a raid.
        if ($raidTarget -or !$name -or !$clientKey -or $script:BossNext["raid/$key"] -le $utc.AddSeconds(45).Ticks) { continue }
        $raid = Get-RaidIndex $acct.Raid
        if (!$raid -or $script:RaidChecks["$clientKey/$raid"] -gt $utc.Ticks) { continue }
        $target.Raid = $raid
        $raidTarget = $target
    }
    return $raidTarget
}

function Set-BossResult($target, $code, $utc) {
    if ($target.Raid) {
        $retry = $utc.AddMinutes(1)
        $message = switch ($code) {
            30 { $retry = [datetime]::new($script:BossNext[$target.Key], [DateTimeKind]::Utc); 'raid HUD detected' }
            31 { $retry = $utc.AddSeconds(30); 'waiting for Infinite waves' }
            32 { 'boss selection or Abyss unverified' }
            33 { 'Auto Raid ON unverified' }
            34 { 'Play Solo clicked, raid HUD unconfirmed' }
            default { "navigation interrupted (code $code)" }
        }
        $script:RaidChecks["$($target.ClientKey)/$($target.Raid)"] = $retry.Ticks
        Write-Log "Raid ($($target.Label), $($script:RaidChoices[$target.Raid])): $message. Rush deadline unchanged."
        return
    }
    $minutes = 2
    $result = switch ($code) {
        0  { $minutes = 60; 'Start Rush clicked, menu closed' }
        10 { $minutes = 5; 'resting' }
        11 { 'no Play button or known menu visible' }
        35 { 'could not confirm leaving raid' }
        22 { 'Boss Rush menu visible but neither Start Rush nor Resting recognized' }
        12 { $minutes = 5; 'start unconfirmed' }
        13 { 'window moved or lost focus' }
        16 { 'click skipped: another window covered the button' }
        17 { 'click skipped: mouse moved or left button already held' }
        18 { 'Play still visible after clicking the swords' }
        19 { 'Start a Rush click sent, Boss Rush menu not detected' }
        21 { 'Play disappeared but Start a Rush was not recognized' }
        default { "worker error $code" }
    }
    $next = $utc.AddMinutes($minutes)
    foreach ($key in @($script:BossNext.Keys)) {
        if ($script:BossNext[$key] -le $utc.Ticks) { $script:BossNext.Remove($key) }
    }
    $script:BossNext[$target.Key] = $next.Ticks
    if ($target.Key -like 'account/*' -and $code -in 0,10) {
        $script:BossNext["raid/$($target.Key)"] = $next.Ticks
        foreach ($i in 1..3) { $script:RaidChecks["$($target.ClientKey)/$i"] = $utc.AddSeconds(30).Ticks }
    } else {
        $script:BossNext.Remove("raid/$($target.Key)")
    }
    # Manager restarts lose account bindings even when the same process stays open.
    if ($target.ClientKey) { $script:BossNext[$target.ClientKey] = $next.Ticks }
    Write-Log "Boss Rush ($($target.Label)): $result. Next check $($next.ToLocalTime().ToString('HH:mm:ss'))."
}

function Sync-BossLayout($clients, $now) {
    # A rejoin can replace a handle without changing the number of windows.
    $windows = @($clients | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
    if (!$windows.Count) { $script:BossLayout = $null; return $false }
    $ids = @($windows | ForEach-Object { "$($_.Id)/$($_.MainWindowHandle)" } | Sort-Object)
    $key = "$($script:cmbScreen.SelectedIndex):$($ids -join ',')"
    if ($script:BossLayout.Key -ne $key) {
        $script:BossLayout = @{ Key = $key; After = $now.AddSeconds(4); Tiled = $false }
    }
    if ($script:InstallerBusy -or $now -lt $script:BossLayout.After) { return $false }
    if (!$script:BossLayout.Tiled) {
        # Allow the game to redraw after resizing. Back off on a failed placement.
        $script:BossLayout.After = $now.AddSeconds(10)
        if (Invoke-Tile $windows) {
            $script:BossLayout.Tiled = $true
            $script:BossLayout.After = $now.AddSeconds(2)
        }
        return $false
    }
    # Let the manager finish assigning accounts before using their cooldowns.
    return (!$script:Pending.Count -and !$script:Queue.Count -and $now -ge $script:LaunchAfter)
}

function Update-BossSchedule($clients) {
    if ($Snapshot -or !$script:chkBoss.Checked -or $script:Boss.Running -or $script:Boss.Recording) { return }
    if (!(Sync-BossLayout $clients (Get-Date))) { return }
    $target = Get-BossTarget $clients ([datetime]::UtcNow)
    if (!$target) { return }
    if (!(Test-Path $script:BossExe) -or !(Test-Path $script:BossWorker)) {
        Write-Log 'Boss Rush needs AutoHotkey v2 (64-bit) and BossRush.ahk.'
        $script:chkBoss.Checked = $false
        return
    }
    $script:Boss.Running = $true
    $script:Boss.Abort = $false
    $worker = $null
    $cancel = $null
    try {
        Set-BossUi
        $code = 13
        $needsFocus = ![Tiler]::IsForeground($target.Handle)
        if ([Tiler]::Focus($target.Handle)) {
            Wait-Ui 850
            if ($script:Boss.Abort) { return }
            if (![Tiler]::IsForeground($target.Handle)) { Set-BossResult $target 13 ([datetime]::UtcNow); Save-Config; return }
            $eventName = 'Local\BossRushStop-' + [guid]::NewGuid()
            $cancel = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $eventName)
            $argsText = '/ErrorStdOut "' + $script:BossWorker + '" ' + $target.Handle + ' ' + $eventName
            if ($needsFocus) { $argsText += ' focus' }
            if ($target.Raid) { $argsText += " raid$($target.Raid)" }
            $worker = Start-Process -FilePath $script:BossExe -ArgumentList $argsText -WindowStyle Hidden -PassThru
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while (!$worker.HasExited -and !$script:Boss.Abort -and $watch.Elapsed.TotalSeconds -lt 30) { Wait-Ui 50 }
            if ($script:Boss.Abort) { return }
            $code = if ($worker.HasExited) { $worker.ExitCode } else { 15 }
        }
        Set-BossResult $target $code ([datetime]::UtcNow)
        Save-Config
    } catch {
        Write-Log "Boss Rush paused: $($_.Exception.Message)"
        $script:chkBoss.Checked = $false
    } finally {
        if ($worker) {
            if (!$worker.HasExited) {
                # Prevent new presses and let a held mouse button release before stopping.
                [void]$cancel.Set()
                if (!$worker.WaitForExit(500)) { try { $worker.Kill() } catch {} }
            }
            $worker.Dispose()
        }
        if ($cancel) { $cancel.Dispose() }
        $script:Boss.Running = $false
        Set-BossUi
    }
}
