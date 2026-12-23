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
if (Get-BossTarget $clients ($now.AddMinutes(59))) { throw 'Rejoin lost cooldown' }
if ((Get-BossTarget $clients ($now.AddMinutes(60))).Key -ne $a.Key) { throw 'Missed hourly check' }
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
foreach ($hour in 0..2) {
    foreach ($id in 1..4) {
        $due = $now.AddHours($hour).AddSeconds(10 * $id)
        if ($hour -and (Get-BossTarget $clients ($due.AddTicks(-1)))) { throw 'Client ran early' }
        $target = Get-BossTarget $clients $due
        if ($target.Key -ne "account/Test$id") { throw "Unexpected target at hour $hour, client $id" }
        Set-BossResult $target 0 $due
    }
    $saved = $script:BossNext | ConvertTo-Json | ConvertFrom-Json
    $script:BossNext = @{}
    Import-BossDeadlines $saved $due
    $bindingsBeforeRestart = $script:Bindings
    $script:Bindings = @{}
    if (Get-BossTarget $clients ($due.AddMinutes(59))) { throw 'Restart lost client cooldown' }
    $replacement = [pscustomobject]@{Id=1; MainWindowHandle=[IntPtr]9; StartTime=$due}
    if (!(Get-BossTarget @($replacement) $due)) { throw 'Reused PID inherited old deadline' }
    $script:Bindings = $bindingsBeforeRestart
}
function Save-Config { $script:saved = $script:BossNext | ConvertTo-Json | ConvertFrom-Json }
Sync-BossBinding 'Test1' $replacement $due
$script:BossNext = @{}
$script:Bindings = @{}
Import-BossDeadlines $saved $due
if (Get-BossTarget @($replacement) ($due.AddMinutes(59))) { throw 'Restart after rejoin lost cooldown' }
if (!(Get-BossTarget @($replacement) ($due.AddMinutes(60)))) { throw 'Rejoined client stayed on cooldown' }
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
if (Get-BossTarget $clients $now.AddMinutes(59)) { throw 'Raid changed Rush deadline' }
$target = Get-BossTarget $clients $now.AddHours(1)
if ($target.Raid -or $target.Label -ne 'Test1') { throw 'Missed next Rush' }
Set-BossResult $target 10 $now.AddHours(1)
if ((Get-BossTarget $clients $now.AddMinutes(61)).Label -ne 'Test2') { throw 'Raid beat due Rush' }
if ((Get-BossTarget @($clients[0]) $now.AddMinutes(61)).Raid -ne 1) { throw 'Resting did not resume raid' }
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
