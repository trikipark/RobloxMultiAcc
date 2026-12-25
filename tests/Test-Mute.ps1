$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\FpsCap.ps1"
. "$PSScriptRoot\..\Mute.ps1"
function Write-Log($msg) { $script:Logged += @($msg) }
function Save-Config { $script:Saves++ }
function Get-Process { $script:Running }
function Find-Account($name) { $script:Accounts | Where-Object { $_.Name -eq $name } | Select-Object -First 1 }
function Assert-Equal($actual, $expected, $what) { if ($actual -cne $expected) { throw "${what}: expected '$expected', got '$actual'" } }

# Work on a temporary copy so the real Roblox settings are never touched.
$dir = Join-Path ([IO.Path]::GetTempPath()) ('TestMute-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
$path = Join-Path $dir 'settings.xml'
$script:FpsPath = $path
$own = '0.300000012'
$xml = "<roblox>`n`t<int name=`"FramerateCap`">-1</int>`n`t<float name=`"MasterVolume`">$own</float>`n`t<float name=`"MasterVolumeStudio`">1</float>`n`t<float name=`"VoiceChatVolume`">1</float>`n`t<string name=`"Note`">caf$([char]0xE9)</string>`n</roblox>"
function Set-File($volume, $cap = -1) { [IO.File]::WriteAllText($path, $xml.Replace(">$own<", ">$volume<").Replace('>-1<', ">$cap<")) }
try {
    [IO.File]::WriteAllText($path, $xml)
    $script:Running = $null; $script:Logged = @(); $script:Saves = 0
    $a = @{ Name = 'A'; Fps = 15; Mute = $true }; $b = @{ Name = 'B'; Fps = 0; Mute = $false }; $c = @{ Name = 'C' }   # C was saved before mute existed
    $script:Accounts = @($a, $b, $c)

    Set-ClientMute $a; Assert-Equal (Read-Volume) '0' 'muted account'
    Assert-Equal $script:VolumeOriginal $own 'your own volume is remembered exactly'
    Assert-Equal $script:Saves 1 'your own volume is saved to config before the first change'
    if ([IO.File]::ReadAllText($path) -cne $xml.Replace(">$own<", '>0<')) { throw 'something other than the master volume changed' }
    Set-ClientMute $b; Assert-Equal (Read-Volume) $own 'account with sound gets your own volume'
    Set-ClientMute $a; Set-ClientMute $c; Assert-Equal (Read-Volume) $own 'account saved before mute existed has sound'
    if ([IO.File]::ReadAllText($path) -cne $xml) { throw 'rest of the file changed' }
    if ([IO.File]::ReadAllBytes($path)[0] -ne 60) { throw 'a byte order mark was added' }
    Assert-Equal @(Get-ChildItem $dir).Count 1 'no temporary file left behind'

    # A launch, tick by tick, with the FPS cap in the same file and running clients saving their own values.
    $script:Pending = New-Object System.Collections.ArrayList; $script:LaunchAfter = [datetime]::MinValue; $script:Running = 'client'
    [void]$script:Pending.Add(@{ Name = 'A' })
    Update-FpsCap; Update-Mute; Assert-Equal "$(Read-Volume) $(Read-FpsSetting)" '0 15' 'muted and capped while launching'
    Set-File $own 144
    Update-FpsCap; Update-Mute; Assert-Equal "$(Read-Volume) $(Read-FpsSetting)" '0 15' 'both held against a client with sound'
    $script:Pending.Clear(); $script:LaunchAfter = (Get-Date).AddSeconds(60)
    Update-FpsCap; Update-Mute; Assert-Equal (Read-Volume) '0' 'mute kept while the client settles'
    [void]$script:Pending.Add(@{ Name = 'B' }); Set-File 0 15
    Update-FpsCap; Update-Mute; Assert-Equal "$(Read-Volume) $(Read-FpsSetting)" "$own -1" 'account with sound is not muted by a running muted client'
    $script:Pending.Clear(); $script:LaunchAfter = [datetime]::MinValue; Set-File 0 15
    Update-FpsCap; Update-Mute; Assert-Equal "$(Read-Volume) $(Read-FpsSetting)" "$own -1" 'your own settings back after the launch'
    $Snapshot = 'x'; [void]$script:Pending.Add(@{ Name = 'A' })
    Update-Mute; Assert-Equal (Read-Volume) $own 'snapshot mode leaves the file alone'
    $Snapshot = $null; $script:Pending.Clear()

    # A volume you pick in a game becomes your own, between launches and during a muted one.
    Set-File 0.8; Update-Mute; Assert-Equal "$(Read-Volume) $script:VolumeOriginal" '0.8 0.8' 'volume changed in a game is kept'
    Set-ClientMute $a; Set-File 0.5; Set-ClientMute $a; Restore-Volume
    Assert-Equal "$(Read-Volume) $script:VolumeOriginal" '0.5 0.5' 'volume changed during a muted launch is kept'
    $script:Saves = 0; 1..5 | ForEach-Object { Update-Mute }; Assert-Equal $script:Saves 0 'config is not saved when nothing changed'

    # Unmuting every account.
    $a.Mute = $false; Set-File 0; Update-Mute
    Assert-Equal "$(Read-Volume) $script:VolumeOriginal" '0.5 0.5' 'volume remembered while a client is running'
    $script:Running = $null; Update-Mute; Assert-Equal $script:VolumeOriginal $null 'volume forgotten'
    Set-File 0; Set-ClientMute $b; Update-Mute; Assert-Equal (Read-Volume) '0' 'nothing muted: file left alone'

    # Roblox already at 0 before any account is muted: nothing to put back.
    $a.Mute = $true; Set-ClientMute $a; Set-ClientMute $b; Restore-Volume
    Assert-Equal (Read-Volume) '0' 'your own 0 stays 0'; Assert-Equal $script:VolumeOriginal $null 'a 0 is never saved as your volume'

    foreach ($bad in $null, '', 'abc', '0', 0, -1) { Assert-Equal (Get-OwnVolume $bad) $null "saved value '$bad' is ignored" }
    Assert-Equal (Get-OwnVolume ('{"v":0.25}' | ConvertFrom-Json).v) '0.25' 'number in a hand-edited config'

    # A half-written file must not be saved back truncated.
    $half = $xml.Substring(0, $xml.Length - 20); [IO.File]::WriteAllText($path, $half)
    Set-ClientMute $a
    if ([IO.File]::ReadAllText($path) -cne $half) { throw 'a half-written file was changed' }
    Assert-Equal $script:Logged.Count 0 'one miss is not reported'
    [IO.File]::WriteAllText($path, $xml); Set-ClientMute $a; Assert-Equal (Read-Volume) '0' 'next try works'

    # Locked by another program: the old file survives, and the warning comes once.
    Set-File $own; $lock = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    try { 1..5 | ForEach-Object { Set-ClientMute $a } } finally { $lock.Dispose() }
    Assert-Equal (Read-Volume) $own 'locked file unchanged'
    Assert-Equal $script:Logged.Count 1 'locked file warns once'
    Assert-Equal @(Get-ChildItem $dir).Count 1 'no temporary file left after a failure'

    # Roblox has not written a master volume yet.
    Set-ClientMute $a; $script:Logged = @()
    [IO.File]::WriteAllText($path, $xml.Replace('"MasterVolume"', '"Other"'))
    1..5 | ForEach-Object { Set-ClientMute $a }; Assert-Equal $script:Logged.Count 1 'missing volume warns once'
    Write-Host 'Mute checks passed'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
