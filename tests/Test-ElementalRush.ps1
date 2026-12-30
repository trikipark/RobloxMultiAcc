$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$exe = Join-Path $env:ProgramFiles 'AutoHotkey\v2\AutoHotkey64.exe'
if (!(Test-Path -LiteralPath $exe)) { throw 'Install 64-bit AutoHotkey v2 first.' }

# 1. Validate BossRush.ahk (includes ElementalRush.ahk)
& $exe /ErrorStdOut /Validate (Join-Path $root 'BossRush.ahk') | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'Worker validation failed' }

# 2. Run synthetic AHK replay across tiled, tall, and maximized sizes
$jobs = foreach ($size in '928x599', '944x1001', '1904x1001') {
    Start-Job -ArgumentList $exe, "$PSScriptRoot\Test-ElementalRush.ahk", $size {
        param($exe, $file, $size)
        & $exe /ErrorStdOut $file $size | ForEach-Object { "$_" }
        if ($LASTEXITCODE) { throw "ElementalRush replay failed at $size" }
    }
}
$jobs | Receive-Job -Wait -AutoRemoveJob

# 3. Compile and test ElementalWatch.cs pure detector
if (-not ('ElementalWatch' -as [type])) {
    Add-Type -Path (Join-Path $root 'ElementalWatch.cs') -ReferencedAssemblies System.Drawing
}

function New-SynthFrame([int]$w, [int]$h, [string]$kind) {
    $px = New-Object 'int[]' ($w * $h)
    $fill = {
        param([int]$x1, [int]$y1, [int]$x2, [int]$y2, [int]$rgb)
        $ax1 = [math]::Max(0, $x1); $ax2 = [math]::Min($w - 1, $x2)
        $ay1 = [math]::Max(0, $y1); $ay2 = [math]::Min($h - 1, $y2)
        for ($y = $ay1; $y -le $ay2; $y++) {
            $row = $y * $w
            for ($x = $ax1; $x -le $ax2; $x++) { $px[$row + $x] = $rgb }
        }
    }
    $cx = $w / 2.0
    $bw = [int][math]::Round(342 * ($w / 959.0))
    $by = [int][math]::Round(138 * ($w / 959.0))
    if ($kind -eq 'waves') {
        & $fill ([int]($w * 0.3)) ([int]($h * 0.03)) ([int]($w * 0.7)) ([int]($h * 0.09)) 0xDCB53C
        return $px
    }
    if ($kind -eq 'raidcleared') {
        & $fill ([int]($cx - $bw / 2)) $by ([int]($cx + $bw / 2)) ([int]($by + 0.12 * $bw)) 0xDCB53C
        & $fill ([int]($cx - 0.55 * $bw)) ([int]($by + 0.64 * $bw)) ([int]($cx - 0.05 * $bw)) ([int]($by + 0.74 * $bw)) 0xC93B43
        & $fill ([int]($cx + 0.05 * $bw)) ([int]($by + 0.64 * $bw)) ([int]($cx + 0.55 * $bw)) ([int]($by + 0.74 * $bw)) 0x6A6580
        return $px
    }
    $banner = if ($kind -eq 'defeated') { 0xC93B43 } else { 0xDCB53C }
    & $fill ([int]($cx - $bw / 2)) $by ([int]($cx + $bw / 2)) ([int]($by + 0.12 * $bw)) $banner
    & $fill ([int]($cx - 0.56 * $bw)) ([int]($by + 0.63 * $bw)) ([int]($cx - 0.26 * $bw)) ([int]($by + 0.74 * $bw)) 0xD48022
    & $fill ([int]($cx - 0.16 * $bw)) ([int]($by + 0.63 * $bw)) ([int]($cx + 0.16 * $bw)) ([int]($by + 0.74 * $bw)) 0x7D54D5
    & $fill ([int]($cx + 0.26 * $bw)) ([int]($by + 0.63 * $bw)) ([int]($cx + 0.56 * $bw)) ([int]($by + 0.74 * $bw)) 0x329F66
    if ($kind -eq 'victory_narrow') {
        & $fill ([int]($cx - 0.44 * $bw)) ([int]($by + 0.848 * $bw)) ([int]($cx + 0.44 * $bw)) ([int]($by + 0.868 * $bw)) 0xE6C84C
    } elseif ($kind -eq 'victory_wide') {
        & $fill ([int]($cx - 0.61 * $bw)) ([int]($by + 0.848 * $bw)) ([int]($cx + 0.61 * $bw)) ([int]($by + 0.868 * $bw)) 0xE6C84C
    } elseif ($kind -eq 'victory_red') {
        & $fill ([int]($cx - 0.52 * $bw)) ([int]($by + 1.02 * $bw)) ([int]($cx + 0.52 * $bw)) ([int]($by + 1.08 * $bw)) 0xDC3C3C
    }
    return $px
}

foreach ($case in @(
    @{ Kind = 'victory_narrow'; Want = 'victory' },
    @{ Kind = 'victory_wide';   Want = 'victory_nokeys' },
    @{ Kind = 'victory_red';    Want = 'victory_nokeys' },
    @{ Kind = 'defeated';       Want = 'defeated' },
    @{ Kind = 'raidcleared';    Want = '' },
    @{ Kind = 'waves';          Want = '' }
)) {
    $px = New-SynthFrame 959 568 $case.Kind
    $got = [ElementalWatch]::Detect($px, 959, 568)
    if ($got -ne $case.Want) { throw "ElementalWatch.Detect($($case.Kind)): expected '$($case.Want)', got '$got'" }
}
Write-Host 'ElementalWatch C# detector checks passed'

# 4. Test BossSchedule.ps1 Elemental Rush scheduling, limits, and global macro pause
. (Join-Path $root 'BossSchedule.ps1')
$script:Logs = @{}
$script:TestAccounts = @{
    First  = @{ Name = 'First';  BossRush = $true; ElementalLimit = 2; Food = 3; FoodType = 1 }
    Second = @{ Name = 'Second'; BossRush = $true; ElementalLimit = 0; Food = 0; FoodType = 1 }
}
function Find-Account($name) { $script:TestAccounts[$name] }
function Get-StartTime($client) { $client.StartTime }
function Write-Log($msg) { }
$script:Bindings = @{ First = @{ Pid = 1 }; Second = @{ Pid = 2 } }
$now = [datetime]::UtcNow
$clients = @(1..2 | ForEach-Object { [pscustomobject]@{ Id = $_; MainWindowHandle = [IntPtr]$_; StartTime = $now.AddSeconds($_) } })

# Helper edge cases
if ((Get-ElementalLimit $null) -ne 0 -or (Get-ElementalLimit -1) -ne 0 -or (Get-ElementalLimit 10000) -ne 0 -or (Get-ElementalLimit 'abc') -ne 0) {
    throw 'Get-ElementalLimit failed invalid inputs'
}
if ((Get-ElementalLimit 25) -ne 25 -or (Get-ElementalLimit '0') -ne 0) {
    throw 'Get-ElementalLimit failed valid inputs'
}
if ((Format-ElementalLimit 0) -ne 'Until out of keys' -or (Format-ElementalLimit 1) -ne '1 win' -or (Format-ElementalLimit 10) -ne '10 wins') {
    throw 'Format-ElementalLimit failed'
}

# Before Elemental Rush: Get-BossTarget picks First
if ((Get-BossTarget $clients $now $true $true $true).Key -ne 'account/First') { throw 'Expected Boss target before Elemental Rush' }

# Enabling Elemental Rush pauses ALL other macros globally
Set-ElementalEnabled 'First' $true
if ($null -ne (Get-BossTarget $clients $now $true $true $true)) { throw 'Elemental Rush failed to pause Get-BossTarget globally' }

# Victory 1 under limit (2) -> click, Wins=1
$act = Resolve-ElementalDetection 'First' 'victory' $script:TestAccounts['First'] $now
if ($act -ne 'click') { throw 'Expected click on victory 1/2' }
Set-ElementalResult 'First' 60 $script:TestAccounts['First'] $now
if ((Get-ElementalState 'First').Wins -ne 1 -or !(Test-ElementalActive 'First')) { throw 'Wins/active wrong after victory 1' }

# Defeated -> click, Retries=1, Wins still 1
$act = Resolve-ElementalDetection 'First' 'defeated' $script:TestAccounts['First'] $now
if ($act -ne 'click') { throw 'Expected click on defeated' }
Set-ElementalResult 'First' 61 $script:TestAccounts['First'] $now
$st = Get-ElementalState 'First'
if ($st.Wins -ne 1 -or $st.Retries -ne 1) { throw 'Retries/Wins wrong after defeated' }

# Multi-account: enable Second before First reaches limit
Set-ElementalEnabled 'Second' $true
if (!(Test-AnyElementalActive)) { throw 'Expected active elemental rush' }

# Victory 2 hits limit (2) on First -> stop, no click; Second still keeps macros paused
$act = Resolve-ElementalDetection 'First' 'victory' $script:TestAccounts['First'] $now
if ($act -ne 'stop') { throw 'Expected stop at limit 2/2' }
if (Test-ElementalActive 'First') { throw 'First should be disabled after reaching limit' }
if ($null -ne (Get-BossTarget $clients $now $true $true $true)) { throw 'Second active should keep macros paused' }

# Out of keys (victory_nokeys) on Second -> stop, macros resume
$act = Resolve-ElementalDetection 'Second' 'victory_nokeys' $script:TestAccounts['Second'] $now
if ($act -ne 'stop' -or (Test-ElementalActive 'Second')) { throw 'Second should stop on victory_nokeys' }
if ((Get-BossTarget $clients $now $true $true $true).Key -ne 'account/First') { throw 'Macros should resume once all Elemental Rush stop' }

# Worker exit code 62 (out of keys post-click) stops account
Set-ElementalEnabled 'Second' $true
Set-ElementalResult 'Second' 62 $script:TestAccounts['Second'] $now
if (Test-ElementalActive 'Second') { throw 'Exit code 62 should stop account' }

# 3 consecutive unconfirmed (63) stops account
Set-ElementalEnabled 'Second' $true
Set-ElementalResult 'Second' 63 $script:TestAccounts['Second'] $now
Set-ElementalResult 'Second' 63 $script:TestAccounts['Second'] $now
if (!(Test-ElementalActive 'Second')) { throw 'Should stay active after 2 unconfirmed' }
Set-ElementalResult 'Second' 63 $script:TestAccounts['Second'] $now
if (Test-ElementalActive 'Second') { throw 'Should stop after 3 unconfirmed' }

Write-Host 'Elemental Rush scheduling checks passed'
