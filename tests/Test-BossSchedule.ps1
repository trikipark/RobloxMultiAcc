$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\BossSchedule.ps1"
function Find-Account($name) { $script:TestAccounts[$name] }
$script:TestAccounts = @{}
function Get-StartTime($client) { $client.StartTime }
function Write-Log($msg) { Write-Host $msg }
$script:Logs = @{}
$script:Bindings = @{ First = @{Pid=1}; Second = @{Pid=2} }
$now = [datetime]::UtcNow
$clients = @(0..3 | ForEach-Object {
    [pscustomobject]@{Id=$_; MainWindowHandle=[IntPtr]$_; StartTime=$now.AddSeconds($_)}
})
$a = Get-BossTarget $clients $now
if ($a.Key -ne 'account/First') { throw "Incorrect first client $($a.Key)" }
Set-BossResult $a 0 $now
$b = Get-BossTarget $clients $now
if ($b.Key -ne 'account/Second') { throw 'Skipped second account' }
Set-BossResult $b 10 $now
$c = Get-BossTarget $clients $now
if ($c.Key -notlike 'client/3/*') { throw 'Missing unbound client' }
Set-BossResult $c 11 $now
if (Get-BossTarget $clients $now) { throw 'Repeated scheduled check' }
$script:Logs[3] = @{Reason='Disconnected'}
if (Get-BossTarget $clients ($now.AddMinutes(4))) { throw 'Failed cooldown or disconnect check' }
if ((Get-BossTarget $clients ($now.AddMinutes(5))).Key -ne $b.Key) { throw 'Resting retry failed' }
$clients[1].Id = 12
$script:Bindings.First.Pid = 12
$script:Logs[2] = @{Reason='Disconnected'}
if (Get-BossTarget $clients ($now.AddMinutes(64))) { throw 'Rejoin lost cooldown' }
if ((Get-BossTarget $clients ($now.AddMinutes(65))).Key -ne $a.Key) { throw 'Missed hourly+5m check' }
Write-Host 'Scheduler checks passed'

# Use a fake tiler so tests never move the user's windows.
$script:cmbScreen = @{ SelectedIndex = 0 }
$script:Pending = @('launching')
$script:Queue = @('queued')
$script:LaunchAfter = $now.AddSeconds(10)
$script:TileCalls = @()
function Invoke-Tile($windows) {
    $script:TileCalls += $windows.Count
    return $true
}
function Assert-Layout($seconds, $ready, $calls) {
    $actual = Sync-BossLayout $script:clients ($script:now.AddSeconds($seconds))
    if ($actual -ne $ready -or ($script:TileCalls -join ',') -ne $calls) {
        throw "At +$seconds s: ready=$actual, tilings=$script:TileCalls"
    }
}
Assert-Layout 0 $false ''
Assert-Layout 4 $false '3'
Assert-Layout 6 $false '3'
$script:Pending = @()
$script:Queue = @()
Assert-Layout 8 $false '3'
Assert-Layout 10 $true '3'
$clients[0].MainWindowHandle = [IntPtr]4
Assert-Layout 11 $false '3'
Assert-Layout 15 $false '3,4'
Assert-Layout 17 $true '3,4'
$clients = @($clients[3..0])
Assert-Layout 18 $true '3,4'
$clients[1].MainWindowHandle = [IntPtr]5
Assert-Layout 19 $false '3,4'
Assert-Layout 23 $false '3,4,4'
Assert-Layout 25 $true '3,4,4'
$script:cmbScreen.SelectedIndex = 1
Assert-Layout 26 $false '3,4,4'
Assert-Layout 30 $false '3,4,4,4'
Assert-Layout 32 $true '3,4,4,4'
$script:clients = @()
Assert-Layout 33 $false '3,4,4,4'
Write-Host 'Automatic tiling checks passed'

# Simulate four sequential runs per hour without opening Roblox or reading config.json.
$script:BossNext = @{}
$script:Bindings = @{}
$clients = @(1..4 | ForEach-Object {
    $script:Bindings["Test$_"] = @{ Pid = $_ }
    [pscustomobject]@{Id=$_; MainWindowHandle=[IntPtr]$_; StartTime=$now.AddSeconds($_ - 10)}
})
$script:Logs = @{}
foreach ($cycle in 0..2) {
    foreach ($id in 1..4) {
        $due = $now.AddMinutes(65 * $cycle).AddSeconds(10 * $id)
        if ($cycle -and (Get-BossTarget $clients ($due.AddTicks(-1)))) { throw 'Client ran early' }
        $target = Get-BossTarget $clients $due
        if ($target.Key -ne "account/Test$id") { throw "Unexpected target at cycle $cycle, client $id" }
        Set-BossResult $target 0 $due
    }
    $saved = $script:BossNext | ConvertTo-Json | ConvertFrom-Json
    $script:BossNext = @{}
    Import-BossDeadlines $saved $due
    $bindingsBeforeRestart = $script:Bindings
    $script:Bindings = @{}
    if (Get-BossTarget $clients ($due.AddMinutes(64))) { throw 'Restart lost client cooldown' }
    $replacement = [pscustomobject]@{Id=1; MainWindowHandle=[IntPtr]9; StartTime=$due}
    if (!(Get-BossTarget @($replacement) $due)) { throw 'Reused PID inherited old deadline' }
    $script:Bindings = $bindingsBeforeRestart
}
function Save-Config { $script:saved = $script:BossNext | ConvertTo-Json | ConvertFrom-Json }
Sync-BossBinding 'Test1' $replacement $due
$script:BossNext = @{}
$script:Bindings = @{}
Import-BossDeadlines $saved $due
if (Get-BossTarget @($replacement) ($due.AddMinutes(64))) { throw 'Restart after rejoin lost cooldown' }
if (!(Get-BossTarget @($replacement) ($due.AddMinutes(65)))) { throw 'Rejoined client stayed on cooldown' }
$script:BossNext = @{}
Import-BossDeadlines ('{"account/Bad":"invalid","account/Old":1,"account/Good":12345}' | ConvertFrom-Json) ([datetime]::new(100))
if ($script:BossNext.Count -ne 1 -or $script:BossNext['account/Good'] -ne 12345) { throw 'Deadline import failed' }
Write-Host 'Three hourly cycles and restart checks passed'

# Raid work must never displace a due Rush or change its deadline.
$script:BossNext = @{}
$script:RaidChecks = @{}
$script:Bindings = @{}
foreach ($i in 1..4) {
    $script:Bindings["Test$i"] = @{Pid=$i}
    $script:TestAccounts["Test$i"] = @{Raid=($i % 4)}
}
foreach ($i in 1..4) {
    $target = Get-BossTarget $clients $now
    if ($target.Raid -or $target.Label -ne "Test$i") { throw 'Expected Rush first' }
    Set-BossResult $target 0 $now
}
if (Get-BossTarget $clients $now.AddSeconds(29)) { throw 'Checked waves too soon' }
foreach ($i in 1..3) {
    $target = Get-BossTarget $clients $now.AddSeconds(30)
    if ($target.Raid -ne $i -or $target.Label -ne "Test$i") { throw 'Wrong raid assignment' }
    Set-BossResult $target (30 + ($i % 3)) $now.AddSeconds(30)
}
if (Get-BossTarget $clients $now.AddSeconds(59)) { throw 'Unexpected retry or Infinite account selected' }
foreach ($i in 1..2) {
    $at = $now.AddSeconds(30+30*$i)
    $target = Get-BossTarget $clients $at
    if ($target.Raid -ne $i) { throw 'Expected failed raid retry' }
    Set-BossResult $target 30 $at
}
if (Get-BossTarget $clients $now.AddMinutes(64)) { throw 'Raid changed Rush deadline' }
$target = Get-BossTarget $clients $now.AddMinutes(65)
if ($target.Raid -or $target.Label -ne 'Test1') { throw 'Missed next Rush' }
Set-BossResult $target 10 $now.AddMinutes(65)
if ((Get-BossTarget $clients $now.AddMinutes(66)).Label -ne 'Test2') { throw 'Raid beat due Rush' }
if ((Get-BossTarget @($clients[0]) $now.AddMinutes(66)).Raid -ne 1) { throw 'Resting did not resume raid' }
Write-Host 'Raid assignment, retry and Rush priority checks passed'

# Per-account BossRush opt-out skips both Rush and Raid checks without affecting opted-in accounts.
$script:BossNext = @{}
$script:RaidChecks = @{}
$script:TestAccounts['Test1'] = @{ Raid = 2; BossRush = $false }
$script:TestAccounts['Test2'] = @{ Raid = 2; BossRush = $true }
$script:TestAccounts['Test3'] = @{ Raid = 0; BossRush = $false }
$script:TestAccounts['Test4'] = @{ Raid = 1 }  # legacy account without BossRush defaults to enabled
$t1 = Get-BossTarget $clients $now
if ($t1.Label -ne 'Test2') { throw "Expected Test2, got $($t1.Label)" }
Set-BossResult $t1 0 $now
$t2 = Get-BossTarget $clients $now
if ($t2.Label -ne 'Test4') { throw "Expected legacy Test4, got $($t2.Label)" }
Set-BossResult $t2 0 $now
if (Get-BossTarget $clients $now) { throw 'Disabled account was scheduled for Boss Rush' }
$t3 = Get-BossTarget $clients $now.AddSeconds(30)
if ($t3.Label -ne 'Test2' -or $t3.Raid -ne 2) { throw "Expected Test2 raid, got $($t3.Label)/$($t3.Raid)" }
Set-BossResult $t3 30 $now.AddSeconds(30)
$t4 = Get-BossTarget $clients $now.AddSeconds(30)
if ($t4.Label -ne 'Test4' -or $t4.Raid -ne 1) { throw "Expected Test4 raid, got $($t4.Label)/$($t4.Raid)" }
Set-BossResult $t4 30 $now.AddSeconds(30)
if (Get-BossTarget $clients $now.AddSeconds(30)) { throw 'Disabled account was scheduled for Raid' }
Write-Host 'Per-account Boss Rush selection checks passed'

# New-account 15m anti-AFK scheduling checks
$script:LastActivity = @{}
$script:AfkRetryAt = @{}
$script:TestAccounts['Test1'] = @{ Raid = 0; BossRush = $false; NewAccount = $true }
$script:TestAccounts['Test2'] = @{ Raid = 2; BossRush = $true;  NewAccount = $false }
$script:TestAccounts['Test3'] = @{ Raid = 0; BossRush = $false; NewAccount = $true }
$script:TestAccounts['Test4'] = @{ Raid = 1; BossRush = $true }  # legacy defaults to $false
if (Get-AfkTarget $clients $now) { throw 'Should initialize activity before triggering AFK' }
if (Get-AfkTarget $clients $now.AddMinutes(14)) { throw 'Triggered anti-AFK before 15 minutes' }
$afk1 = Get-AfkTarget $clients $now.AddMinutes(15)
if (!$afk1 -or $afk1.Label -ne 'Test1') { throw "Expected Test1 anti-AFK, got $($afk1.Label)" }
$script:LastActivity['Test1'] = $now.AddMinutes(15).Ticks
$afk2 = Get-AfkTarget $clients $now.AddMinutes(15)
if (!$afk2 -or $afk2.Label -ne 'Test3') { throw "Expected Test3 anti-AFK, got $($afk2.Label)" }
$script:LastActivity['Test3'] = $now.AddMinutes(15).Ticks
if (Get-AfkTarget $clients $now.AddMinutes(15)) { throw 'Non-new account triggered anti-AFK' }
# A check that clicked nothing is not activity, or a stuck client would never get its anti-AFK click.
$idle = $now.AddMinutes(-20).Ticks
foreach ($code in 11, 13, 14, 15, 16, 17) {
    $script:LastActivity['Test1'] = $idle
    Set-BossResult @{ Key = 'account/Test1'; Label = 'Test1' } $code $now
    if ($script:LastActivity['Test1'] -ne $idle) { throw "Code $code counted as activity" }
}
Set-BossResult @{ Key = 'account/Test1'; Label = 'Test1' } 0 $now
if ($script:LastActivity['Test1'] -ne $now.Ticks) { throw 'A click did not count as activity' }
Write-Host 'New account 15m anti-AFK checks passed'

# Auto Feed: the next check is when the food now running ends, saved per account.
$script:BossNext = @{}
$script:RaidChecks = @{}
$script:Bindings = @{ Test1 = @{Pid=1}; Test2 = @{Pid=2} }
$script:TestAccounts['Test1'] = @{ Food = 3; FoodType = 9; BossRush = $false; Raid = 1 }
$script:TestAccounts['Test2'] = @{ Food = 0; BossRush = $true; Raid = 0 }
$pair = @($clients[0], $clients[1])
if ((Get-BossTarget $pair $now).Feed) { throw 'Fed while Auto Feed was off' }
if ((Get-BossTarget $pair $now $true $true).Label -ne 'Test2') { throw 'Due Rush must beat a feed' }
$f = Get-BossTarget $pair $now $false $true
if ($f.Label -ne 'Test1' -or $f.Feed -ne 3 -or $f.Food -ne 9 -or $f.Raid) { throw 'Expected three Dragon Buns with Boss Rush off' }
Set-BossResult $f 4180 $now
if (Get-BossTarget $pair $now.AddMinutes(179) $false $true) { throw 'Fed before the food ran out' }
if ((Get-BossTarget $pair $now.AddHours(3) $false $true).Feed -ne 3) { throw 'Missed the refill' }
if ($script:BossNext.ContainsKey('account/Test1')) { throw 'Feed changed the Rush deadline' }
$saved = $script:BossNext | ConvertTo-Json | ConvertFrom-Json
$script:BossNext = @{}
Import-BossDeadlines $saved $now
if (Get-BossTarget $pair $now.AddMinutes(179) $false $true) { throw 'Restart lost the feed deadline' }

# Each worker code waits the right number of minutes.
foreach ($case in @(@(2060, 60), @(6300, 300), @(6800, 300), @(2549, 49), @(4229, 229), @(40, 30), @(46, 5), @(47, 5), @(48, 5), @(49, 30), @(13, 2), @(15, 5), @(1001, 1), @(1288, 288), @(1300, 300), @(41, 5))) {
    $script:BossNext = @{}
    Set-BossResult $f $case[0] $now
    $wait = ($script:BossNext['food/account/Test1'] - $now.Ticks) / [timespan]::TicksPerMinute
    if ($wait -ne $case[1]) { throw "Code $($case[0]): waited $wait min, expected $($case[1])" }
}

# The log says what happened.
function Write-Log($msg) { $script:LastLog = $msg }
foreach ($case in @(@(4180, 'ate 3 Dragon Bun (3:00 left).'), @(4680, 'ate 3 Dragon Bun, replacing another food (3:00 left).'), @(1229, 'Dragon Bun is already full (3:49 left).'), @(2060, 'ate 1 Dragon Bun (1:00 left), not enough for 3 hours.'))) {
    Set-BossResult $f $case[0] $now
    if (!$script:LastLog.Contains(": $($case[1]) Next check")) { throw "Code $($case[0]) logged: $script:LastLog" }
}
function Write-Log($msg) { Write-Host $msg }
# Turning Feed on looks at every account again and leaves the other timers alone.
$script:BossNext['account/Test2'] = 5
Reset-FeedTimers
if ($script:BossNext.ContainsKey('food/account/Test1') -or $script:BossNext['account/Test2'] -ne 5) { throw 'Wrong timers reset' }

# A due feed goes before raid entry. Windows without an account are never fed.
$script:BossNext = @{}
$script:RaidChecks = @{}
$script:TestAccounts['Test1'] = @{ Food = 1; Raid = 1 }
$script:BossNext['account/Test1'] = $now.AddMinutes(30).Ticks
$script:BossNext['account/Test2'] = $now.AddMinutes(30).Ticks
$script:BossNext['raid/account/Test1'] = $now.AddMinutes(30).Ticks
$r = Get-BossTarget $pair $now $true $true
if ($r.Feed -ne 1 -or $r.Food -ne 1) { throw 'Feed must beat raid entry' }
$script:BossNext['food/account/Test1'] = $now.AddHours(1).Ticks
$r = Get-BossTarget $pair $now $true $true
if ($r.Raid -ne 1 -or $r.Feed) { throw 'Raid should run once fed' }
if (Get-BossTarget @($clients[2]) $now $false $true) { throw 'Fed a window without an account' }
foreach ($bad in 0, 6, -1, 'x', $null) { if (Get-FoodHours $bad) { throw "Accepted $bad hours" } }
foreach ($bad in 0, 11, -1, 'x', $null) { if ((Get-FoodType $bad) -ne 1) { throw "Accepted food $bad" } }
Write-Host 'Auto Feed scheduling checks passed'

# Pixelmas: works with Boss Rush off, replaces the account's own raid, and never delays a Rush.
$script:BossNext = @{}
$script:RaidChecks = @{}
$script:TestAccounts['Test1'] = @{ Raid = 2; BossRush = $true }                     # saved before Pixelmas existed: included
$script:TestAccounts['Test2'] = @{ Raid = 1; BossRush = $true; Pixelmas = $false }
if (Get-BossTarget $pair $now $false $false) { throw 'Pixelmas ran while switched off' }
$p = Get-BossTarget $pair $now $false $false $true
if ($p.Label -ne 'Test1' -or $p.Raid -ne 4) { throw 'Expected the Krampus raid with Boss Rush off' }
Set-BossResult $p 50 $now
if (Get-BossTarget $pair $now.AddMinutes(29) $false $false $true) { throw 'Rechecked too soon, or ran an excluded account' }
if ((Get-BossTarget $pair $now.AddMinutes(30) $false $false $true).Raid -ne 4) { throw 'Missed the 30 minute check' }
if ($script:BossNext.Count) { throw 'Pixelmas changed a Rush deadline' }
Reset-PixelmasTimers
if (!(Get-BossTarget $pair $now $false $false $true)) { throw 'Turning Pixelmas on did not check now' }
foreach ($i in 1, 2) {
    $r = Get-BossTarget $pair $now $true $false $true
    if ($r.Raid -or $r.Label -ne "Test$i") { throw 'A due Rush must go first' }
    Set-BossResult $r 0 $now
}
if (Get-BossTarget $pair $now.AddSeconds(29) $true $false $true) { throw 'Entered a raid right after a Rush started' }
$p = Get-BossTarget $pair $now.AddSeconds(30) $true $false $true
if ($p.Label -ne 'Test1' -or $p.Raid -ne 4) { throw 'Expected Krampus instead of Siege Golem' }
Set-BossResult $p 50 $now.AddSeconds(30)
$p = Get-BossTarget $pair $now.AddSeconds(30) $true $false $true
if ($p.Label -ne 'Test2' -or $p.Raid -ne 1) { throw 'An excluded account lost its own raid' }
if (Get-BossTarget @($clients[0]) $now.AddMinutes(64.5) $true $false $true) { throw 'Entered a raid just before a Rush' }
if ((Get-BossTarget @($clients[0]) $now.AddMinutes(65) $true $false $true).Raid) { throw 'Pixelmas delayed a Rush' }
if ((Get-BossTarget @($clients[2]) $now $false $false $true).Raid -ne 4) { throw 'Skipped a window without an account' }
foreach ($case in @(@(50, 30), @(51, 30), @(52, 0.5), @(53, 5), @(54, 2), @(55, 2), @(56, 2), @(57, 2), @(58, 10), @(13, 2), @(15, 2))) {
    $p = @{ Key = 'account/Test1'; ClientKey = 'client/1/1'; Label = 'Test1'; Raid = 4 }
    $script:LastActivity['Test1'] = $idle
    Set-BossResult $p $case[0] $now
    $wait = ($script:RaidChecks['client/1/1/4'] - $now.Ticks) / [timespan]::TicksPerMinute
    if ($wait -ne $case[1]) { throw "Code $($case[0]): waited $wait min, expected $($case[1])" }
    if (($script:LastActivity['Test1'] -eq $idle) -ne ($case[0] -in 13, 15, 51, 52, 53, 58)) { throw "Code $($case[0]): wrong anti-AFK activity" }
}
Write-Host 'Pixelmas scheduling checks passed'

# A frozen window is left alone by every macro until it answers again.
$script:BossNext = @{}
$script:RaidChecks = @{}
$script:TestAccounts['Test1'] = @{ BossRush = $true; NewAccount = $true; Food = 1 }
$script:LastActivity = @{ Test1 = $idle }
$one = @($clients[0])
$script:Logs = @{ 1 = @{ HungTicks = 1 } }
if ((Get-BossTarget $one $now $true $true $true) -or (Get-AfkTarget $one $now)) { throw 'Used a frozen window' }
$script:Logs[1].HungTicks = 0
if (!(Get-BossTarget $one $now $true $true $true) -or !(Get-AfkTarget $one $now)) { throw 'Skipped a window that answers again' }
Write-Host 'Frozen window checks passed'

# Pause macros: nothing may even look for a window to use. Your own clicks still count as activity.
Add-Type 'public static class Tiler { public static bool Down; public static long Foreground() { return 1; } public static bool KeyDown(int vk) { return Down; } }'
$Snapshot = $null
$script:Boss = @{ Running = $false; Recording = $false }
$script:InstallerBusy = $false
$script:chkBoss = $script:chkFood = $script:chkPixelmas = @{ Checked = $true }
$script:Looked = ''
function Sync-BossLayout { $script:Looked += 'macro '; return $false }
function Get-AfkTarget { $script:Looked += 'afk '; return $null }
$script:Cfg = @{ MacrosPaused = $true }
Update-BossSchedule $one; Update-AfkSchedule $one
if ($script:Looked) { throw "Ran while paused: $script:Looked" }
[Tiler]::Down = $true
Update-AfkSchedule $one
if ($script:LastActivity['Test1'] -eq $idle) { throw 'Ignored your clicks while paused' }
$script:Cfg.MacrosPaused = $false
Update-BossSchedule $one; Update-AfkSchedule $one
if ($script:Looked -ne 'macro afk ') { throw "Did not resume: $script:Looked" }
Write-Host 'Pause macros checks passed'

# Manual timer parsing & scheduling (Boss Rush and Auto Feed)
$validCases = @{
    '0'      = 0
    'due'    = 0
    'NOW'    = 0
    '45'     = 45
    '1:30'   = 90
    '2h'     = 120
    '2h 15m' = 135
    '30m'    = 30
    '1440'   = 1440
}
foreach ($k in $validCases.Keys) {
    $got = Parse-ManualMinutes $k
    if ($got -ne $validCases[$k]) { throw "Parse-ManualMinutes '$k' expected $($validCases[$k]), got $got" }
}
foreach ($bad in '', '   ', 'abc', '-5', '1:75', '2000', '25:00', '99999999999999', '100000000000000000h', "$([char]0x0E52):30") {
    $got = Parse-ManualMinutes $bad
    if ($null -ne $got) { throw "Parse-ManualMinutes '$bad' expected null, got $got" }
}

$script:BossNext = @{}
$script:RaidChecks = @{}
$script:Logs = @{}
$script:Bindings = @{ Test1 = @{ Pid = 1 } }
$script:Accounts = @(@{ Name = 'Test1'; BossRush = $true; Raid = 0; Food = 5; FoodType = 9; Pixelmas = $false })
$ck = Get-BossClientKey $clients[0]

$nextBr = Set-ManualBossTimer 'Test1' 'bossrush' 30 $now $one
if ($script:BossNext['account/Test1'] -ne $nextBr.Ticks -or $script:BossNext[$ck] -ne $nextBr.Ticks) {
    throw 'Boss Rush manual timer did not set account and client keys'
}
if (Get-BossTarget $one $now $true $false $false) { throw 'Deferred Boss Rush still ran' }

$null = Set-ManualBossTimer 'Test1' 'bossrush' 0 $now $one
if ($script:BossNext.ContainsKey('account/Test1') -or $script:BossNext.ContainsKey('raid/account/Test1') -or $script:BossNext.ContainsKey($ck)) {
    throw 'Boss Rush Due now did not clear all keys'
}
$tBr = Get-BossTarget $one $now $true $false $false
if (!$tBr -or $tBr.Label -ne 'Test1' -or $tBr.Feed -or $tBr.Raid) { throw 'Boss Rush did not become due immediately' }

# Defer Boss Rush again so Auto Feed manual timer can be tested in isolation
$null = Set-ManualBossTimer 'Test1' 'bossrush' 60 $now $one
$nextFd = Set-ManualBossTimer 'Test1' 'autofeed' 90 $now $one
if ($script:BossNext['food/account/Test1'] -ne $nextFd.Ticks) { throw 'Auto Feed manual timer not stored' }
if (Get-BossTarget $one $now $true $true $false) { throw 'Deferred Auto Feed still ran' }

$null = Set-ManualBossTimer 'Test1' 'autofeed' 0 $now $one
$tFd = Get-BossTarget $one $now $true $true $false
if (!$tFd -or !$tFd.Feed -or $tFd.Label -ne 'Test1') { throw 'Auto Feed did not become due immediately' }
if ($script:BossNext['account/Test1'] -le $now.Ticks) { throw 'Auto Feed Due now disturbed Boss Rush deadline' }

# Confirm automatic tracking resumes normally after a manual edit
Set-FeedResult $tFd 2240 $now
if ($script:BossNext['food/account/Test1'] -ne $now.AddMinutes(240).Ticks) { throw 'Auto Feed auto-tracking did not update timer' }

# Postponing a Rush must not start the raid that waits for it. A raid that is already allowed gets the new deadline.
$acct = @{ Name = 'Test1'; BossRush = $true; Raid = 1; Food = 5; FoodType = 9; Pixelmas = $false }
$script:TestAccounts['Test1'] = $acct
$script:BossNext = @{}; $script:RaidChecks = @{}
$null = Set-ManualBossTimer 'Test1' 'bossrush' 60 $now $one
if (Get-BossTarget $one $now $true $false $false) { throw 'Postponing a Rush started the raid early' }
Set-BossResult $tBr 0 $now.AddMinutes(60)
$t = Get-BossTarget $one $now.AddMinutes(61) $true $false $false
if (!$t -or $t.Raid -ne 1) { throw 'Raid did not follow the Rush' }
$nextBr = Set-ManualBossTimer 'Test1' 'bossrush' 180 $now.AddMinutes(61) $one
if ($script:BossNext['raid/account/Test1'] -ne $nextBr.Ticks) { throw 'An allowed raid did not get the new deadline' }

# A time set while that check runs wins over its result. Due now does not: the check that is running is that check.
foreach ($code in 0, 10, 11) {
    $script:BossNext = @{}; $script:RaidChecks = @{}
    $t = Get-BossTarget $one $now $true $false $false
    $mine = (Set-ManualBossTimer 'Test1' 'bossrush' 180 $now $one).Ticks
    Set-BossResult $t $code $now.AddSeconds(5)
    if ($script:BossNext['account/Test1'] -ne $mine -or $script:BossNext[$ck] -ne $mine) { throw "Result $code replaced the time set by hand" }
    if ($script:BossNext.ContainsKey('raid/account/Test1') -ne ($code -ne 11)) { throw "Wrong raid permission after result $code" }
}
$script:BossNext = @{}
$t = Get-BossTarget $one $now $true $false $false
$null = Set-ManualBossTimer 'Test1' 'bossrush' 0 $now $one
Set-BossResult $t 0 $now
if ($script:BossNext['account/Test1'] -ne $now.AddMinutes(65).Ticks) { throw 'Due now during a check did not take its result' }
$t = @{ Key = 'account/Test1'; ClientKey = $ck; Label = 'Test1'; Raid = 1; Feed = 0 }
$null = Set-ManualBossTimer 'Test1' 'bossrush' 0 $now $one
Set-BossResult $t 30 $now   # must not fail without a deadline
$null = Set-ManualBossTimer 'Test1' 'bossrush' 60 $now $one
$t = Get-BossTarget $one $now $true $true $false
if (!$t.Feed) { throw 'Expected a food check' }
$mine = (Set-ManualBossTimer 'Test1' 'autofeed' 90 $now $one).Ticks
Set-BossResult $t 2240 $now.AddSeconds(5)
if ($script:BossNext['food/account/Test1'] -ne $mine) { throw 'Food result replaced the time set by hand' }
Write-Host 'Manual timer checks passed'

# A restarted manager links accounts to the games that are still open, through config.json.
$script:Bindings = @{ Test1 = @{ Pid = 1; At = $now; Key = $ck }; NoKey = @{ Pid = 2; At = $now; Key = $null } }
$saved = Get-ClientLinks | ConvertTo-Json | ConvertFrom-Json
$script:Bindings = @{}
Restore-ClientLinks $null $one
Restore-ClientLinks ('{}' | ConvertFrom-Json) $one
if ($script:Bindings.Count) { throw 'Linked an account without a saved link' }
Restore-ClientLinks $saved @()
Restore-ClientLinks $saved @([pscustomobject]@{ Id = $one[0].Id; MainWindowHandle = [IntPtr]1; StartTime = $one[0].StartTime.AddSeconds(1) })
if ($script:Bindings.Count) { throw 'Linked an account to a different game' }
Restore-ClientLinks $saved $one
if ($script:Bindings.Count -ne 1 -or $script:Bindings.Test1.Pid -ne $one[0].Id -or $script:Bindings.Test1.Key -ne $ck) { throw 'Did not link the open game again' }
$script:BossNext = @{ 'account/Test1' = $now.AddMinutes(40).Ticks; $ck = $now.AddMinutes(40).Ticks }
$null = Set-ManualBossTimer 'Test1' 'bossrush' 0 $now $one
if ((Get-BossTarget $one $now $true $false $false).Key -ne 'account/Test1') { throw 'Due now did nothing after a restart' }
$script:Bindings = @{}; $script:TestAccounts.Remove('Test1')
Restore-ClientLinks $saved $one
if ($script:Bindings.Count) { throw 'Linked a removed account' }
Write-Host 'Restart link checks passed'

# Macros wait while an edit window is open, but not for good.
$script:EditHoldUntil = (Get-Date).AddMinutes(2); $script:Looked = ''
Update-BossSchedule $one; Update-AfkSchedule $one
if ($script:Looked) { throw "Looked for a window during an edit: $script:Looked" }
$script:EditHoldUntil = (Get-Date).AddSeconds(-1)
Update-BossSchedule $one; Update-AfkSchedule $one
if ($script:Looked -ne 'macro afk ') { throw "Did not carry on after an edit: $script:Looked" }
Write-Host 'Edit window checks passed'
