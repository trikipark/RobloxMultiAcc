# Offline test of RaidView.ps1: snapshot aggregation, sorting, formatting, disk reload, mutex detection, and unread cap.
$ErrorActionPreference = 'Stop'
$work = Join-Path ([IO.Path]::GetTempPath()) "RaidViewTest-$([guid]::NewGuid().ToString('N'))"
[void](New-Item -ItemType Directory -Path $work)
$script:ConfigPath = Join-Path $work 'config.json'

. "$PSScriptRoot\..\RaidView.ps1"

function Assert-Same($what, $got, $expected) {
    if ("$got" -cne "$expected") { throw "$what`: expected [$expected] but got [$got]" }
}

try {
    if (-not $script:RaidReady) { throw "Raid reader failed to load: $($script:RaidProblem)" }

    # ---- formatting and sorting
    Assert-Same 'count format' (Format-RaidViewCount 1234567) '1,234,567'
    $g1 = [pscustomobject]@{ Grade = 'S'; Quality = 94 }
    $g2 = [pscustomobject]@{ Grade = ''; Quality = -1 }
    Assert-Same 'grade present' (Format-RaidViewGrade $g1) 'S 94%'
    Assert-Same 'grade empty' (Format-RaidViewGrade $g2) ''

    $unsorted = @(
        [pscustomobject]@{ Name = 'Common Ring'; Rarity = 'Common'; Count = 5 },
        [pscustomobject]@{ Name = 'Unknown Item'; Rarity = ''; Count = 1 },
        [pscustomobject]@{ Name = 'Mythic Blade'; Rarity = 'Mythic'; Count = 1 },
        [pscustomobject]@{ Name = 'Mythic Staff'; Rarity = 'Mythic'; Count = 3 },
        [pscustomobject]@{ Name = 'Secret Mask'; Rarity = 'Secret'; Count = 1 }
    )
    $sortedNames = (@(Sort-RaidViewItems $unsorted) | ForEach-Object { $_.Name }) -join ','
    Assert-Same 'sort order' $sortedNames 'Unknown Item,Secret Mask,Mythic Staff,Mythic Blade,Common Ring'

    # ---- snapshots and disk sync
    $file = Join-Path $work 'raid-rewards.txt'
    $now = [datetime]::new(2026, 12, 29, 12, 0, 0, [DateTimeKind]::Utc)
    [RaidLog]::Load($file, $now.AddDays(-8))

    function New-TestDrop([string]$item, [string]$rarity, [bool]$salvaged, [string]$account, [datetime]$at, [long]$gems = 2000, [long]$salvage = 0, [string]$grade = '', [int]$quality = -1) {
        return New-Object RaidReward -Property @{
            At = $at; Account = $account; Boss = 'Siege Golem'; Level = 'Abyss'; Seconds = 25
            Item = $item; Rarity = $rarity; Salvaged = $salvaged; Salvage = $salvage; Gems = $gems
            Loot = '4 Large XP Scrolls'; Stats = if ($salvaged) { '' } else { '+15% DMG' }; Grade = $grade; Quality = $quality
        }
    }

    [RaidLog]::Add((New-TestDrop 'Old Core' 'Legendary' $true 'beta' $now.AddDays(-3) 1800 150))
    [RaidLog]::Add((New-TestDrop 'Crimson Core' 'Legendary' $true 'beta' $now.AddMinutes(-90) 2000 150))
    [RaidLog]::Add((New-TestDrop 'Frostbite Katana' 'Mythic' $false 'alpha' $now.AddMinutes(-40) 2100 0 'S' 92))
    [RaidLog]::Add((New-TestDrop 'Mask of the Owl Empress' 'Secret' $false 'beta' $now.AddMinutes(-10) 2400 0 'A' 88))

    # Sync from disk loads file and skips reload until changed
    Assert-Same 'initial sync loads' (Sync-RaidLogFromDisk $true) 'True'
    Assert-Same 'second sync skips unchanged' (Sync-RaidLogFromDisk $false) 'False'

    $sh = Get-RaidViewSnapshot $now 'h' ''
    $sd = Get-RaidViewSnapshot $now 'd' ''
    $sw = Get-RaidViewSnapshot $now 'w' ''
    Assert-Same '1h raids' $sh.Summary.Raids 2
    Assert-Same '24h raids' $sd.Summary.Raids 3
    Assert-Same '7d raids' $sw.Summary.Raids 4
    Assert-Same '24h gems include salvage' $sd.Summary.Gems (2000 + 150 + 2100 + 2400)
    Assert-Same '24h kept count' $sd.Summary.Kept 2
    Assert-Same '24h loot scrolls' $sd.Summary.Loot['Large XP Scrolls'] 12
    Assert-Same '24h kept order newest first' ((@($sd.KeptDrops) | ForEach-Object { $_.Rarity }) -join ',') 'Secret,Mythic'
    Assert-Same '24h kept items summary' ((@($sd.KeptItems) | ForEach-Object { $_.Name }) -join ',') 'Mask of the Owl Empress,Frostbite Katana'
    Assert-Same '24h salvaged items summary' ((@($sd.SalvagedItems) | ForEach-Object { $_.Name }) -join ',') 'Crimson Core'
    Assert-Same '24h account summaries' ((@($sd.AccountSummaries) | ForEach-Object { "$($_.Name):$($_.Sum.Raids)" }) -join ',') 'alpha:1,beta:2'

    # Single account filter
    $sa = Get-RaidViewSnapshot $now 'd' 'alpha'
    Assert-Same 'alpha raids' $sa.Summary.Raids 1
    Assert-Same 'alpha account summaries empty' $sa.AccountSummaries.Count 0
    Assert-Same 'alpha keeps AllAccountSummaries populated' $sa.AllAccountSummaries.Count 2

    # Unknown account falls back to all
    $su = Get-RaidViewSnapshot $now 'd' 'nonexistent'
    Assert-Same 'unknown account fallback' "$($su.Account)|$($su.Summary.Raids)" '|3'

    # Quiet window returns 0 raids
    $sq = Get-RaidViewSnapshot $now.AddHours(12) 'h' ''
    Assert-Same 'quiet window raids' $sq.Summary.Raids 0

    # Append directly on disk and confirm Sync-RaidLogFromDisk picks it up
    Start-Sleep -Milliseconds 30
    $extra = [RaidLog]::Write((New-TestDrop 'Arcane Shard' 'Epic' $true 'alpha' $now.AddMinutes(-2) 1900 60))
    [IO.File]::AppendAllText($file, "$extra`r`n", (New-Object Text.UTF8Encoding $false))
    Assert-Same 'sync detects appended line' (Sync-RaidLogFromDisk $false) 'True'
    Assert-Same 'reloaded count after append' (Get-RaidViewSnapshot $now 'd' '').Summary.Raids 4

    # ---- mutex detection matches RaidBot.ps1 formula
    $mName1 = Get-RaidBotMutexName $work
    $mName2 = Get-RaidBotMutexName "$work\"
    Assert-Same 'mutex name normalized' $mName1 $mName2
    Assert-Same 'bot inactive before mutex' (Test-RaidBotActive $work) 'False'
    $m = New-Object System.Threading.Mutex($false, $mName1)
    try {
        Assert-Same 'bot active while mutex held' (Test-RaidBotActive $work) 'True'
    } finally {
        $m.Dispose()
    }
    Assert-Same 'bot inactive after dispose' (Test-RaidBotActive $work) 'False'

    # ---- unread popup cap at 30
    $png = [IO.File]::ReadAllBytes("$PSScriptRoot\raid-popups\popup04.png")
    for ($i = 0; $i -lt 35; $i++) {
        $r = New-Object RaidReward -Property @{ At = $now.AddSeconds($i); Problem = 'name' }
        $d = New-Object RaidDrop -Property @{ Reward = $r; Popup = $png }
        Save-RaidViewUnreadPopup $d $work
    }
    Assert-Same 'unread popup cap' @(Get-ChildItem -LiteralPath (Join-Path $work 'raid-unread') -Filter '*.png').Count 30

    # ---- picture cache cleanup
    Clear-RaidIconCache

    # ---- preview live ClientLinks sync
    $script:IsPreview = $true
    $script:Bindings = @{}
    $script:restoreCalls = 0
    function Restore-ClientLinks($saved, $clients) {
        $script:restoreCalls++
        if ($saved.alpha) { $script:Bindings['alpha'] = @{ Pid = 100; Key = [string]$saved.alpha } }
    }
    try {
        [IO.File]::WriteAllText($script:ConfigPath, '{"ClientLinks":{"alpha":"client/100/123"}}', (New-Object Text.UTF8Encoding $false))
        $script:RaidViewState.ConfigStamp = ''
        $script:RaidViewState.LinksSig = ''
        Sync-RaidWatchLinks
        Assert-Same 'preview sync calls restore' $script:restoreCalls 1
        Assert-Same 'preview sync updates LinksSig' $script:RaidViewState.LinksSig 'client/100/123=alpha'
        Sync-RaidWatchLinks
        Assert-Same 'preview sync skips unchanged config' $script:restoreCalls 1
        Start-Sleep -Milliseconds 30
        [IO.File]::WriteAllText($script:ConfigPath, '{"ClientLinks":{"alpha":"client/100/456"}}', (New-Object Text.UTF8Encoding $false))
        Sync-RaidWatchLinks
        Assert-Same 'preview sync reloads changed config' $script:restoreCalls 2
        Assert-Same 'preview sync updates LinksSig after change' $script:RaidViewState.LinksSig 'client/100/456=alpha'
    } finally {
        $script:IsPreview = $false
        $script:Bindings = @{}
        Remove-Item function:Restore-ClientLinks -ErrorAction SilentlyContinue
    }

    # ---- rare drop alert parity
    function Get-RareFor([string]$level) {
        return (@('Divine', 'Secret', 'Limited', 'Mythic', 'Legendary', '') | Where-Object {
            Test-RaidViewRareDrop (New-TestDrop 'Thing' $_ $false 'alpha' $now) $level
        }) -join ','
    }
    Assert-Same 'best alerts above Mythic' (Get-RareFor 'best') 'Divine,Secret,Limited'
    Assert-Same 'best alerts Grade S Mythic' (Test-RaidViewRareDrop (New-TestDrop 'Katana' 'Mythic' $false 'alpha' $now 2000 0 'S' 92) 'best') 'True'
    Assert-Same 'best skips Grade A Mythic' (Test-RaidViewRareDrop (New-TestDrop 'Crest' 'Mythic' $false 'alpha' $now 2000 0 'A' 84) 'best') 'False'
    Assert-Same 'best skips salvaged Secret' (Test-RaidViewRareDrop (New-TestDrop 'Mask' 'Secret' $true 'alpha' $now) 'best') 'False'
    Assert-Same 'mythic alerts all Mythics' (Get-RareFor 'mythic') 'Divine,Secret,Limited,Mythic'
    Assert-Same 'off alerts nothing' (Get-RareFor 'off') ''

    $rDrop = New-Object RaidDrop -Property @{ Reward = (New-TestDrop 'Mask of the Owl Empress' 'Secret' $false 'beta' $now 2400 0 'S' 96); Popup = $png }
    Assert-Same 'drop alert text' (Format-RaidViewDropAlert $rDrop) "beta got Mask of the Owl Empress (Secret), S 96%`n+15% DMG`nSiege Golem, Abyss"
    $uReward = New-Object RaidReward -Property @{ At = $now; Account = 'alpha'; Boss = 'Siege Golem'; Level = 'Abyss'; Problem = 'name' }
    $uDrop = New-Object RaidDrop -Property @{ Reward = $uReward; Popup = $png }
    Assert-Same 'unread alert text' (Format-RaidViewDropAlert $uDrop) "alpha got something I could not read.`nSiege Golem, Abyss"

    # ---- KeptAccounts owner labels in Summary
    $ownersFile = Join-Path $work 'raid-owners.txt'
    [RaidLog]::Load($ownersFile, $now.AddDays(-8))
    [RaidLog]::Add((New-TestDrop 'Solo Mask' 'Secret' $false 'alpha' $now.AddMinutes(-5)))
    [RaidLog]::Add((New-TestDrop 'Pair Blade' 'Mythic' $false 'beta' $now.AddMinutes(-4)))
    [RaidLog]::Add((New-TestDrop 'Pair Blade' 'Mythic' $false 'alpha' $now.AddMinutes(-3)))
    [RaidLog]::Add((New-TestDrop 'Multi Orb' 'Mythic' $false 'alpha' $now.AddMinutes(-2)))
    [RaidLog]::Add((New-TestDrop 'Multi Orb' 'Mythic' $false 'alpha' $now.AddMinutes(-1)))
    [RaidLog]::Add((New-TestDrop 'Multi Orb' 'Mythic' $false 'beta' $now))
    $osnap = Get-RaidViewSnapshot $now 'd' ''
    $oMap = @{}
    foreach ($it in $osnap.KeptItems) { $oMap[$it.Name] = $it.KeptAccounts }
    Assert-Same 'single owner' $oMap['Solo Mask'] 'alpha'
    Assert-Same 'two owners single each' $oMap['Pair Blade'] 'alpha, beta'
    Assert-Same 'two owners with counts' $oMap['Multi Orb'] 'alpha x2, beta x1'

    # ---- bot configured & lock mutex detection
    $botCfg = Join-Path $work 'config.raidbot.json'
    $script:RaidBotCfgCache = @{ Path = ''; Stamp = ''; Configured = $false }
    Assert-Same 'missing bot cfg is not configured' (Test-RaidBotConfigured $botCfg) 'False'
    $fakeTok = "12345678:$('Ab-_5' * 7)"
    [IO.File]::WriteAllText($botCfg, "{`"Token`":`"$fakeTok`"}", (New-Object Text.UTF8Encoding $false))
    Assert-Same 'token without admin is not configured' (Test-RaidBotConfigured $botCfg) 'False'
    Start-Sleep -Milliseconds 30
    [IO.File]::WriteAllText($botCfg, '{"Token":"bad","Admin":"42"}', (New-Object Text.UTF8Encoding $false))
    Assert-Same 'bad token with admin is not configured' (Test-RaidBotConfigured $botCfg) 'False'
    Start-Sleep -Milliseconds 30
    [IO.File]::WriteAllText($botCfg, "{`"Token`":`"$fakeTok`",`"Admin`":`"42`"}", (New-Object Text.UTF8Encoding $false))
    Assert-Same 'valid token and admin is configured' (Test-RaidBotConfigured $botCfg) 'True'

    $lockName = Get-RaidBotLockMutexName $botCfg
    $expectedLock = "RaidBot-$(Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($botCfg.ToLowerInvariant())))"
    Assert-Same 'lock mutex name matches RaidBot.ps1' $lockName $expectedLock
    Assert-Same 'bot not running before mutex' (Test-RaidBotRunning $botCfg) 'False'
    $lm = New-Object System.Threading.Mutex($false, $lockName)
    try {
        Assert-Same 'bot running while lock mutex held' (Test-RaidBotRunning $botCfg) 'True'
    } finally {
        $lm.Dispose()
    }
    Assert-Same 'bot not running after lock dispose' (Test-RaidBotRunning $botCfg) 'False'

    'RaidView: all tests passed.'
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
