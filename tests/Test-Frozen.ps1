$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\Frozen.ps1"
$t0 = Get-Date
function New-State { @{ Path = $null; Pos = -1; Reason = $null; At = $null; Tries = 0; Killed = $false } }   # as Update-Tick makes it
function Step-Hung($st, $from, $to, $step = 2) { for ($s = $from; $s -le $to; $s += $step) { Update-Frozen $st $true $t0.AddSeconds($s) } }

# A game that answers is never closed.
$st = New-State
foreach ($s in 0..200) { Update-Frozen $st $false $t0.AddSeconds($s) }
if ((Test-Hung $st) -or (Get-CloseReason $st $t0.AddSeconds(200))) { throw 'Closed a game that answers' }

# Frozen: macros leave it alone at once, but it is only closed after a full minute.
$st = New-State
Update-Frozen $st $true $t0
if (!(Test-Hung $st)) { throw 'Not marked as not responding' }
Step-Hung $st 2 58
if (Get-CloseReason $st $t0.AddSeconds(58)) { throw 'Closed before a minute' }
Update-Frozen $st $true $t0.AddSeconds(60)
$why = Get-CloseReason $st $t0.AddSeconds(60)
if ($why -ne 'is frozen (no response for 60 s)') { throw "Unexpected reason: $why" }
$st.Killed = $true
if (Get-CloseReason $st $t0.AddSeconds(62)) { throw 'Closed twice' }

# One answer starts the count again, for example after a slow loading screen.
$st = New-State
Step-Hung $st 0 50
$st.FrozenLogged = $true
Update-Frozen $st $false $t0.AddSeconds(52)
if ((Test-Hung $st) -or $st.FrozenLogged) { throw 'A recovered game still counts as frozen' }
Step-Hung $st 54 112
if (Get-CloseReason $st $t0.AddSeconds(112)) { throw 'Counted the time before it recovered' }
Step-Hung $st 114 114
if (!(Get-CloseReason $st $t0.AddSeconds(114))) { throw 'Missed a second freeze' }

# A long gap between two looks (a macro was running, or the PC slept) is not proof of a freeze.
$st = New-State
Update-Frozen $st $true $t0
Update-Frozen $st $true $t0.AddSeconds(600)
if (Get-CloseReason $st $t0.AddSeconds(600)) { throw 'Closed after only two looks' }

# Disconnects still work as before, and are named first.
$st = New-State
$st.Reason = '277'; $st.At = $t0
if (Get-CloseReason $st $t0.AddSeconds(7)) { throw 'Closed a disconnected game too soon' }
if ((Get-CloseReason $st $t0.AddSeconds(8)) -ne 'was disconnected (277)') { throw 'Missed a disconnect' }
if (Get-CloseReason $null $t0) { throw 'Closed a game without a state' }
Write-Host 'Frozen game checks passed'
