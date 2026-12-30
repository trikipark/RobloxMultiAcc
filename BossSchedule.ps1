# One foreground client at a time. Named accounts keep their deadline across rejoins.
$script:BossNext = @{}
$script:RaidChoices = @('Infinite', 'Arsenal Horror', 'Siege Golem', 'Owl Empress')
$script:RaidChecks = @{}
$script:LastActivity = @{}   # account name -> UTC ticks of last macro/user activity (for 15m anti-AFK)
$script:AfkRetryAt = @{}     # account name -> UTC ticks to retry anti-AFK after a transient skip
$script:ElementalActive = @{} # account name -> $true (transient; always starts off on launch)
$script:ElementalState = @{}  # account name -> @{ Wins; Retries; Status; Color; Stopped; Unconfirmed; CooldownUntil }
$script:ElementalLimitChoices = @('Until out of keys', '5 wins', '10 wins', '25 wins', '50 wins', '100 wins', 'Custom...')
$script:ElementalLimitValues  = @(0, 5, 10, 25, 50, 100)
# Macros wait while an edit window is open, so they do not take the mouse and keyboard from you.
# Two minutes at most: a forgotten window must not stop them for good.
$script:EditHoldUntil = [datetime]::MinValue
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
# Pixelmas is a limited event: Krampus on Blizzard, in place of each included account's own raid.
$script:PixelmasRaid = 4
$script:PixelmasState = @{}   # account name -> what its last check found, for the Pixelmas tab
function Test-PixelmasEnabled($account) { if ($null -eq $account -or $null -eq $account.Pixelmas) { $true } else { [bool]$account.Pixelmas } }
function Test-NewAccount($account) {
    if ($null -eq $account) { return $false }
    if ($account -is [hashtable]) {
        if (!$account.ContainsKey('NewAccount') -or $null -eq $account['NewAccount']) { return $false }
        return [bool]$account['NewAccount']
    }
    if ($null -eq $account.PSObject.Properties['NewAccount'] -or $null -eq $account.NewAccount) { return $false }
    return [bool]$account.NewAccount
}
# Slots in the game's Food Bag, left to right and top to bottom.
$script:FoodChoices = @('Onigiri', 'Dango', 'Taiyaki', 'Ramen', 'Meat on Bone', 'Deluxe Sushi', 'Fire Curry', 'Celestial Shaved Ice', 'Dragon Bun', 'Cosmic Parfait')
function Get-FoodHours($value) {   # hours to fill up to; one food lasts an hour, five is the game's limit
    if ([string]$value -match '^[1-5]$') { return [int]$value }
    return 0
}
function Get-FoodType($value) {
    if ([string]$value -match '^([1-9]|10)$') { return [int]$value }
    return 1
}
$script:BossLayout = $null
$script:BossWorker = Join-Path $PSScriptRoot 'BossRush.ahk'
$script:BossExe = Join-Path $env:ProgramFiles 'AutoHotkey\v2\AutoHotkey64.exe'

function Import-BossDeadlines($saved, $utc) {
    foreach ($entry in $saved.PSObject.Properties) {
        $ticks = 0L
        if ($entry.Name -notmatch '^(account/.+|raid/.+|food/.+|client/\d+/\d+)$') { continue }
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

# Which game belongs to which account, for config.json.
function Get-ClientLinks {
    $links = @{}
    foreach ($name in @($script:Bindings.Keys)) { if ($script:Bindings[$name].Key) { $links[$name] = $script:Bindings[$name].Key } }
    return $links
}

# Links accounts to the games that stayed open while the manager restarted.
# The key holds the process ID and its start time, so another game that got the same ID never matches.
function Restore-ClientLinks($saved, $clients) {
    if ($null -eq $saved) { return }
    foreach ($entry in $saved.PSObject.Properties) {
        if (!$entry.Value -or !(Find-Account $entry.Name)) { continue }
        foreach ($client in $clients) {
            if ((Get-BossClientKey $client) -ne [string]$entry.Value) { continue }
            $script:Bindings[$entry.Name] = @{ Pid = $client.Id; At = (Get-StartTime $client); Key = [string]$entry.Value }
            break
        }
    }
}

function Get-BossTarget($clients, $utc, $rush = $true, $feed = $false, $pixelmas = $false) {
    if (Test-AnyElementalActive) { return $null }
    $raidTarget = $null
    $feedTarget = $null
    foreach ($client in ($clients | Sort-Object { Get-StartTime $_ })) {
        if ($client.MainWindowHandle -eq [IntPtr]::Zero -or $script:Logs[$client.Id].Reason -or $script:Logs[$client.Id].HungTicks) { continue }
        $name = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $client.Id } | Select-Object -First 1).Key
        $acct = if ($name) { Find-Account $name } else { $null }
        $rushOn = $rush -and (!$acct -or (Test-BossRushEnabled $acct))
        # Only a bound account has a food setting to follow.
        $hours = if ($feed -and $acct) { Get-FoodHours $acct.Food } else { 0 }
        $pixelmasOn = $pixelmas -and (!$acct -or (Test-PixelmasEnabled $acct))
        if (!$rushOn -and !$hours -and !$pixelmasOn) { continue }
        $clientKey = Get-BossClientKey $client
        if (!$name -and !$clientKey) { continue }
        $key = if ($name) { "account/$name" } else { $clientKey }
        $target = @{ Key = $key; ClientKey = $clientKey; Label = $(if ($name) { $name } else { "PID $($client.Id)" }); Handle = [long]$client.MainWindowHandle; Raid = 0; Feed = 0 }
        if ($rushOn -and $script:BossNext[$key] -le $utc.Ticks -and (!$clientKey -or $script:BossNext[$clientKey] -le $utc.Ticks)) { return $target }
        if ($hours -and !$feedTarget -and $script:BossNext["food/$key"] -le $utc.Ticks) {
            $feedTarget = $target.Clone()
            $feedTarget.Feed = $hours
            $feedTarget.Food = Get-FoodType $acct.FoodType
        }
        # Give all due Rush checks priority, then food, then raids.
        if ($raidTarget -or !$clientKey) { continue }
        if ($pixelmasOn) {
            # Works without Boss Rush. With it, do not enter a raid that a Rush is about to leave.
            if ($rushOn -and [math]::Max([long]$script:BossNext[$key], [long]$script:BossNext[$clientKey]) -le $utc.AddSeconds(45).Ticks) { continue }
            $raid = $script:PixelmasRaid
        } else {
            # Only a bound account has a raid of its own.
            if (!$rushOn -or !$name -or $script:BossNext["raid/$key"] -le $utc.AddSeconds(45).Ticks) { continue }
            $raid = Get-RaidIndex $acct.Raid
        }
        if (!$raid -or $script:RaidChecks["$clientKey/$raid"] -gt $utc.Ticks) { continue }
        $target.Raid = $raid
        $raidTarget = $target
    }
    if ($feedTarget) { return $feedTarget }
    return $raidTarget
}

# A check only starts once its deadline has passed. If the deadline is ahead again when the check ends,
# you set it by hand meanwhile, and your time wins over the usual one.
function Get-NextCheck($key, $utc, $minutes) {
    $ticks = [long]$script:BossNext[$key]
    if ($ticks -gt $utc.Ticks) { return [datetime]::new($ticks, [DateTimeKind]::Utc) }
    return $utc.AddMinutes($minutes)
}

# Exit codes are listed at the top of Food.ahk.
function Set-FeedResult($target, $code, $utc) {
    $minutes = 5
    $food = $script:FoodChoices[$target.Food - 1]
    $result = switch ($code) {
        { $_ -ge 1000 -and $_ -lt 7000 } {
            $eaten = [math]::Floor($code / 1000) - 1
            $rest = $code % 1000
            $minutes = [math]::Max(1, $rest % 500)
            $text = if ($eaten) { "ate $eaten $food" } else { "$food is already full" }
            if ($rest -ge 500) { $text += ', replacing another food' }
            $text += " ($(Format-FoodTime $minutes) left)"
            # A refill counts as full from five minutes short.
            if ($minutes -lt 60 * $target.Feed - 5) { $text += ", not enough for $($target.Feed) hours" }
            $text
            break
        }
        40 { $minutes = 30; "no $food left to eat" }
        46 { 'waiting for the Food Bag, could not open it' }
        47 { "could not read the $food button, nothing eaten" }
        48 { "could not read the $food timer, nothing eaten" }
        49 { $minutes = 30; "clicked EAT on $food but could not confirm it" }
        { $_ -in 13,16,17 } { $minutes = 2; 'interrupted (window or mouse moved)' }
        default { "worker error $code" }
    }
    $next = Get-NextCheck "food/$($target.Key)" $utc $minutes
    $script:BossNext["food/$($target.Key)"] = $next.Ticks
    Write-Log "Auto Feed ($($target.Label)): $result. Next check $($next.ToLocalTime().ToString('HH:mm:ss'))."
}
function Format-FoodTime($minutes) { '{0}:{1:00}' -f [math]::Floor($minutes / 60), ($minutes % 60) }

# Look at every account's food now instead of waiting for its timer.
function Reset-FeedTimers {
    foreach ($key in @($script:BossNext.Keys)) { if ($key -like 'food/*') { $script:BossNext.Remove($key) } }
}

# Look at every client now instead of waiting for its next Pixelmas check.
function Reset-PixelmasTimers {
    foreach ($key in @($script:RaidChecks.Keys)) { if ($key -like "*/$($script:PixelmasRaid)") { $script:RaidChecks.Remove($key) } }
    $script:PixelmasState.Clear()
}

# Parses manual timer input into whole minutes (0..1440), or $null if invalid.
# Accepts: 0 / due / now, plain minutes (45), h:mm (2:30), or Xh Ym (2h 30m, 2h, 30m).
function Parse-ManualMinutes([string]$text) {
    $t = "$text".Trim()
    if (-not $t) { return $null }
    if ($t -imatch '^(0|due|now)$') { return 0 }
    if ($t -match '^[0-9]+$') {
        $n = 0L
        if ([long]::TryParse($t, [ref]$n) -and $n -ge 0 -and $n -le 1440) { return [int]$n }
        return $null
    }
    if ($t -match '^([0-9]{1,2}):([0-9]{1,2})$') {
        $h = [int]$Matches[1]; $m = [int]$Matches[2]
        if ($m -ge 60) { return $null }
        $tot = $h * 60 + $m
        if ($tot -le 1440) { return [int]$tot }
        return $null
    }
    if ($t -imatch '^(?:([0-9]+)\s*h)?\s*(?:([0-9]+)\s*m)?$' -and ($Matches[1] -or $Matches[2])) {
        $h = 0L; $m = 0L
        if ($Matches[1]) { if (-not [long]::TryParse($Matches[1], [ref]$h)) { return $null } }
        if ($Matches[2]) { if (-not [long]::TryParse($Matches[2], [ref]$m)) { return $null } }
        if ($h -gt 24 -or $m -gt 1440) { return $null }
        $tot = $h * 60 + $m
        if ($tot -ge 0 -and $tot -le 1440) { return [int]$tot }
        return $null
    }
    return $null
}

# Sets or clears the next scheduled Boss Rush or Auto Feed timer for an account.
# Returns the new UTC [datetime], or $null when set to Due now (0 minutes).
function Set-ManualBossTimer([string]$name, [string]$kind, [int]$minutes, [datetime]$utc, $procs = $null) {
    $clientKey = $null
    if ($script:Bindings -and $script:Bindings.ContainsKey($name)) {
        $bPid = [int]$script:Bindings[$name].Pid
        $pr = if ($null -ne $procs) {
            @($procs) | Where-Object { $_ -and [int]$_.Id -eq $bPid } | Select-Object -First 1
        } else {
            Get-Process -Id $bPid -ErrorAction SilentlyContinue
        }
        if ($pr) { $clientKey = Get-BossClientKey $pr }
    }
    if ($kind -eq 'bossrush') {
        if ($minutes -le 0) {
            $script:BossNext.Remove("account/$name")
            $script:BossNext.Remove("raid/account/$name")
            if ($clientKey) { $script:BossNext.Remove($clientKey) }
            return $null
        }
        $next = $utc.AddMinutes($minutes)
        $script:BossNext["account/$name"] = $next.Ticks
        # Raids wait for a Rush. Move the end of one that is already allowed, but do not allow one here.
        if ($script:BossNext["raid/account/$name"] -gt $utc.Ticks) { $script:BossNext["raid/account/$name"] = $next.Ticks }
        else { $script:BossNext.Remove("raid/account/$name") }
        if ($clientKey) { $script:BossNext[$clientKey] = $next.Ticks }
        return $next
    }
    if ($minutes -le 0) {
        $script:BossNext.Remove("food/account/$name")
        return $null
    }
    $next = $utc.AddMinutes($minutes)
    $script:BossNext["food/account/$name"] = $next.Ticks
    return $next
}

# Exit codes are listed at the top of Pixelmas.ahk.
function Set-PixelmasResult($target, $code, $utc) {
    $minutes = 2
    $result = switch ($code) {
        50 { $minutes = 30; 'Krampus raid started on Blizzard' }
        51 { $minutes = 30; 'Krampus raid already running' }
        52 { $minutes = 0.5; 'waiting for Infinite waves' }
        53 { $minutes = 5; 'no Pixelmas button visible' }
        54 { 'could not open the Pixelmas menu' }
        55 { 'Raid tab or Blizzard unverified, nothing started' }
        56 { 'Play Solo clicked, raid unconfirmed' }
        57 { 'could not leave the other raid' }
        58 { $minutes = 10; 'in a raid it could not read, left running' }
        { $_ -in 13,16,17 } { 'interrupted (window or mouse moved)' }
        default { "worker error $code" }
    }
    $next = $utc.AddMinutes($minutes)
    $script:RaidChecks["$($target.ClientKey)/$($target.Raid)"] = $next.Ticks
    $script:PixelmasState[$target.Label] = @{ Code = $code; Text = $result; Next = $next }
    Write-Log "Pixelmas ($($target.Label)): $result. Next check $($next.ToLocalTime().ToString('HH:mm:ss'))."
}

function Set-BossResult($target, $code, $utc) {
    # Codes where the worker stopped before clicking anything: Roblox saw no input, so the anti-AFK timer keeps running.
    if ($target.Label -and $code -notin 11,13,14,15,16,17,51,52,53,58) { $script:LastActivity[$target.Label] = $utc.Ticks }
    if ($target.Feed) { Set-FeedResult $target $code $utc; return }
    if ($target.Raid -eq $script:PixelmasRaid) { Set-PixelmasResult $target $code $utc; return }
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
    if ($target.Label -and $code -in 0,10) { $script:PixelmasState.Remove($target.Label) }   # its raid was left for the Rush
    $minutes = 2
    $result = switch ($code) {
        0  { $minutes = 65; 'Start Rush clicked, menu closed' }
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
    $next = Get-NextCheck $target.Key $utc $minutes
    foreach ($key in @($script:BossNext.Keys)) {
        if ($script:BossNext[$key] -le $utc.Ticks) { $script:BossNext.Remove($key) }
    }
    $script:BossNext[$target.Key] = $next.Ticks
    if ($target.Key -like 'account/*' -and $code -in 0,10) {
        $script:BossNext["raid/$($target.Key)"] = $next.Ticks
        foreach ($i in 1..4) { $script:RaidChecks["$($target.ClientKey)/$i"] = $utc.AddSeconds(30).Ticks }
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
    $rush = [bool]$script:chkBoss.Checked
    $feed = [bool]$script:chkFood.Checked
    $pixelmas = [bool]$script:chkPixelmas.Checked
    if ($Snapshot -or $script:Cfg.MacrosPaused -or (Test-AnyElementalActive) -or (Get-Date) -lt $script:EditHoldUntil -or (!$rush -and !$feed -and !$pixelmas) -or $script:Boss.Running -or $script:Boss.Recording) { return }
    if (!(Sync-BossLayout $clients (Get-Date))) { return }
    $target = Get-BossTarget $clients ([datetime]::UtcNow) $rush $feed $pixelmas
    if (!$target) { return }
    if (!(Test-Path $script:BossExe) -or !(Test-Path $script:BossWorker)) {
        Write-Log 'Boss Rush, Pixelmas and Auto Feed need AutoHotkey v2 (64-bit) and BossRush.ahk.'
        foreach ($c in $script:chkBoss, $script:chkFood, $script:chkPixelmas) { $c.Checked = $false }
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
            if ($target.Raid) { $argsText += $(if ($target.Raid -eq $script:PixelmasRaid) { ' pixelmas' } else { " raid$($target.Raid)" }) }
            if ($target.Feed) { $argsText += " feed$($target.Food)x$($target.Feed)" }
            $limit = if ($target.Feed) { 75 } elseif ($target.Raid -eq $script:PixelmasRaid) { 75 } else { 30 }   # five foods, or leaving a raid and five menu steps, take a while
            $worker = Start-Process -FilePath $script:BossExe -ArgumentList $argsText -WindowStyle Hidden -PassThru
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while (!$worker.HasExited -and !$script:Boss.Abort -and $watch.Elapsed.TotalSeconds -lt $limit) { Wait-Ui 50 }
            if ($script:Boss.Abort) { return }
            $code = if ($worker.HasExited) { $worker.ExitCode } else { 15 }
        }
        Set-BossResult $target $code ([datetime]::UtcNow)
        Save-Config
    } catch {
        Write-Log "Boss Rush, Pixelmas and Auto Feed paused: $($_.Exception.Message)"
        foreach ($c in $script:chkBoss, $script:chkFood, $script:chkPixelmas) { $c.Checked = $false }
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

function Get-AfkTarget($clients, $utc) {
    $idleSpan = [timespan]::FromMinutes(15).Ticks
    foreach ($client in ($clients | Sort-Object { Get-StartTime $_ })) {
        if ($client.MainWindowHandle -eq [IntPtr]::Zero -or $script:Logs[$client.Id].Reason -or $script:Logs[$client.Id].HungTicks) { continue }
        $name = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $client.Id } | Select-Object -First 1).Key
        if (!$name) { continue }
        $acct = Find-Account $name
        if (!(Test-NewAccount $acct)) { continue }
        if (!$script:LastActivity.ContainsKey($name)) {
            $script:LastActivity[$name] = $utc.Ticks
            continue
        }
        if ($script:AfkRetryAt.ContainsKey($name) -and $script:AfkRetryAt[$name] -gt $utc.Ticks) { continue }
        if (($utc.Ticks - $script:LastActivity[$name]) -ge $idleSpan) {
            return @{ Label = $name; Handle = [long]$client.MainWindowHandle }
        }
    }
    return $null
}

function Update-AfkSchedule($clients) {
    if ($Snapshot -or $script:Boss.Running -or $script:Pending.Count -or $script:Queue.Count -or $script:InstallerBusy) { return }
    $utc = [datetime]::UtcNow
    # Reset idle timer if the user is actively clicking inside a bound New Account window.
    $fg = [Tiler]::Foreground()
    if ($fg -and [Tiler]::KeyDown(0x01)) {
        foreach ($client in $clients) {
            if ([long]$client.MainWindowHandle -eq $fg) {
                $n = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $client.Id } | Select-Object -First 1).Key
                if ($n) { $script:LastActivity[$n] = $utc.Ticks }
                break
            }
        }
    }
    if ($script:Cfg.MacrosPaused -or (Test-AnyElementalActive) -or (Get-Date) -lt $script:EditHoldUntil) { return }   # after the check above, so your own clicks still count as activity
    $target = Get-AfkTarget $clients $utc
    if (!$target) { return }
    if (!(Test-Path $script:BossExe) -or !(Test-Path $script:BossWorker)) { return }
    $script:Boss.Running = $true
    $script:Boss.Abort = $false
    $worker = $null
    $cancel = $null
    try {
        Set-BossUi
        $code = 13
        $needsFocus = ![Tiler]::IsForeground($target.Handle)
        if ([Tiler]::Focus($target.Handle)) {
            Wait-Ui 650
            if ($script:Boss.Abort) { return }
            if ([Tiler]::IsForeground($target.Handle)) {
                $eventName = 'Local\BossRushStop-' + [guid]::NewGuid()
                $cancel = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $eventName)
                $argsText = '/ErrorStdOut "' + $script:BossWorker + '" ' + $target.Handle + ' ' + $eventName
                if ($needsFocus) { $argsText += ' focus' }
                $argsText += ' afk'
                $worker = Start-Process -FilePath $script:BossExe -ArgumentList $argsText -WindowStyle Hidden -PassThru
                $watch = [Diagnostics.Stopwatch]::StartNew()
                while (!$worker.HasExited -and !$script:Boss.Abort -and $watch.Elapsed.TotalSeconds -lt 15) { Wait-Ui 50 }
                if ($script:Boss.Abort) { return }
                $code = if ($worker.HasExited) { $worker.ExitCode } else { 15 }
            }
        }
        $nowUtc = [datetime]::UtcNow
        if ($code -eq 40) {
            $script:LastActivity[$target.Label] = $nowUtc.Ticks
            $script:AfkRetryAt.Remove($target.Label)
            $nextAt = $nowUtc.AddMinutes(15).ToLocalTime().ToString('HH:mm:ss')
            Write-Log "Anti-AFK ($($target.Label)): clicked Play and closed menu. Next check $nextAt."
        } else {
            $script:AfkRetryAt[$target.Label] = $nowUtc.AddMinutes(1).Ticks
            Write-Log "Anti-AFK ($($target.Label)): skipped (code $code), retrying in 1 min."
        }
    } catch {
        $script:AfkRetryAt[$target.Label] = ([datetime]::UtcNow).AddMinutes(1).Ticks
    } finally {
        if ($worker) {
            if (!$worker.HasExited) {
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

# ---------------------------------------------------------------- Elemental Rush (Misc auto-retry)
function Get-ElementalLimit($value) {
    $n = 0
    if ($null -ne $value -and [int]::TryParse([string]$value, [ref]$n) -and $n -ge 0 -and $n -le 9999) { return $n }
    return 0
}

function Format-ElementalLimit([int]$limit) {
    if ($limit -le 0) { return 'Until out of keys' }
    if ($limit -eq 1) { return '1 win' }
    return "$limit wins"
}

function Test-ElementalActive([string]$name) {
    return [bool]($name -and $script:ElementalActive.ContainsKey($name) -and $script:ElementalActive[$name])
}

function Test-AnyElementalActive {
    return $script:ElementalActive.Count -gt 0
}

function Get-ActiveElementalNames {
    return @($script:ElementalActive.Keys | Sort-Object)
}

function Format-ElementalCounts([int]$wins, [int]$retries, [int]$limit) {
    $parts = @()
    if ($limit -gt 0) { $parts += "$wins/$limit wins" }
    elseif ($wins -eq 1) { $parts += '1 win' }
    else { $parts += "$wins wins" }
    if ($retries -gt 0) {
        $parts += $(if ($retries -eq 1) { '1 retry' } else { "$retries retries" })
    }
    return ($parts -join (' ' + [char]0x00B7 + ' '))
}

function Get-ElementalState([string]$name) {
    if (-not $script:ElementalState.ContainsKey($name)) {
        $script:ElementalState[$name] = @{
            Wins = 0; Retries = 0; Status = 'Off'; Color = 'muted'
            Stopped = $false; Unconfirmed = 0; CooldownUntil = [datetime]::MinValue
        }
    }
    return $script:ElementalState[$name]
}

function Set-ElementalEnabled([string]$name, [bool]$on, [string]$reason = '') {
    if (-not $name) { return }
    $st = Get-ElementalState $name
    if ($on) {
        $st.Wins = 0
        $st.Retries = 0
        $st.Unconfirmed = 0
        $st.Stopped = $false
        $st.Status = 'Waiting for popup'
        $st.Color = 'amber'
        $st.CooldownUntil = [datetime]::MinValue
        $script:ElementalActive[$name] = $true
        # Yield any in-flight Boss Rush / raid / food / Pixelmas worker immediately.
        if ($script:Boss -and $script:Boss.Running -and -not $script:Boss.Elemental) {
            $script:Boss.Abort = $true
        }
    } else {
        $script:ElementalActive.Remove($name) | Out-Null
        if ($reason) {
            $st.Status = $reason
            $st.Color = 'muted'
        } elseif (-not $st.Stopped) {
            $st.Status = 'Off'
            $st.Color = 'muted'
        }
        if ($script:Boss -and $script:Boss.Elemental -and $script:Boss.ElementalAccount -eq $name) {
            $script:Boss.Abort = $true
        }
    }
}

function Stop-AllElemental([string]$reason = 'Stopped') {
    foreach ($name in @(Get-ActiveElementalNames)) {
        Set-ElementalEnabled $name $false $reason
    }
}

# Pure decision helper: returns 'click' or 'stop' (without clicking INFINITE).
function Resolve-ElementalDetection([string]$name, [string]$kind, $acct, [datetime]$utc) {
    $st = Get-ElementalState $name
    $limit = if ($acct) { Get-ElementalLimit $acct.ElementalLimit } else { 0 }
    if ($kind -eq 'victory_nokeys') {
        $st.Wins++
        $script:ElementalActive.Remove($name) | Out-Null
        $st.Stopped = $true
        $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
        $st.Status = "Out of keys ($cnt)"
        $st.Color = 'amber'
        Write-Log "Elemental Rush ($name): out of keys ($cnt). Stopped."
        return 'stop'
    }
    if ($kind -eq 'victory' -and $limit -gt 0 -and ($st.Wins + 1) -ge $limit) {
        $st.Wins++
        $script:ElementalActive.Remove($name) | Out-Null
        $st.Stopped = $true
        $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
        $st.Status = "Limit reached ($cnt)"
        $st.Color = 'green'
        Write-Log "Elemental Rush ($name): reached limit ($cnt). Stopped."
        return 'stop'
    }
    return 'click'
}

# Exit codes are listed at the top of ElementalRush.ahk.
function Set-ElementalResult([string]$name, [int]$code, $acct, [datetime]$utc) {
    $st = Get-ElementalState $name
    $limit = if ($acct) { Get-ElementalLimit $acct.ElementalLimit } else { 0 }
    if ($code -in 60, 61, 63) { $script:LastActivity[$name] = $utc.Ticks }
    switch ($code) {
        60 {
            $st.Wins++
            $st.Unconfirmed = 0
            $st.CooldownUntil = $utc.AddSeconds(3)
            $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
            $st.Status = "Watching $([char]0x00B7) $cnt"
            $st.Color = 'green'
            Write-Log "Elemental Rush ($name): clicked Try Again after Victory ($cnt)."
        }
        61 {
            $st.Retries++
            $st.Unconfirmed = 0
            $st.CooldownUntil = $utc.AddSeconds(3)
            $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
            $st.Status = "Watching $([char]0x00B7) $cnt"
            $st.Color = 'green'
            Write-Log "Elemental Rush ($name): clicked Try Again after Defeated ($cnt)."
        }
        62 {
            $st.Wins++
            $script:ElementalActive.Remove($name) | Out-Null
            $st.Stopped = $true
            $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
            $st.Status = "Out of keys ($cnt)"
            $st.Color = 'amber'
            Write-Log "Elemental Rush ($name): out of keys ($cnt). Stopped."
        }
        63 {
            $st.Unconfirmed++
            $st.CooldownUntil = $utc.AddSeconds(3)
            if ($st.Unconfirmed -ge 3) {
                $script:ElementalActive.Remove($name) | Out-Null
                $st.Stopped = $true
                $st.Status = 'Stopped: Try Again unconfirmed'
                $st.Color = 'red'
                Write-Log "Elemental Rush ($name): Try Again unconfirmed 3 times. Stopped."
            } else {
                $st.Status = "Try Again unconfirmed ($($st.Unconfirmed)/3)"
                $st.Color = 'amber'
                Write-Log "Elemental Rush ($name): Try Again unconfirmed ($($st.Unconfirmed)/3)."
            }
        }
        64 {
            $st.Unconfirmed = 0
            $st.CooldownUntil = $utc.AddSeconds(2)
            $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
            $st.Status = if ($st.Wins -gt 0 -or $st.Retries -gt 0) { "Watching $([char]0x00B7) $cnt" } else { 'Waiting for popup' }
            $st.Color = if ($st.Wins -gt 0 -or $st.Retries -gt 0) { 'green' } else { 'amber' }
        }
        { $_ -in 13, 16, 17 } {
            $st.CooldownUntil = $utc.AddSeconds(2)
            $st.Status = 'Interrupted (window or mouse moved)'
            $st.Color = 'amber'
            Write-Log "Elemental Rush ($name): interrupted (window or mouse moved)."
        }
        default {
            $st.CooldownUntil = $utc.AddSeconds(5)
            $st.Status = "Worker error $code"
            $st.Color = 'red'
            Write-Log "Elemental Rush ($name): worker error $code."
        }
    }
}

function Sync-ElementalWatch($clients) {
    foreach ($name in @(Get-ActiveElementalNames)) {
        if (-not (Find-Account $name)) {
            $script:ElementalActive.Remove($name) | Out-Null
            $script:ElementalState.Remove($name) | Out-Null
        }
    }
    $names = New-Object System.Collections.Generic.List[string]
    $hwnds = New-Object System.Collections.Generic.List[long]
    $procMap = @{}
    foreach ($c in @($clients)) { if ($c) { $procMap[[int]$c.Id] = $c } }
    foreach ($name in @(Get-ActiveElementalNames)) {
        $hwnd = 0L
        if ($script:Bindings -and $script:Bindings.ContainsKey($name)) {
            $bPid = [int]$script:Bindings[$name].Pid
            $pr = $procMap[$bPid]
            if ($pr -and $pr.MainWindowHandle -ne [IntPtr]::Zero -and -not $script:Logs[$bPid].Reason -and -not $script:Logs[$bPid].HungTicks) {
                $hwnd = [long]$pr.MainWindowHandle
            }
        }
        $names.Add($name)
        $hwnds.Add($hwnd)
    }
    if ('ElementalWatch' -as [type]) {
        [ElementalWatch]::SetTargets($names.ToArray(), $hwnds.ToArray())
    }
    if ($script:elementalTimer -and -not $script:elementalTimer.IsDisposed) {
        $want = (Test-AnyElementalActive) -and -not $Snapshot -and -not $script:IsPreview
        if ($want -and -not $script:elementalTimer.Enabled) { $script:elementalTimer.Start() }
        elseif (-not $want -and $script:elementalTimer.Enabled) { $script:elementalTimer.Stop() }
    }
}

function Stop-ElementalWatch {
    if ($script:elementalTimer -and -not $script:elementalTimer.IsDisposed) {
        try { $script:elementalTimer.Stop() } catch {}
    }
    if ('ElementalWatch' -as [type]) {
        try { [ElementalWatch]::Stop() } catch {}
    }
}

function Update-ElementalSchedule($clients) {
    if ($Snapshot -or $script:IsPreview) { return }
    Sync-ElementalWatch $clients
    if (-not (Test-AnyElementalActive)) { return }
    if ($script:Cfg.MacrosPaused -or (Get-Date) -lt $script:EditHoldUntil -or $script:Boss.Running -or $script:Boss.Recording) { return }
    if (-not ('ElementalWatch' -as [type])) { return }
    $readings = @([ElementalWatch]::Snapshot())
    $utc = [datetime]::UtcNow
    $pending = $null
    foreach ($r in $readings) {
        if (-not (Test-ElementalActive $r.Account)) { continue }
        $st = Get-ElementalState $r.Account
        $acct = Find-Account $r.Account
        $limit = if ($acct) { Get-ElementalLimit $acct.ElementalLimit } else { 0 }
        $cnt = Format-ElementalCounts $st.Wins $st.Retries $limit
        if ($r.Hwnd -eq 0) {
            $st.Status = 'Game not running'
            $st.Color = 'muted'
            continue
        }
        if (-not $r.CanSee) {
            if ($r.Reason) {
                $st.Status = "Can't see ($($r.Reason))"
                $st.Color = 'amber'
            }
            continue
        }
        if (-not $pending -and $r.NeedsAction -and $utc -ge $st.CooldownUntil) {
            $pending = $r
        } elseif (-not $r.NeedsAction -and $st.Status -match '^(Game not running|Can''t see)') {
            $st.Status = if ($st.Wins -gt 0 -or $st.Retries -gt 0) { "Watching $([char]0x00B7) $cnt" } else { 'Waiting for popup' }
            $st.Color = if ($st.Wins -gt 0 -or $st.Retries -gt 0) { 'green' } else { 'amber' }
        }
    }
    if (-not $pending) { return }
    $name = $pending.Account
    $acct = Find-Account $name
    $action = Resolve-ElementalDetection $name $pending.State $acct $utc
    if ($action -eq 'stop') {
        [ElementalWatch]::MarkHandled($name, 3000)
        Sync-ElementalWatch $clients
        if (Get-Command Update-MacroSubTabDots -ErrorAction SilentlyContinue) { Update-MacroSubTabDots }
        if (Get-Command Update-MiscStatus -ErrorAction SilentlyContinue) { Update-MiscStatus }
        if (Get-Command Set-BossUi -ErrorAction SilentlyContinue) { Set-BossUi }
        return
    }
    if (-not (Test-Path $script:BossExe) -or -not (Test-Path $script:BossWorker)) {
        Write-Log 'Elemental Rush needs AutoHotkey v2 (64-bit) and BossRush.ahk.'
        Stop-AllElemental 'AutoHotkey v2 missing'
        Sync-ElementalWatch $clients
        if (Get-Command Update-MacroSubTabDots -ErrorAction SilentlyContinue) { Update-MacroSubTabDots }
        if (Get-Command Update-MiscStatus -ErrorAction SilentlyContinue) { Update-MiscStatus }
        if (Get-Command Set-BossUi -ErrorAction SilentlyContinue) { Set-BossUi }
        return
    }
    $script:Boss.Running = $true
    $script:Boss.Elemental = $true
    $script:Boss.ElementalAccount = $name
    $script:Boss.Abort = $false
    $worker = $null
    $cancel = $null
    try {
        if (Get-Command Set-BossUi -ErrorAction SilentlyContinue) { Set-BossUi }
        $code = 13
        $needsFocus = -not [Tiler]::IsForeground($pending.Hwnd)
        if ([Tiler]::Focus($pending.Hwnd)) {
            Wait-Ui 450
            if ($script:Boss.Abort) { return }
            if (-not [Tiler]::IsForeground($pending.Hwnd)) {
                $code = 13
            } else {
                $eventName = 'Local\BossRushStop-' + [guid]::NewGuid()
                $cancel = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $eventName)
                $argsText = '/ErrorStdOut "' + $script:BossWorker + '" ' + $pending.Hwnd + ' ' + $eventName
                if ($needsFocus) { $argsText += ' focus' }
                $argsText += ' elemental'
                $worker = Start-Process -FilePath $script:BossExe -ArgumentList $argsText -WindowStyle Hidden -PassThru
                $watch = [Diagnostics.Stopwatch]::StartNew()
                while (-not $worker.HasExited -and -not $script:Boss.Abort -and $watch.Elapsed.TotalSeconds -lt 15) { Wait-Ui 50 }
                if ($script:Boss.Abort) { return }
                $code = if ($worker.HasExited) { $worker.ExitCode } else { 15 }
            }
        }
        Set-ElementalResult $name $code $acct ([datetime]::UtcNow)
    } catch {
        Set-ElementalResult $name 14 $acct ([datetime]::UtcNow)
        Write-Log "Elemental Rush ($name): $($_.Exception.Message)"
    } finally {
        if ($worker) {
            if (-not $worker.HasExited) {
                if ($cancel) { [void]$cancel.Set() }
                if (-not $worker.WaitForExit(500)) { try { $worker.Kill() } catch {} }
            }
            $worker.Dispose()
        }
        if ($cancel) { $cancel.Dispose() }
        if ('ElementalWatch' -as [type]) { [ElementalWatch]::MarkHandled($name, 3000) }
        $script:Boss.Running = $false
        $script:Boss.Elemental = $false
        $script:Boss.ElementalAccount = $null
        Sync-ElementalWatch $clients
        if (Get-Command Update-MacroSubTabDots -ErrorAction SilentlyContinue) { Update-MacroSubTabDots }
        if (Get-Command Update-MiscStatus -ErrorAction SilentlyContinue) { Update-MiscStatus }
        if (Get-Command Set-BossUi -ErrorAction SilentlyContinue) { Set-BossUi }
    }
}
