$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\FpsCap.ps1"
function Write-Log($msg) { $script:Logged += @($msg) }
function Save-Config { $script:Saves++ }
function Get-Process { $script:Running }
function Find-Account($name) { $script:Accounts | Where-Object { $_.Name -eq $name } | Select-Object -First 1 }
function Assert-Equal($actual, $expected, $what) { if ($actual -ne $expected) { throw "${what}: expected $expected, got $actual" } }

# Work on a temporary copy so the real Roblox settings are never touched.
$dir = Join-Path ([IO.Path]::GetTempPath()) ('TestFpsCap-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
$path = Join-Path $dir 'settings.xml'
$script:FpsPath = $path
$xml = "<roblox>`n`t<int name=`"FramerateCap`">-1</int>`n`t<int name=`"RCCProfilerRecordFrameRate`">1</int>`n`t<string name=`"Note`">caf$([char]0xE9)</string>`n</roblox>"
try {
    [IO.File]::WriteAllText($path, $xml)
    $script:Running = $null; $script:Logged = @(); $script:Saves = 0
    $a = @{ Name = 'A'; Fps = 30 }; $b = @{ Name = 'B'; Fps = 0 }; $c = @{ Name = 'C'; Fps = 144 }
    $script:Accounts = @($a, $b, $c)

    Set-ClientFpsCap $a; Assert-Equal (Read-FpsSetting) 30 'capped account'
    Assert-Equal $script:Saves 1 'your own setting is saved to config before the first change'
    Set-ClientFpsCap $c; Assert-Equal (Read-FpsSetting) 144 'second capped account'
    Set-ClientFpsCap $b; Assert-Equal (Read-FpsSetting) -1 'account without a cap gets your own setting'
    if ([IO.File]::ReadAllText($path) -cne $xml) { throw 'rest of the file changed' }
    if ([IO.File]::ReadAllBytes($path)[0] -ne 60) { throw 'a byte order mark was added' }
    Assert-Equal @(Get-ChildItem $dir).Count 1 'no temporary file left behind'

    # A launch, tick by tick: a running client writes its own cap back while the next account is starting.
    $script:Pending = New-Object System.Collections.ArrayList; $script:LaunchAfter = [datetime]::MinValue
    [void]$script:Pending.Add(@{ Name = 'A' })
    Update-FpsCap; Assert-Equal (Read-FpsSetting) 30 'cap set while launching'
    [IO.File]::WriteAllText($path, $xml.Replace('>-1<', '>144<'))
    Update-FpsCap; Assert-Equal (Read-FpsSetting) 30 'cap held against another client'
    $script:Pending.Clear(); $script:LaunchAfter = (Get-Date).AddSeconds(60)
    Update-FpsCap; Assert-Equal (Read-FpsSetting) 30 'cap kept while the client settles'
    $script:LaunchAfter = [datetime]::MinValue
    Update-FpsCap; Assert-Equal (Read-FpsSetting) -1 'your own setting back after the launch'
    $Snapshot = 'x'; [void]$script:Pending.Add(@{ Name = 'A' })
    Update-FpsCap; Assert-Equal (Read-FpsSetting) -1 'snapshot mode leaves the file alone'
    $Snapshot = $null; $script:Pending.Clear()

    Set-ClientFpsCap $a; Restore-FpsCap
    Assert-Equal (Read-FpsSetting) -1 'restore on close'
    Assert-Equal $script:FpsOriginal -1 'original kept while accounts have caps'

    Set-ClientFpsCap $a; $a.Fps = 0; $c.Fps = 0; $script:Running = 'client'
    Set-ClientFpsCap $b; Assert-Equal (Read-FpsSetting) -1 'all caps removed'
    Assert-Equal $script:FpsOriginal -1 'original kept while a client is running'
    $script:Running = $null; Update-FpsCap
    Assert-Equal $script:FpsOriginal $null 'original forgotten'

    [IO.File]::WriteAllText($path, $xml.Replace('>-1<', '>60<'))
    Set-ClientFpsCap $b; Update-FpsCap; Assert-Equal (Read-FpsSetting) 60 'no caps: file left alone'

    foreach ($bad in $null, '', 'abc', 17, -1) { Assert-Equal (Get-FpsCap $bad) 0 "value '$bad' means no cap" }
    Assert-Equal (Get-FpsCap '30') 30 'text value'
    Assert-Equal (Format-FpsCap 30) '30' 'list text'; Assert-Equal (Format-FpsCap $null) '-' 'list text without a cap'

    # A half-written file must not be saved back truncated.
    $a.Fps = 30; $half = $xml.Substring(0, $xml.Length - 20)
    [IO.File]::WriteAllText($path, $half)
    Set-ClientFpsCap $a
    if ([IO.File]::ReadAllText($path) -cne $half) { throw 'a half-written file was changed' }
    Assert-Equal $script:Logged.Count 0 'one miss is not reported'
    [IO.File]::WriteAllText($path, $xml)
    Set-ClientFpsCap $a; Assert-Equal (Read-FpsSetting) 30 'next try works'

    # Locked by another program: the old file survives, and the warning comes once.
    $a.Fps = 45; $lock = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    try { 1..5 | ForEach-Object { Set-ClientFpsCap $a } } finally { $lock.Dispose() }
    Assert-Equal (Read-FpsSetting) 30 'locked file unchanged'
    Assert-Equal $script:Logged.Count 1 'locked file warns once'
    Assert-Equal @(Get-ChildItem $dir).Count 1 'no temporary file left after a failure'

    Set-ClientFpsCap $a; $script:Logged = @(); $script:FpsPath = "$path.missing"
    1..5 | ForEach-Object { Set-ClientFpsCap $a }
    Assert-Equal $script:Logged.Count 1 'missing file warns once'
    Write-Host 'FPS cap checks passed'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
