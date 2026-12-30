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

    # ---- Raid Link: linked, and running
    $linkCfg = Join-Path $work 'config.raidlink.json'
    $script:RaidLinkCache = @{ Path = ''; Stamp = ''; Ready = $false }
    Assert-Same 'not linked without its settings' (Test-RaidLinkReady $linkCfg) 'False'
    [IO.File]::WriteAllText($linkCfg, '{"Key":"abc"}')
    Assert-Same 'a key alone is not linked yet' (Test-RaidLinkReady $linkCfg) 'False'
    Start-Sleep -Milliseconds 30
    [IO.File]::WriteAllText($linkCfg, '{"Key":"abc","Linked":true}')
    Assert-Same 'linked' (Test-RaidLinkReady $linkCfg) 'True'
    Start-Sleep -Milliseconds 30
    [IO.File]::WriteAllText($linkCfg, '{"Key":"","Linked":false}')
    Assert-Same 'removed in the bot' (Test-RaidLinkReady $linkCfg) 'False'
    Assert-Same 'not running' (Test-RaidLinkRunning $linkCfg) 'False'
    $lm = New-Object System.Threading.Mutex($false, (Get-RaidLinkMutexName $linkCfg))
    try { Assert-Same 'running' (Test-RaidLinkRunning $linkCfg) 'True' } finally { $lm.Dispose() }
    Assert-Same 'not running any more' (Test-RaidLinkRunning $linkCfg) 'False'

    # ---- which program looks at the games
    $script:RaidViewState.SnapshotDir = $work; $readerMutex = New-Object System.Threading.Mutex($false, ([RaidWatch]::BotWatchMutexName($work)))
    try {
        Assert-Same 'a Raid Link from another folder' (Get-RaidReaderName) 'Raid Link'
        $awareMutex = New-Object System.Threading.Mutex($false, (Get-RaidBotAwareMutexName $work))
        try { Assert-Same 'somebody''s own bot' "$(Get-RaidReaderName), $((Get-RaidViewStatusInfo).Text)" 'Raid Bot, Watching via Raid Bot' } finally { $awareMutex.Dispose() }
        $lm = New-Object System.Threading.Mutex($false, (Get-RaidLinkMutexName))
        try { Assert-Same 'Raid Link' "$(Get-RaidReaderName), $((Get-RaidViewStatusInfo).Text)" 'Raid Link, Watching via Raid Link' } finally { $lm.Dispose() }
    } finally { $readerMutex.Dispose() }
    Assert-Same 'the manager itself' (Get-RaidReaderName) ''
    $script:RaidViewState.SnapshotDir = ''

    # ---- the lock of somebody's own bot
    $botCfg = Join-Path $work 'config.raidbot.json'
    Assert-Same 'lock mutex name matches RaidBot.ps1' (Get-RaidBotLockMutexName $botCfg) "RaidBot-$(Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($botCfg.ToLowerInvariant())))"

    # ---- regression #1: Sync-RaidLogFromDisk is strictly read-only (never rewrites or drops raids on an 8-day+ log)
    $r1Dir = Join-Path $work 'r1'
    [void](New-Item -ItemType Directory -Path $r1Dir)
    $savedConfig = $script:ConfigPath
    $script:ConfigPath = Join-Path $r1Dir 'config.json'
    try {
        $r1File = Join-Path $r1Dir 'raid-rewards.txt'
        $utcNow = [datetime]::UtcNow
        $sb = New-Object Text.StringBuilder
        for ($i = 0; $i -lt 5; $i++) { [void]$sb.AppendLine([RaidLog]::Write((New-TestDrop 'Ancient' 'Epic' $true 'alpha' $utcNow.AddDays(-10).AddMinutes($i)))) }
        for ($i = 0; $i -lt 5; $i++) { [void]$sb.AppendLine([RaidLog]::Write((New-TestDrop 'Recent' 'Legendary' $true 'alpha' $utcNow.AddMinutes(-30 + $i)))) }
        [IO.File]::WriteAllText($r1File, $sb.ToString(), (New-Object Text.UTF8Encoding $false))
        $beforeBytes = [IO.File]::ReadAllBytes($r1File)
        $script:RaidViewState.Loaded = $false
        $script:RaidViewState.FileStamp = ''
        Assert-Same 'r1 forced read-only sync loads' (Sync-RaidLogFromDisk $true) 'True'
        $afterBytes = [IO.File]::ReadAllBytes($r1File)
        Assert-Same 'r1 reload does not rewrite file' ($beforeBytes.Length -eq $afterBytes.Length) 'True'
        Assert-Same 'r1 old lines stay on disk' @(Get-Content $r1File).Count 10
        Assert-Same 'r1 in-memory keeps only recent' (Get-RaidViewSnapshot $utcNow 'w' '').Summary.Raids 5

        # Interleave 40 rapid appends with Sync-RaidLogFromDisk and LoadReadOnly -> zero lost raids
        for ($i = 0; $i -lt 40; $i++) {
            $line = [RaidLog]::Write((New-TestDrop "Drop$i" 'Legendary' $true 'beta' $utcNow.AddMinutes(-5).AddSeconds($i)))
            [IO.File]::AppendAllText($r1File, "$line`r`n", (New-Object Text.UTF8Encoding $false))
            if ($i % 3 -eq 0) { [void](Sync-RaidLogFromDisk $false) }
            if ($i % 11 -eq 0) { [void](Sync-RaidLogFromDisk $true) }
        }
        Assert-Same 'r1 zero raids lost after 40 appends' @(Get-Content $r1File).Count 50
        [void](Sync-RaidLogFromDisk $false)
        Assert-Same 'r1 memory sees all 45 recent raids' (Get-RaidViewSnapshot $utcNow 'w' '').Summary.Raids 45
    } finally {
        $script:ConfigPath = $savedConfig
    }

    # ---- regression #2 & #4: legacy bot lock detected, token-waiting new bot NOT active, actively watching new bot IS active
    $r2Dir = Join-Path $work 'r2'
    [void](New-Item -ItemType Directory -Path $r2Dir)
    $r2Cfg = Join-Path $r2Dir 'config.raidbot.json'
    $r2OldName = [RaidWatch]::OldBotLockName($r2Cfg)
    $r2AwareName = [RaidWatch]::BotAwareMutexName($r2Dir)
    $r2WatchName = [RaidWatch]::BotWatchMutexName($r2Dir)
    Assert-Same 'r2 bot inactive initially' ([RaidWatch]::BotActive($r2Dir, [string[]]@($r2Cfg))) 'False'
    $oldM = New-Object System.Threading.Mutex($false, $r2OldName)
    try {
        Assert-Same 'r2 old pre-update bot lock is active' ([RaidWatch]::BotActive($r2Dir, [string[]]@($r2Cfg))) 'True'
        $awareM = New-Object System.Threading.Mutex($false, $r2AwareName)
        try {
            Assert-Same 'r4 new bot waiting for token is not active' ([RaidWatch]::BotActive($r2Dir, [string[]]@($r2Cfg))) 'False'
            $watchM = New-Object System.Threading.Mutex($false, $r2WatchName)
            try {
                Assert-Same 'r4 new bot actively tracking is active' ([RaidWatch]::BotActive($r2Dir, [string[]]@($r2Cfg))) 'True'
            } finally { $watchM.Dispose() }
        } finally { $awareM.Dispose() }
    } finally { $oldM.Dispose() }

    # ---- regression #3: WatchMutex prevents two trackers even without UI timer, and handoff dedups same popup
    $r3Dir = Join-Path $work 'r3'
    [void](New-Item -ItemType Directory -Path $r3Dir)
    $r3LockName = [RaidWatch]::WatchMutexName($r3Dir)
    $oldPause = [RaidWatch]::Pause
    [RaidWatch]::Pause = 100
    $holder = New-Object System.Threading.Mutex($false, $r3LockName)
    $acquired = $holder.WaitOne(0)
    try {
        Assert-Same 'r3 external holder acquired lock' $acquired 'True'
        [RaidWatch]::Start($r3Dir, $false)
        Start-Sleep -Milliseconds 350
        Assert-Same 'r3 watcher waits while lock held' ([RaidWatch]::Watching) 'False'
        # meanwhile it follows the list: what the other program writes is news here too, but what was there before is not
        Assert-Same 'r3 nothing new yet' ($null -eq [RaidWatch]::Next()) 'True'
        [IO.File]::AppendAllText((Join-Path $r3Dir 'raid-rewards.txt'), "$([RaidLog]::Write((New-TestDrop 'From the other one' 'Secret' $false 'alpha' ([datetime]::UtcNow))))`r`n")
        $followed = $null; $deadline = (Get-Date).AddSeconds(3)
        while (-not $followed -and (Get-Date) -lt $deadline) { $followed = [RaidWatch]::Next(); Start-Sleep -Milliseconds 50 }
        Assert-Same 'r3 follows the list' "$($followed.Reward.Item) $([RaidLog]::Sum([datetime]::MinValue, '').Raids)" 'From the other one 1'
        $holder.ReleaseMutex()
        $acquired = $false
        $deadline = (Get-Date).AddSeconds(2)
        while (-not [RaidWatch]::Watching -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 50 }
        Assert-Same 'r3 watcher acquires after release' ([RaidWatch]::Watching) 'True'
        Assert-Same 'r3 tells it once' ($null -eq [RaidWatch]::Next()) 'True'
    } finally {
        [RaidWatch]::Stop()
        [RaidWatch]::Pause = $oldPause
        if ($acquired) { try { $holder.ReleaseMutex() } catch { } }
        $holder.Dispose()
    }
    $dedupFile = Join-Path $work 'dedup.txt'
    [RaidLog]::LoadReadOnly($dedupFile, $now.AddDays(-8))
    [RaidLog]::Add((New-TestDrop 'Echo Blade' 'Mythic' $false 'alpha' $now))
    Assert-Same 'r3 dedup exact same within 12s' ([RaidLog]::HasRecentSame((New-TestDrop 'Echo Blade' 'Mythic' $false 'alpha' $now.AddSeconds(5)), 12)) 'True'
    Assert-Same 'r3 dedup allows after 12s' ([RaidLog]::HasRecentSame((New-TestDrop 'Echo Blade' 'Mythic' $false 'alpha' $now.AddSeconds(20)), 12)) 'False'
    Assert-Same 'r3 dedup allows different account' ([RaidLog]::HasRecentSame((New-TestDrop 'Echo Blade' 'Mythic' $false 'beta' $now.AddSeconds(2)), 12)) 'False'

    # ---- regression #5: incremental SyncNew is fast on a large log and detects rewrites of >= length
    $r5Dir = Join-Path $work 'r5'
    [void](New-Item -ItemType Directory -Path $r5Dir)
    $savedConfig5 = $script:ConfigPath
    $script:ConfigPath = Join-Path $r5Dir 'config.json'
    try {
        $r5File = Join-Path $r5Dir 'raid-rewards.txt'
        $utc5 = [datetime]::UtcNow
        $sampleLine = [RaidLog]::Write((New-TestDrop 'Crimson Core' 'Legendary' $true 'alpha' $utc5.AddHours(-2)))
        $sb5 = New-Object Text.StringBuilder
        for ($i = 0; $i -lt 10000; $i++) { [void]$sb5.Append($sampleLine).Append("`r`n") }
        [IO.File]::WriteAllText($r5File, $sb5.ToString(), (New-Object Text.UTF8Encoding $false))
        $script:RaidViewState.Loaded = $false
        $script:RaidViewState.FileStamp = ''
        Assert-Same 'r5 initial load succeeds' (Sync-RaidLogFromDisk $true) 'True'
        $expectedFirst = [RaidLog]::FirstAt
        Assert-Same 'r5 FirstAt matches Sum.First' $expectedFirst ([RaidLog]::Sum([datetime]::MinValue, '').First)
        Start-Sleep -Milliseconds 30
        $newLine = [RaidLog]::Write((New-TestDrop 'Fresh Drop' 'Secret' $false 'beta' $utc5.AddSeconds(-1)))
        [IO.File]::AppendAllText($r5File, "$newLine`r`n", (New-Object Text.UTF8Encoding $false))
        $sw5 = [Diagnostics.Stopwatch]::StartNew()
        $didSync = Sync-RaidLogFromDisk $false
        $sw5.Stop()
        Assert-Same 'r5 incremental sync detects new line' $didSync 'True'
        Assert-Same 'r5 count after 1 append' (Get-RaidViewSnapshot $utc5 'w' '').Summary.Raids 10001
        if ($sw5.ElapsedMilliseconds -gt 250) { throw "r5 incremental sync too slow: $($sw5.ElapsedMilliseconds) ms" }

        # Rewrite file with different content of GREATER length to prove tailAnchor detects it
        $rwSb = New-Object Text.StringBuilder
        $rwLine = [RaidLog]::Write((New-TestDrop 'Rewritten Drop' 'Mythic' $false 'gamma' $utc5.AddMinutes(-1)))
        for ($i = 0; $i -lt 10005; $i++) { [void]$rwSb.Append($rwLine).Append("`r`n") }
        Start-Sleep -Milliseconds 30
        [IO.File]::WriteAllText($r5File, $rwSb.ToString(), (New-Object Text.UTF8Encoding $false))
        Assert-Same 'r5 anchor detects rewrite of greater length' (Sync-RaidLogFromDisk $false) 'True'
        Assert-Same 'r5 reloaded rewritten account' (Get-RaidViewSnapshot $utc5 'w' 'gamma').Summary.Raids 10005
    } finally {
        $script:ConfigPath = $savedConfig5
    }

    # ---- regression #6: RaidBot.ps1 writes raid-bot.error.log on fatal startup error
    $r6Dir = Join-Path $work 'r6'
    [void](New-Item -ItemType Directory -Path $r6Dir)
    $r6Cfg = Join-Path $r6Dir 'config.raidbot.json'
    [IO.File]::WriteAllText($r6Cfg, '{corrupt', (New-Object Text.UTF8Encoding $false))
    $botScript = Join-Path $PSScriptRoot '..\RaidBot.ps1'
    $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $botScript -ConfigPath $r6Cfg
    Assert-Same 'r6 corrupt config exit code' $LASTEXITCODE 2
    $r6Err = Join-Path $r6Dir 'raid-bot.error.log'
    Assert-Same 'r6 error log written' (Test-Path -LiteralPath $r6Err) 'True'
    Assert-Same 'r6 error log mentions config' ((Get-Content -LiteralPath $r6Err -Raw) -match 'Could not read') 'True'

    'RaidView: all tests passed.'
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
