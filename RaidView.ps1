# Built-in Raid Rewards view and passive watcher for Multi Roblox Manager.
# Reuses RaidReader.cs and RaidWatch.cs directly (does NOT dot-source RaidCards.ps1 or RaidRewards.ps1,
# because RaidCards.ps1 defines New-Card which collides with MultiRoblox.ps1's own New-Card).

$script:RaidReady = $false
$script:RaidProblem = ''
try {
    if (-not ('RaidWatch' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'RaidReader.cs'), (Join-Path $PSScriptRoot 'RaidWatch.cs') -ReferencedAssemblies System.Drawing
    }
    $script:RaidReady = $true
} catch {
    $script:RaidReady = $false
    $script:RaidProblem = "$_"
}

$script:RaidRarities = 'Divine', 'Secret', 'Limited', 'Mythic', 'Legendary', 'Epic', 'Rare', 'Uncommon', 'Common'
$script:RaidSpans = [ordered]@{
    h = @{ Short = '1h';  Text = 'Last hour'; Hours = 1 }
    d = @{ Short = '24h'; Text = '24 hours';  Hours = 24 }
    w = @{ Short = '7d';  Text = '7 days';    Hours = 168 }
}
$script:RaidViewState = @{
    Span          = 'd'
    Account       = ''
    View          = 'summary'
    Page          = 1
    Loaded        = $false
    FileStamp     = ''
    ConfigStamp   = ''
    LinksSig      = ''
    StatusSig     = ''
    Reader        = ''
    LastRenderUtc      = [datetime]::MinValue
    LastUnreadAlertUtc = [datetime]::MinValue
    Dirty              = $true
    SnapshotTemp  = ''
    SnapshotDir   = ''
    AccountItems  = @()
    Controls           = $null
}
$script:RaidLinkCache = @{ Path = ''; Stamp = ''; Ready = $false }
$script:RaidIconCache = @{}

# ---- pure helpers (testable offline without UI)
function Get-RaidViewFolder {
    if ($script:RaidViewState.SnapshotDir) { return [string]$script:RaidViewState.SnapshotDir }
    if ($script:IsPreview) { return $PSScriptRoot }
    if ($script:ConfigPath) { return Split-Path -Parent $script:ConfigPath }
    return $PSScriptRoot
}

function Get-RaidRewardsFilePath {
    return Join-Path (Get-RaidViewFolder) 'raid-rewards.txt'
}

function Get-RaidViewSum([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA1]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
}

function Get-RaidBotMutexName([string]$folder) {
    if ($script:RaidReady) { return [RaidWatch]::BotWatchMutexName($folder) }
    $norm = [IO.Path]::GetFullPath($folder).TrimEnd('\', '/').ToLowerInvariant()
    $hash = (Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($norm))).Substring(0, 16)
    return "Local\MultiRoblox-RaidBotWatch-$hash"
}

function Get-RaidBotAwareMutexName([string]$folder) {
    if ($script:RaidReady) { return [RaidWatch]::BotAwareMutexName($folder) }
    $norm = [IO.Path]::GetFullPath($folder).TrimEnd('\', '/').ToLowerInvariant()
    $hash = (Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($norm))).Substring(0, 16)
    return "Local\MultiRoblox-RaidBotAware-$hash"
}

function Test-RaidMutexExists([string]$name) {
    $m = $null
    try {
        $m = [Threading.Mutex]::OpenExisting($name)
        return $true
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch [UnauthorizedAccessException] {
        return $true
    } catch {
        return $false
    } finally {
        if ($m) { $m.Dispose() }
    }
}

function Test-RaidBotActive([string]$folder = '') {
    $explicit = [bool]$folder
    if (-not $folder) { $folder = Get-RaidViewFolder }
    $legacy = if ($explicit) { [string[]]@() } else { [string[]]@((Get-RaidBotConfigPath)) }
    if ($script:RaidReady) {
        return [RaidWatch]::BotActive($folder, $legacy)
    }
    if (Test-RaidMutexExists (Get-RaidBotMutexName $folder)) { return $true }
    if (Test-RaidMutexExists (Get-RaidBotAwareMutexName $folder)) { return $false }
    if (Test-RaidMutexExists (Get-RaidBotLockMutexName (Join-Path $folder 'config.raidbot.json'))) { return $true }
    foreach ($cfg in $legacy) {
        if ($cfg -and (Test-RaidMutexExists (Get-RaidBotLockMutexName $cfg))) { return $true }
    }
    return $false
}

function Get-RaidBotConfigPath([string]$root = '') {
    if (-not $root) { $root = $PSScriptRoot }
    return Join-Path $root 'config.raidbot.json'
}

function Get-RaidBotLockMutexName([string]$configPath) {
    $hash = Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($configPath.ToLowerInvariant()))
    return "RaidBot-$hash"
}

# ---- Raid Link (RaidLink.ps1): sends this PC's raids to the Pixel Prices bot, in a window of its own
function Get-RaidLinkConfigPath {
    return Join-Path $PSScriptRoot 'raid-link\config.raidlink.json'
}

# RaidLink.ps1 holds a mutex with this name while it runs. The same name with -stop is the event that ends it.
function Get-RaidLinkMutexName([string]$configPath = '') {
    if (-not $configPath) { $configPath = Get-RaidLinkConfigPath }
    return "RaidLink-$(Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($configPath.ToLowerInvariant())))"
}

function Test-RaidLinkRunning([string]$configPath = '') {
    return Test-RaidMutexExists (Get-RaidLinkMutexName $configPath)
}

# True once this PC is linked to the bot
function Test-RaidLinkReady([string]$configPath = '') {
    if (-not $configPath) { $configPath = Get-RaidLinkConfigPath }
    $stamp = Get-RaidLogStamp $configPath
    if ($script:RaidLinkCache.Path -eq $configPath -and $script:RaidLinkCache.Stamp -eq $stamp) {
        return [bool]$script:RaidLinkCache.Ready
    }
    $ok = $false
    if ($stamp) {
        try {
            $j = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $ok = [bool]($j.Key -and $j.Linked -eq $true)
        } catch {
            return $false   # it is just being written
        }
    }
    $script:RaidLinkCache.Path = $configPath
    $script:RaidLinkCache.Stamp = $stamp
    $script:RaidLinkCache.Ready = $ok
    return $ok
}

function Format-RaidViewCount($number) {
    return ([long]$number).ToString('N0', [Globalization.CultureInfo]::InvariantCulture)
}

function Format-RaidViewGrade($item) {
    if ($item -and $item.Grade) { return "$($item.Grade) $($item.Quality)%" }
    return ''
}

function Sort-RaidViewItems($items) {
    return @($items | Sort-Object {
        $place = [array]::IndexOf($script:RaidRarities, [string]$_.Rarity)
        if ($place -lt 0) { -1 } else { $place }
    }, { -$_.Count }, Name)
}

function Get-RaidViewPicturePath([string]$folder, [string]$name, [string]$rarity, [bool]$preferDark = $false) {
    if (-not $folder -or -not $name -or -not $script:RaidReady) { return '' }
    $order = if ($preferDark) { @($true, $false) } else { @($false, $true) }
    $picDir = Join-Path $folder 'raid-pictures'
    foreach ($dark in $order) {
        $p = Join-Path $picDir ([RaidWatch]::PictureName($name, $rarity, $dark))
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return ''
}

function Get-RaidViewIcon([string]$path) {
    if (-not $path) { return $null }
    if ($script:RaidIconCache.ContainsKey($path)) { return $script:RaidIconCache[$path] }
    try {
        $bytes = [IO.File]::ReadAllBytes($path)
        $ms = New-Object IO.MemoryStream(, $bytes)
        try {
            $tmp = [Drawing.Image]::FromStream($ms)
            try {
                $bmp = New-Object Drawing.Bitmap($tmp)
                $script:RaidIconCache[$path] = $bmp
                return $bmp
            } finally { $tmp.Dispose() }
        } finally { $ms.Dispose() }
    } catch {
        return $null
    }
}

function Clear-RaidIconCache {
    foreach ($k in @($script:RaidIconCache.Keys)) {
        try { if ($script:RaidIconCache[$k]) { $script:RaidIconCache[$k].Dispose() } } catch { }
    }
    $script:RaidIconCache.Clear()
}

function Save-RaidViewUnreadPopup($drop, [string]$folder) {
    if (-not $drop -or -not $drop.Popup -or -not $folder) { return }
    $dir = Join-Path $folder 'raid-unread'
    [void](New-Item -ItemType Directory -Path $dir -Force)
    if (@(Get-ChildItem -LiteralPath $dir -Filter '*.png' -ErrorAction SilentlyContinue).Count -lt 30) {
        $name = "$($drop.Reward.At.ToString('yyyyMMdd-HHmmss'))-$($drop.Reward.Problem).png"
        [IO.File]::WriteAllBytes((Join-Path $dir $name), $drop.Popup)
    }
}

function Get-RaidViewAlertLevel {
    $lvl = if ($script:Cfg -and $script:Cfg.RaidAlerts) { "$($script:Cfg.RaidAlerts)" } else { 'best' }
    if ($lvl -in 'best', 'mythic', 'off') { return $lvl }
    return 'best'
}

function Get-RaidViewAlertLabel([string]$level = '') {
    if (-not $level) { $level = Get-RaidViewAlertLevel }
    return @{ best = 'Alerts: the best'; mythic = 'Alerts: all Mythics'; off = 'Alerts: off' }[$level]
}

function Step-RaidViewAlertLevel {
    $next = switch (Get-RaidViewAlertLevel) {
        'best'   { 'mythic' }
        'mythic' { 'off' }
        default  { 'best' }
    }
    if (-not $script:Cfg) { $script:Cfg = @{} }
    $script:Cfg.RaidAlerts = $next
    if (Get-Command Save-Config -ErrorAction SilentlyContinue) { Save-Config }
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Test-RaidViewRareDrop($reward, [string]$level = '') {
    if (-not $level) { $level = Get-RaidViewAlertLevel }
    if (-not $reward -or $level -eq 'off' -or $reward.Salvaged) { return $false }
    $place = [array]::IndexOf($script:RaidRarities, [string]$reward.Rarity)
    $mythic = [array]::IndexOf($script:RaidRarities, 'Mythic')
    return $place -ge 0 -and $place -lt ($mythic + [int]($level -eq 'mythic' -or $reward.Grade -like 'S*'))
}

function Format-RaidViewDropAlert($drop) {
    $reward = $drop.Reward
    $unread = $reward.Problem -in 'name', 'rarity'
    $grade = Format-RaidViewGrade $reward
    $lines = @(
        if ($unread) { "$($reward.Account) got something I could not read." }
        else {
            "$($reward.Account) got $($reward.Item) ($($reward.Rarity))$(if ($grade) { ", $grade" })"
            if ($reward.Stats) { $reward.Stats }
        }
        if ($reward.Boss) { "$($reward.Boss)$(if ($reward.Level) { ", $($reward.Level)" })" }
    )
    return ($lines -join "`n")
}

function Send-RaidViewDesktopAlert($drop, [bool]$isUnread = $false) {
    $reward = $drop.Reward
    $msg = Format-RaidViewDropAlert $drop
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
        $flat = ($msg -replace '\r?\n', " $([char]0x00B7) ")
        Write-Log "Raid ($($reward.Account)): $flat"
    }
    if ($script:notify -and -not $script:IsSnapshot -and $script:notify.Visible) {
        try {
            $title = if ($isUnread) { 'Raid drop (unreadable)' } else { "Rare drop $([char]0x00B7) $($reward.Account)" }
            $script:notify.ShowBalloonTip(6000, $title, $msg, [System.Windows.Forms.ToolTipIcon]::Info)
        } catch { }
    }
}

function Get-RaidUnreadPopupPath($drop, [string]$folder) {
    if (-not $drop -or -not $folder -or -not $drop.Problem) { return '' }
    $p = Join-Path (Join-Path $folder 'raid-unread') "$($drop.At.ToString('yyyyMMdd-HHmmss'))-$($drop.Problem).png"
    if (Test-Path -LiteralPath $p) { return $p }
    return ''
}

function Get-RaidViewSnapshot([datetime]$nowUtc, [string]$span = 'd', [string]$account = '') {
    if (-not $script:RaidSpans.Contains($span)) { $span = 'd' }
    $spanInfo = $script:RaidSpans[$span]
    $since = $nowUtc.AddHours(-$spanInfo.Hours)
    $names = @([RaidLog]::Accounts($nowUtc.AddDays(-7)))
    if ($account -and ($names -notcontains $account)) { $account = '' }

    $sum = [RaidLog]::Sum($since, $account)
    $kept = @([RaidLog]::Kept($since, $account))
    $allItems = @(Sort-RaidViewItems $sum.List)
    $keptItems = @($allItems | Where-Object { $_.Kept -gt 0 })
    $salvagedItems = @($allItems | Where-Object { ($_.Count - $_.Kept) -gt 0 })

    # Map each summary kept item (Item|Rarity) to its owning account(s)
    $ownersByKey = @{}
    foreach ($d in $kept) {
        $dName = if ($d.Problem -in 'name', 'rarity') { 'Could not read' } else { [string]$d.Item }
        $key = "$dName|$($d.Rarity)"
        if (-not $ownersByKey.ContainsKey($key)) { $ownersByKey[$key] = @{} }
        $acctName = if ($d.Account) { [string]$d.Account } else { 'Game without an account' }
        $ownersByKey[$key][$acctName] = [int]$ownersByKey[$key][$acctName] + 1
    }
    foreach ($item in $keptItems) {
        $key = "$($item.Name)|$($item.Rarity)"
        $ownerStr = ''
        if ($ownersByKey.ContainsKey($key)) {
            $map = $ownersByKey[$key]
            $acctList = @($map.Keys | Sort-Object)
            if ($acctList.Count -eq 1) {
                $ownerStr = $acctList[0]
            } else {
                $hasMulti = (@($acctList | Where-Object { $map[$_] -gt 1 }).Count -gt 0)
                if ($hasMulti) {
                    $ownerStr = (@($acctList | ForEach-Object { "$_ x$($map[$_])" }) -join ', ')
                } else {
                    $ownerStr = ($acctList -join ', ')
                }
            }
        }
        $item | Add-Member -NotePropertyName KeptAccounts -NotePropertyValue $ownerStr -Force
    }

    $allAccountSummaries = @(foreach ($one in $names) {
        $s = [RaidLog]::Sum($since, $one)
        if ($s.Raids -gt 0) { [pscustomobject]@{ Name = $one; Sum = $s } }
    })
    $accountSummaries = if (-not $account) { $allAccountSummaries } else { @() }

    $notes = New-Object Collections.ArrayList
    $words = [Globalization.CultureInfo]::InvariantCulture
    $first = [RaidLog]::FirstAt
    $startedText = ''
    if ($sum.Raids -gt 0 -and $first -gt $since.AddMinutes(5)) {
        $startedText = "Counting started $($first.ToLocalTime().ToString('MMM d, HH:mm', $words))"
    }
    if ($script:RaidReady -and [RaidWatch]::Watching) {
        if (-not [RaidWatch]::Open) {
            [void]$notes.Add([pscustomobject]@{ Text = 'No Roblox game is open right now.'; IsWarn = $true })
        }
        foreach ($t in @([RaidWatch]::Trouble())) {
            [void]$notes.Add([pscustomobject]@{ Text = "Can't see $t."; IsWarn = $true })
        }
    }

    return [pscustomobject]@{
        Span                = $span
        SpanText            = $spanInfo.Text
        Account             = $account
        Accounts            = $names
        Summary             = $sum
        KeptDrops           = $kept
        KeptItems           = $keptItems
        SalvagedItems       = $salvagedItems
        AccountSummaries    = $accountSummaries
        AllAccountSummaries = $allAccountSummaries
        StartedText         = $startedText
        Notes               = @($notes)
    }
}

# ---- watcher lifecycle and disk sync
function Get-RaidLogStamp([string]$path) {
    if (Test-Path -LiteralPath $path) {
        $f = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($f) { return "$($f.LastWriteTimeUtc.Ticks)/$($f.Length)" }
    }
    return ''
}

function Sync-RaidLogFromDisk([bool]$force = $false) {
    if (-not $script:RaidReady) { return $false }
    $file = Get-RaidRewardsFilePath
    $stamp = Get-RaidLogStamp $file
    if (-not $force) {
        if ([RaidWatch]::Watching) { return $false }
        if ($script:RaidViewState.Loaded -and $stamp -eq $script:RaidViewState.FileStamp) { return $false }
    }
    try {
        if ($force -or -not $script:RaidViewState.Loaded) {
            [RaidLog]::LoadReadOnly($file, [datetime]::UtcNow.AddDays(-[RaidLog]::Days))
            $script:RaidViewState.FileStamp = $stamp
            $script:RaidViewState.Loaded = $true
            $script:RaidViewState.Dirty = $true
            return $true
        }
        $changed = [RaidLog]::SyncNew($file, [datetime]::UtcNow.AddDays(-[RaidLog]::Days))
        $script:RaidViewState.FileStamp = $stamp
        $script:RaidViewState.Loaded = $true
        if ($changed) { $script:RaidViewState.Dirty = $true }
        return [bool]$changed
    } catch {
        return $false
    }
}

function Sync-RaidWatchLinks {
    if (-not $script:RaidReady) { return }
    if ($script:IsPreview -and $script:ConfigPath -and (Test-Path -LiteralPath $script:ConfigPath)) {
        $cfgStamp = Get-RaidLogStamp $script:ConfigPath
        if ($cfgStamp -ne $script:RaidViewState.ConfigStamp) {
            try {
                $cfgJson = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($cfgJson -and $cfgJson.ClientLinks -and (Get-Command Restore-ClientLinks -ErrorAction SilentlyContinue)) {
                    Restore-ClientLinks $cfgJson.ClientLinks @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
                }
                $script:RaidViewState.ConfigStamp = $cfgStamp
            } catch {
                # daily may be writing config.json right now; retry next tick
            }
        }
    }
    if (-not $script:Bindings) { return }
    $pairs = @(foreach ($name in @($script:Bindings.Keys | Sort-Object)) {
        $b = $script:Bindings[$name]
        if ($b -and $b.Key) { [pscustomobject]@{ Key = [string]$b.Key; Name = [string]$name } }
    })
    $sig = (@($pairs | ForEach-Object { "$($_.Key)=$($_.Name)" }) -join '|')
    if ($sig -eq $script:RaidViewState.LinksSig) { return }
    $script:RaidViewState.LinksSig = $sig
    $keys = [string[]]@($pairs | ForEach-Object { $_.Key })
    $names = [string[]]@($pairs | ForEach-Object { $_.Name })
    [RaidWatch]::Link($keys, $names)
}

# The other program that looks at the games now, or ''. It writes in the same list, so this tab shows what it sees.
function Get-RaidReaderName {
    if (-not (Test-RaidBotActive)) { return '' }
    if (Test-RaidLinkRunning) { return 'Raid Link' }
    # A Raid Link from another folder: it has only the first of the two locks of a Raid Bot
    $folder = Get-RaidViewFolder
    if ((Test-RaidMutexExists (Get-RaidBotMutexName $folder)) -and -not (Test-RaidMutexExists (Get-RaidBotAwareMutexName $folder))) { return 'Raid Link' }
    return 'Raid Bot'
}

function Get-RaidViewStatusInfo {
    if (-not $script:RaidReady) { return [pscustomobject]@{ Text = 'Reader unavailable'; IsWarn = $true; IsOn = $false } }
    if ($script:IsSnapshot) { return [pscustomobject]@{ Text = 'Watching 2 games'; IsWarn = $false; IsOn = $true } }
    $reader = Get-RaidReaderName
    if ($reader) { return [pscustomobject]@{ Text = "Watching via $reader"; IsWarn = $false; IsOn = $true } }
    if ([RaidWatch]::Watching) {
        $trouble = @([RaidWatch]::Trouble())
        $open = [RaidWatch]::Open
        if ($trouble.Count -gt 0) {
            return [pscustomobject]@{ Text = "Can't see $($trouble[0])"; IsWarn = $true; IsOn = $true }
        }
        $label = if ($open -eq 1) { 'Watching 1 game' } else { "Watching $open games" }
        return [pscustomobject]@{ Text = $label; IsWarn = $false; IsOn = ($open -gt 0) }
    }
    if ([RaidWatch]::Running) { return [pscustomobject]@{ Text = 'Waiting for watch lock'; IsWarn = $false; IsOn = $true } }
    return [pscustomobject]@{ Text = 'Tracking off'; IsWarn = $false; IsOn = $false }
}

function Sync-RaidViewWatchState {
    if (-not $script:RaidReady -or $script:IsSnapshot) { return }
    $want = [bool]($script:chkRaidWatch -and $script:chkRaidWatch.Checked)
    if ($want) {
        if (-not $script:RaidViewState.Loaded) { [void](Sync-RaidLogFromDisk $true) }
        Sync-RaidWatchLinks
        # It keeps running while Raid Link or a Raid Bot looks at the games: it makes way for them, and takes over when they close
        [void](Sync-RaidLogFromDisk $false)
        $reader = Get-RaidReaderName
        $started = -not [RaidWatch]::Running
        if ($started) {
            $legacy = [string[]]@((Get-RaidBotConfigPath))
            [RaidWatch]::Start((Get-RaidViewFolder), $false, $legacy)
        }
        if ($started -or $reader -ne $script:RaidViewState.Reader) {
            $script:RaidViewState.Reader = $reader
            $script:RaidViewState.Dirty = $true
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
                Write-Log $(if ($reader) { "Raid rewards: $reader watches the games. The manager takes over when it closes." } else { 'Raid rewards: watching open games.' })
            }
        }
    } else {
        if ([RaidWatch]::Running) {
            [RaidWatch]::Stop()
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log 'Raid rewards: stopped watching.' }
            $script:RaidViewState.Dirty = $true
        }
        [void](Sync-RaidLogFromDisk $false)
    }
}

function Stop-RaidViewWatch {
    if ($script:RaidReady -and [RaidWatch]::Running) {
        try { [RaidWatch]::Stop() } catch { }
    }
}

function Seed-RaidViewSnapshot {
    if (-not $script:RaidReady) { return }
    Cleanup-RaidViewSnapshot
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("RaidSnap-" + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $script:RaidViewState.SnapshotTemp = $tmp
    $script:RaidViewState.SnapshotDir = $tmp

    $file = Join-Path $tmp 'raid-rewards.txt'
    $now = [datetime]::UtcNow
    [RaidLog]::Load($file, $now.AddDays(-8))
    $dot = [string][char]0x00B7
    $samples = @(
        @{ Min = 98; Acct = 'Alt 1';        Boss = 'Arsenal Horror'; Level = 'Abyss'; Item = 'Steel Fang';              Rarity = 'Epic';      Salvaged = $true;  Salvage = 60;  Gems = 1980; Loot = '2 Large XP Scrolls'; Stats = ''; Grade = ''; Quality = -1 },
        @{ Min = 74; Acct = 'Main account'; Boss = 'Owl Empress';    Level = 'Abyss'; Item = 'Obsidian Crest';          Rarity = 'Mythic';    Salvaged = $false; Salvage = 0;   Gems = 2350; Loot = '6 Large XP Scrolls'; Stats = "+29% Skill DMG  $dot  +11% Cooldown"; Grade = 'A'; Quality = 84 },
        @{ Min = 52; Acct = 'Alt 1';        Boss = 'Siege Golem';    Level = 'Abyss'; Item = 'Crimson Core';            Rarity = 'Legendary'; Salvaged = $true;  Salvage = 150; Gems = 2100; Loot = '3 Large XP Scrolls'; Stats = ''; Grade = ''; Quality = -1 },
        @{ Min = 33; Acct = 'Main account'; Boss = 'Arsenal Horror'; Level = 'Abyss'; Item = 'Crimson Core';            Rarity = 'Legendary'; Salvaged = $true;  Salvage = 150; Gems = 2100; Loot = '4 Large XP Scrolls'; Stats = ''; Grade = ''; Quality = -1 },
        @{ Min = 19; Acct = 'Alt 1';        Boss = 'Siege Golem';    Level = 'Abyss'; Item = 'Frostbite Katana';        Rarity = 'Mythic';    Salvaged = $false; Salvage = 0;   Gems = 2150; Loot = '4 Large XP Scrolls'; Stats = "+36% DMG  $dot  +18% Attack Speed"; Grade = 'S'; Quality = 92 },
        @{ Min = 4;  Acct = 'Main account'; Boss = 'Siege Golem';    Level = 'Abyss'; Item = 'Mask of the Owl Empress'; Rarity = 'Secret';    Salvaged = $false; Salvage = 0;   Gems = 2400; Loot = '5 Large XP Scrolls'; Stats = "+48% DMG  $dot  +14% Crit Rate  $dot  +22% Boss DMG"; Grade = 'S'; Quality = 96 }
    )
    foreach ($s in $samples) {
        $r = New-Object RaidReward -Property @{
            At = $now.AddMinutes(-$s.Min); Account = $s.Acct; Boss = $s.Boss; Level = $s.Level; Seconds = 28
            Item = $s.Item; Rarity = $s.Rarity; Salvaged = $s.Salvaged; Salvage = $s.Salvage; Gems = $s.Gems
            Loot = $s.Loot; Stats = $s.Stats; Grade = $s.Grade; Quality = $s.Quality
        }
        [RaidLog]::Add($r)
    }
    $script:RaidViewState.Loaded = $true
    $script:RaidViewState.Dirty = $true
}

function Cleanup-RaidViewSnapshot {
    $dir = [string]$script:RaidViewState.SnapshotTemp
    $script:RaidViewState.SnapshotTemp = ''
    $script:RaidViewState.SnapshotDir = ''
    if ($dir -and (Test-Path -LiteralPath $dir)) {
        try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Initialize-RaidView {
    if ($script:IsSnapshot) {
        Seed-RaidViewSnapshot
        return
    }
    if (-not $script:RaidReady) { return }
    [void](Sync-RaidLogFromDisk $true)
    Sync-RaidViewWatchState
}

function Update-RaidViewTick {
    if (-not $script:RaidReady -or $script:IsSnapshot) { return }
    Sync-RaidViewWatchState
    if ([RaidWatch]::Running) {
        Sync-RaidWatchLinks
        while ($note = [RaidWatch]::NextNote()) {
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "Raid rewards: $note" }
        }
        while ($drop = [RaidWatch]::Next()) {
            $nowUtc = [datetime]::UtcNow
            $script:RaidViewState.Dirty = $true
            $script:RaidViewState.FileStamp = Get-RaidLogStamp (Get-RaidRewardsFilePath)
            if ($drop.Reward.Problem) {
                try { Save-RaidViewUnreadPopup $drop (Get-RaidViewFolder) } catch { }
            }
            if (Test-RaidViewRareDrop $drop.Reward) {
                Send-RaidViewDesktopAlert $drop $false
            } elseif ($drop.Reward.Problem -in 'name', 'rarity' -and (Get-RaidViewAlertLevel) -ne 'off' -and ($nowUtc - $script:RaidViewState.LastUnreadAlertUtc).TotalMinutes -ge 30) {
                $script:RaidViewState.LastUnreadAlertUtc = $nowUtc
                Send-RaidViewDesktopAlert $drop $true
            }
        }
    }
    if (Get-Command Update-MacroSubTabDots -ErrorAction SilentlyContinue) { Update-MacroSubTabDots }
    $st = Get-RaidViewStatusInfo
    $stSig = "$($st.Text)|$($st.IsWarn)|$($st.IsOn)"
    $statusChanged = ($stSig -ne $script:RaidViewState.StatusSig)
    if ($script:ActivePage -eq 'macro_apl' -and $script:AplSubTab -eq 'rewards') {
        $age = ([datetime]::UtcNow - $script:RaidViewState.LastRenderUtc).TotalSeconds
        if ($script:RaidViewState.Dirty -or $statusChanged -or $age -ge 30) {
            Update-RaidRewardsView $false
        }
    }
}

# ---- view controls & rendering
function Set-RaidViewMode([string]$mode) {
    if ($mode -notin 'summary', 'kept') { $mode = 'summary' }
    $script:RaidViewState.View = $mode
    $script:RaidViewState.Page = 1
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Set-RaidViewSpan([string]$span) {
    if (-not $script:RaidSpans.Contains($span)) { return }
    $script:RaidViewState.Span = $span
    $script:RaidViewState.Page = 1
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Set-RaidViewAccount([string]$account) {
    $script:RaidViewState.Account = $account
    $script:RaidViewState.Page = 1
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Layout-RaidRewardsPanel {
    $c = $script:RaidViewState.Controls
    if (-not $c -or $c.Root.IsDisposed) { return }

    # Merged Hero bar: right-aligned flat dropdowns & icon actions, left-aligned typographic stats
    $hb = $c.HeroBar
    $hw = $hb.ClientSize.Width
    $cy = 22
    $btnR = $c.BtnRefresh
    $btnA = $c.BtnAlerts
    $pickAc = $c.PickAcct
    $pickSp = $c.PickSpan
    $btnR.Location = New-Object System.Drawing.Point(($hw - $btnR.Width), $cy)
    $btnA.Location = New-Object System.Drawing.Point(($btnR.Left - $btnA.Width - 2), $cy)
    $pickAc.Location = New-Object System.Drawing.Point(($btnA.Left - $pickAc.Width - 6), $cy)
    $pickSp.Location = New-Object System.Drawing.Point(($pickAc.Left - $pickSp.Width - 4), $cy)
    $statsW = [math]::Max(180, $pickSp.Left - 20)
    $c.HeroStats.SetBounds(0, 10, $statsW, 52)

    # Two-column Native Ledger body
    $bp = $c.BodyPanel
    $bw = $bp.ClientSize.Width
    $bh = $bp.ClientSize.Height
    $gap = if ($bw -lt 740) { 22 } else { 34 }
    $leftW = [math]::Max(260, [int](($bw - $gap) * 0.63))
    $rightW = [math]::Max(190, $bw - $gap - $leftW)
    if ($leftW + $gap + $rightW -gt $bw) { $leftW = [math]::Max(200, $bw - $gap - $rightW) }
    $c.LeftCol.SetBounds(0, 0, $leftW, $bh)
    $c.RightCol.SetBounds(($leftW + $gap), 0, $rightW, $bh)

    # Left column scroll content width
    $lHost = $c.LeftScrollHost
    $lw = [math]::Max(200, $(if ($lHost) { $lHost.ClientSize.Width } else { $c.LeftScroll.ClientSize.Width }) - 12)
    $lInner = $c.LeftContent
    if ($lInner.Width -ne $lw) {
        $lInner.Width = $lw
        foreach ($ctrl in $lInner.Controls) {
            if ($ctrl.Tag -eq 'fullwidth') { $ctrl.Width = $lw }
        }
        if ($c.PageBar -and $c.PageBar.Parent -eq $lInner) { $c.PageBar.Width = $lw }
    }
    if ($lHost) { $lHost.Bar.Sync() }

    # Right column scroll content width
    $rHost = $c.RightScrollHost
    $rw = [math]::Max(150, $(if ($rHost) { $rHost.ClientSize.Width } else { $c.RightScroll.ClientSize.Width }) - 10)
    $rInner = $c.RightContent
    if ($rInner.Width -ne $rw) {
        $rInner.Width = $rw
        foreach ($ctrl in $rInner.Controls) {
            if ($ctrl.Tag -eq 'fullwidth') { $ctrl.Width = $rw }
        }
    }
    if ($rHost) { $rHost.Bar.Sync() }

    # Footer bar layout
    $fb = $c.FooterBar
    $fw = $fb.ClientSize.Width
    $lblSt = $c.LblStatus
    $lblStart = $c.LblStarted
    $startW = if ($lblStart.Text) { [math]::Min([int]($fw * 0.48), [Skin]::MeasureWidth([string]$lblStart.Text, $lblStart.Font) + 4) } else { 0 }
    if ($startW -gt 0) {
        $lblStart.SetBounds(($fw - $startW), 1, $startW, 30)
        $lblStart.Visible = $true
        $lblSt.SetBounds(0, 1, [math]::Max(80, $lblStart.Left - 12), 30)
    } else {
        $lblStart.Visible = $false
        $lblSt.SetBounds(0, 1, [math]::Max(80, $fw), 30)
    }
}

function Build-RaidRewardsPanel {
    $root = New-Object System.Windows.Forms.Panel
    $root.Dock = 'Fill'
    $root.BackColor = $script:C.Bg
    $root.Visible = $false

    # Hero fonts matching MultiRoblox.ps1 typography
    $heroValFont = if ($script:HasBundledInter -and $script:FontFamMap.ContainsKey('Inter Medium')) {
        New-Object System.Drawing.Font($script:FontFamMap['Inter Medium'], 22, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    } else {
        New-Object System.Drawing.Font('Segoe UI Semibold', 22, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    }
    $heroValSmFont = if ($script:HasBundledInter -and $script:FontFamMap.ContainsKey('Inter Medium')) {
        New-Object System.Drawing.Font($script:FontFamMap['Inter Medium'], 18, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    } else {
        New-Object System.Drawing.Font('Segoe UI Semibold', 18, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    }

    # 1. Merged Hero bar (borderless: stats on left, compact flat controls on right)
    $heroBar = New-Object System.Windows.Forms.Panel
    $heroBar.Dock = 'Top'
    $heroBar.Height = 72
    $heroBar.BackColor = $script:C.Bg

    $heroStats = New-Object RaidHeroStats
    $heroStats.Labels = [string[]]@('Raids won', 'Gems', 'Kept', 'Scrolls')
    $heroStats.Values = [string[]]@('0', '0', '0', [string][char]0x2014)
    $heroStats.LabelFont = $script:F.Reg12
    $heroStats.ValueFont = $heroValFont
    $heroStats.CompactValueFont = $heroValSmFont
    $heroBar.Controls.Add($heroStats)

    $spanKeys = @('h', 'd', 'w')
    $pickSpan = New-ChoiceButton @{
        Items = @('Last hour', 'Last 24h', 'Last 7d')
        Index = 1
        OnPick = { param($btn, $idx)
            $k = @('h', 'd', 'w')[$idx]
            if ($k) { Set-RaidViewSpan $k }
        }
    } $false
    $pickSpan.Height = 26
    Update-Choice $pickSpan
    $pickSpan.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })
    $heroBar.Controls.Add($pickSpan)

    $pickAcct = New-ChoiceButton @{
        Items = @('All accounts')
        Index = 0
        OnPick = { param($btn, $idx)
            $sel = if ($idx -le 0) { '' } else { [string]$script:RaidViewState.AccountItems[$idx] }
            Set-RaidViewAccount $sel
        }
    } $false
    $pickAcct.Height = 26
    Update-Choice $pickAcct
    $pickAcct.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })
    $heroBar.Controls.Add($pickAcct)

    $btnAlerts = New-GhostBtn '' 'bell'
    $btnAlerts.IconSize = 13
    $btnAlerts.TabStop = $false
    $btnAlerts.DotMode = 1
    $btnAlerts.FitWidth()
    $btnAlerts.Add_Click({ Step-RaidViewAlertLevel })
    $heroBar.Controls.Add($btnAlerts)

    $btnRefresh = New-GhostBtn '' 'refresh'
    $btnRefresh.IconSize = 13
    $btnRefresh.TabStop = $false
    $btnRefresh.FitWidth()
    $btnRefresh.Add_Click({
        if (-not $script:IsSnapshot -and $script:RaidReady -and -not [RaidWatch]::Watching) {
            [void](Sync-RaidLogFromDisk $true)
        }
        $script:RaidViewState.Dirty = $true
        Update-RaidRewardsView $true
    })
    if ($script:Tips) { $script:Tips.SetToolTip($btnRefresh, 'Refresh') }
    $heroBar.Controls.Add($btnRefresh)

    # 2. Two-column Native Ledger body (Kept / Kept log left, Accounts right)
    $bodyPanel = New-Object System.Windows.Forms.Panel
    $bodyPanel.Dock = 'Fill'
    $bodyPanel.BackColor = $script:C.Bg

    $leftCol = New-Object System.Windows.Forms.Panel
    $leftCol.BackColor = $script:C.Bg

    $leftHdr = New-Object RaidColHeader
    $leftHdr.Dock = 'Top'
    $leftHdr.Height = 28
    $leftHdr.SwitchMode = $true
    $leftHdr.ActiveTab = 0
    $leftHdr.LeftTitle = 'Kept'
    $leftHdr.SecondTitle = 'Kept log (0)'
    $leftHdr.RightText = 'Click a row for stats'
    $leftHdr.TitleFont = $script:F.Semi11
    $leftHdr.MetaFont = $script:F.Reg12
    $leftHdr.OnPickTab = [Action[int]]{ param($idx) Set-RaidViewMode $(if ($idx -eq 1) { 'kept' } else { 'summary' }) }

    $leftScroll = New-Object VerticalScrollPanel
    $leftScroll.BackColor = $script:C.Bg
    $leftContent = New-Object System.Windows.Forms.Panel
    $leftContent.Location = New-Object System.Drawing.Point(0, 0)
    $leftContent.Size = New-Object System.Drawing.Size(400, 100)
    $leftContent.BackColor = $script:C.Bg
    $leftScroll.Controls.Add($leftContent)
    $leftScrollHost = New-Object RaidScrollHost($leftScroll)

    $leftCol.Controls.Add($leftScrollHost)
    $leftCol.Controls.Add($leftHdr)

    $rightCol = New-Object System.Windows.Forms.Panel
    $rightCol.BackColor = $script:C.Bg

    $rightHdr = New-Object RaidColHeader
    $rightHdr.Dock = 'Top'
    $rightHdr.Height = 28
    $rightHdr.SwitchMode = $false
    $rightHdr.LeftTitle = 'Accounts'
    $rightHdr.RightText = 'Click to filter'
    $rightHdr.TitleFont = $script:F.Semi11
    $rightHdr.MetaFont = $script:F.Reg12
    $rightHdr.OnRightClick = [Action]{ Set-RaidViewAccount '' }

    $rightScroll = New-Object VerticalScrollPanel
    $rightScroll.BackColor = $script:C.Bg
    $rightContent = New-Object System.Windows.Forms.Panel
    $rightContent.Location = New-Object System.Drawing.Point(0, 0)
    $rightContent.Size = New-Object System.Drawing.Size(260, 100)
    $rightContent.BackColor = $script:C.Bg
    $rightScroll.Controls.Add($rightContent)
    $rightScrollHost = New-Object RaidScrollHost($rightScroll)

    $rightCol.Controls.Add($rightScrollHost)
    $rightCol.Controls.Add($rightHdr)

    $bodyPanel.Controls.Add($leftCol)
    $bodyPanel.Controls.Add($rightCol)

    # 3. Quiet footer bar
    $footerBar = New-Object BorderPanel
    $footerBar.Dock = 'Bottom'
    $footerBar.Height = 32
    $footerBar.BackColor = $script:C.Bg
    $footerBar.TopLine = RGB '#14161a'

    $lblStatus = New-Object CrispLabel
    $lblStatus.Font = $script:F.Reg12
    $lblStatus.ForeColor = $script:C.Muted
    $lblStatus.BackColor = $script:C.Bg
    $lblStatus.TextAlign = 'MiddleLeft'
    $lblStatus.AutoEllipsis = $true
    $lblStatus.Text = 'Tracking off'
    $footerBar.Controls.Add($lblStatus)

    $lblStarted = New-Object CrispLabel
    $lblStarted.Font = $script:F.Reg12
    $lblStarted.ForeColor = $script:C.Dim
    $lblStarted.BackColor = $script:C.Bg
    $lblStarted.TextAlign = 'MiddleRight'
    $lblStarted.AutoEllipsis = $true
    $lblStarted.Text = ''
    $footerBar.Controls.Add($lblStarted)

    # Dock order: Fill first, then Bottom, then Top
    $root.Controls.Add($bodyPanel)
    $root.Controls.Add($footerBar)
    $root.Controls.Add($heroBar)

    $script:RaidViewState.Controls = @{
        Root            = $root
        HeroBar         = $heroBar
        HeroStats       = $heroStats
        PickSpan        = $pickSpan
        PickAcct        = $pickAcct
        BtnAlerts       = $btnAlerts
        BtnRefresh      = $btnRefresh
        BodyPanel       = $bodyPanel
        LeftCol         = $leftCol
        LeftHdr         = $leftHdr
        LeftScrollHost  = $leftScrollHost
        LeftScroll      = $leftScroll
        LeftContent     = $leftContent
        RightCol        = $rightCol
        RightHdr        = $rightHdr
        RightScrollHost = $rightScrollHost
        RightScroll     = $rightScroll
        RightContent    = $rightContent
        FooterBar       = $footerBar
        LblStatus       = $lblStatus
        LblStarted      = $lblStarted
        PageBar         = $null
    }

    $root.Add_Resize({ Layout-RaidRewardsPanel })
    $bodyPanel.Add_Resize({ Layout-RaidRewardsPanel })
    $leftScroll.Add_Resize({ Layout-RaidRewardsPanel })
    $rightScroll.Add_Resize({ Layout-RaidRewardsPanel })
    Layout-RaidRewardsPanel
    return $root
}

function Add-RaidSectionHeader($parent, [string]$title, [int]$y, [int]$width, [string]$meta = '') {
    $hdr = New-Object RaidColHeader
    $hdr.SetBounds(0, $y, $width, 26)
    $hdr.SwitchMode = $false
    $hdr.LeftTitle = $title
    $hdr.RightText = $meta
    $hdr.TitleFont = $script:F.Semi11
    $hdr.MetaFont = $script:F.Reg12
    $hdr.Tag = 'fullwidth'
    $parent.Controls.Add($hdr)
    return ($y + 26)
}

function Add-RaidNoteLine($parent, [string]$text, [bool]$isWarn, [int]$y, [int]$width) {
    $lbl = New-Object CrispLabel
    $lbl.SetBounds(2, $y, ($width - 4), 22)
    $lbl.BackColor = $script:C.Bg
    $lbl.Font = $script:F.Med12
    $lbl.ForeColor = if ($isWarn) { $script:C.Amber } else { $script:C.Muted }
    $lbl.TextAlign = 'MiddleLeft'
    $lbl.AutoEllipsis = $true
    $lbl.UseMnemonic = $false
    $lbl.Text = $text
    $lbl.Tag = 'fullwidth'
    $parent.Controls.Add($lbl)
    return ($y + 24)
}

function Update-RaidRewardsView([bool]$force = $false) {
    $c = $script:RaidViewState.Controls
    if (-not $c -or $c.Root.IsDisposed) { return }

    if (-not $script:RaidReady) {
        $c.LblStatus.Text = 'Reader unavailable'
        $c.LblStatus.ForeColor = $script:C.Amber
        $inner = $c.LeftContent
        $inner.SuspendLayout()
        foreach ($old in @($inner.Controls)) { $old.Dispose() }
        $inner.Controls.Clear()
        $w = [math]::Max(200, $(if ($c.LeftScrollHost) { $c.LeftScrollHost.ClientSize.Width } else { $c.LeftScroll.ClientSize.Width }) - 12)
        [void](Add-RaidNoteLine $inner "Could not load the raid reader: $($script:RaidProblem)" $true 8 $w)
        $inner.Height = 40
        $inner.ResumeLayout()
        Layout-RaidRewardsPanel
        return
    }

    $nowUtc = [datetime]::UtcNow
    $snap = Get-RaidViewSnapshot $nowUtc $script:RaidViewState.Span $script:RaidViewState.Account
    $script:RaidViewState.Span = $snap.Span
    $script:RaidViewState.Account = $snap.Account

    # Span dropdown
    $spanIdx = [array]::IndexOf(@('h', 'd', 'w'), $snap.Span)
    if ($spanIdx -lt 0) { $spanIdx = 1 }
    $c.PickSpan.Tag.Index = $spanIdx
    Update-Choice $c.PickSpan

    # Account dropdown
    $acctLabels = @('All accounts') + @($snap.Accounts)
    $script:RaidViewState.AccountItems = $acctLabels
    $acctIdx = if (-not $snap.Account) { 0 } else { [array]::IndexOf($acctLabels, $snap.Account) }
    if ($acctIdx -lt 0) { $acctIdx = 0 }
    $c.PickAcct.Tag.Items = $acctLabels
    $c.PickAcct.Tag.Index = $acctIdx
    Update-Choice $c.PickAcct

    # Alerts icon button (bell + green dot when active, crossed bell when off)
    $alertLvl = Get-RaidViewAlertLevel
    $alertIconKey = if ($alertLvl -eq 'off') { 'bell-off' } else { 'bell' }
    $c.BtnAlerts.IconData = $script:Icons[$alertIconKey][0]
    $c.BtnAlerts.IconStroke = [single]$script:Icons[$alertIconKey][2]
    $c.BtnAlerts.DotMode = if ($alertLvl -eq 'off') { 0 } else { 1 }
    $c.BtnAlerts.FitWidth()
    $c.BtnAlerts.Invalidate()
    if ($script:Tips) { $script:Tips.SetToolTip($c.BtnAlerts, "$(Get-RaidViewAlertLabel $alertLvl)") }

    # Hero typographic stats (zero boxes, zero lines)
    $lootKeys = @($snap.Summary.Loot.Keys)
    $lootLabel = 'Loot'
    $lootVal = [string][char]0x2014
    if ($lootKeys.Count -eq 1) {
        $lk = $lootKeys[0]
        $lootLabel = if ($lk -match 'Scrolls$') { 'Scrolls' } elseif ($lk.Length -le 14) { $lk } else { 'Loot' }
        $lootVal = Format-RaidViewCount $snap.Summary.Loot[$lk]
    } elseif ($lootKeys.Count -gt 1) {
        [long]$totalLoot = 0
        foreach ($lk in $lootKeys) { $totalLoot += [long]$snap.Summary.Loot[$lk] }
        $lootLabel = 'Loot'
        $lootVal = Format-RaidViewCount $totalLoot
    }
    $c.HeroStats.Labels = [string[]]@('Raids won', 'Gems', 'Kept', $lootLabel)
    $c.HeroStats.Values = [string[]]@((Format-RaidViewCount $snap.Summary.Raids), (Format-RaidViewCount $snap.Summary.Gems), (Format-RaidViewCount $snap.Summary.Kept), $lootVal)
    $c.HeroStats.Invalidate()

    # Column headers
    $isKeptMode = ($script:RaidViewState.View -eq 'kept')
    $c.LeftHdr.ActiveTab = if ($isKeptMode) { 1 } else { 0 }
    $c.LeftHdr.SecondTitle = "Kept log ($($snap.KeptDrops.Count))"
    $c.LeftHdr.RightText = if ($isKeptMode) { 'Newest first' } else { 'Click a row for stats' }
    $c.LeftHdr.Invalidate()

    $c.RightHdr.RightText = if ($snap.Account) { 'Clear filter' } else { 'Click to filter' }
    $c.RightHdr.RightClickable = [bool]$snap.Account
    $c.RightHdr.Invalidate()

    # Footer bar
    $st = Get-RaidViewStatusInfo
    $dotChar = [string][char]0x00B7
    $updatedAt = $nowUtc.ToLocalTime().ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    $c.LblStatus.Text = "$($st.Text)  $dotChar  Updated $updatedAt"
    $c.LblStatus.ForeColor = if ($st.IsWarn) { $script:C.Amber } elseif ($st.IsOn) { $script:C.Green } else { $script:C.Muted }
    $c.LblStarted.Text = if ($snap.StartedText) { "$($snap.StartedText)  $dotChar  8-day retention" } else { '8-day retention' }
    $script:RaidViewState.StatusSig = "$($st.Text)|$($st.IsWarn)|$($st.IsOn)"

    # Rebuild LEFT column (Kept / Salvaged or Kept log)
    $lInner = $c.LeftContent
    $c.PageBar = $null
    $lInner.SuspendLayout()
    foreach ($old in @($lInner.Controls)) { $old.Dispose() }
    $lInner.Controls.Clear()

    $lw = [math]::Max(200, $(if ($c.LeftScrollHost) { $c.LeftScrollHost.ClientSize.Width } else { $c.LeftScroll.ClientSize.Width }) - 12)
    $lInner.Width = $lw
    $y = 4
    $folder = Get-RaidViewFolder
    $words = [Globalization.CultureInfo]::InvariantCulture
    $dash = [string][char]0x2014

    if (-not $script:IsSnapshot -and -not ($script:chkRaidWatch -and $script:chkRaidWatch.Checked) -and -not (Test-RaidBotActive)) {
        $y = Add-RaidNoteLine $lInner 'Tracking is off. Turn on Track raids above (keep games un-minimized).' $false $y $lw
        $y += 2
    }
    foreach ($n in $snap.Notes) {
        $y = Add-RaidNoteLine $lInner $n.Text ([bool]$n.IsWarn) $y $lw
    }

    if (-not $isKeptMode) {
        if ($snap.Summary.Raids -eq 0) {
            $empty = New-Object CrispLabel
            $empty.SetBounds(0, ($y + 28), $lw, 36)
            $empty.BackColor = $script:C.Bg; $empty.Font = $script:F.Reg12; $empty.ForeColor = $script:C.Dim
            $empty.TextAlign = 'MiddleCenter'; $empty.Text = "No raid rewards in the $($snap.SpanText.ToLowerInvariant()) yet."
            $empty.Tag = 'fullwidth'
            $lInner.Controls.Add($empty)
            $y += 72
        } else {
            if ($snap.KeptItems.Count -eq 0) {
                $y = Add-RaidNoteLine $lInner 'Nothing kept: everything was salvaged.' $false ($y + 4) $lw
            } else {
                for ($i = 0; $i -lt $snap.KeptItems.Count; $i++) {
                    $item = $snap.KeptItems[$i]
                    $pic = Get-RaidViewPicturePath $folder $item.Name $item.Rarity $false
                    $row = New-Object RaidItemRow
                    $row.SetBounds(0, $y, $lw, 48)
                    $row.ShowIcon = $true
                    $row.Clickable = $true
                    $row.IconSize = 32
                    $row.IconImage = Get-RaidViewIcon $pic
                    $row.PrimaryText = $item.Name
                    $row.Rarity = $item.Rarity
                    $row.SubText = [string]$item.KeptAccounts
                    $row.RightPrimary = "x$(Format-RaidViewCount $item.Kept)"
                    $row.RightPrimaryColor = $script:C.FgStrong
                    $gText = Format-RaidViewGrade $item
                    $row.RightSecondary = if ($gText) { "$(if ($item.Kept -gt 1) { 'best ' })$gText" } else { '' }
                    $row.PrimaryFont = $script:F.Med12
                    $row.SubFont = $script:F.Reg12
                    $row.RarityFont = $script:F.Semi11
                    $row.RightFont = $script:F.Med12
                    $row.ShowBottomBorder = ($i -lt ($snap.KeptItems.Count - 1))
                    $row.Tag = 'fullwidth'
                    $row.Add_Click({ Set-RaidViewMode 'kept' })
                    $lInner.Controls.Add($row)
                    $y += 48
                }
            }

            if ($lootKeys.Count -gt 1) {
                $y += 16
                $y = Add-RaidSectionHeader $lInner 'Loot' $y $lw
                for ($i = 0; $i -lt $lootKeys.Count; $i++) {
                    $lk = $lootKeys[$i]
                    $row = New-Object RaidItemRow
                    $row.SetBounds(0, $y, $lw, 32)
                    $row.ShowIcon = $false
                    $row.PrimaryText = $lk
                    $row.RightPrimary = Format-RaidViewCount $snap.Summary.Loot[$lk]
                    $row.RightPrimaryColor = $script:C.FgStrong
                    $row.PrimaryFont = $script:F.Reg12
                    $row.RightFont = $script:F.Med12
                    $row.ShowBottomBorder = ($i -lt ($lootKeys.Count - 1))
                    $row.Tag = 'fullwidth'
                    $lInner.Controls.Add($row)
                    $y += 32
                }
            }

            if ($snap.SalvagedItems.Count -gt 0) {
                [long]$salvGems = 0
                foreach ($si in $snap.SalvagedItems) { $salvGems += [long]$si.Salvage }
                $y += 18
                $y = Add-RaidSectionHeader $lInner 'Salvaged' $y $lw "+$(Format-RaidViewCount $salvGems) gems"
                for ($i = 0; $i -lt $snap.SalvagedItems.Count; $i++) {
                    $item = $snap.SalvagedItems[$i]
                    $sCount = $item.Count - $item.Kept
                    $pic = Get-RaidViewPicturePath $folder $item.Name $item.Rarity $false
                    $row = New-Object RaidItemRow
                    $row.SetBounds(0, $y, $lw, 48)
                    $row.ShowIcon = $true
                    $row.IconSize = 32
                    $row.IconImage = Get-RaidViewIcon $pic
                    $row.PrimaryText = $item.Name
                    $row.Rarity = $item.Rarity
                    $row.SubText = ''
                    $row.RightPrimary = "x$(Format-RaidViewCount $sCount)"
                    $row.RightPrimaryColor = $script:C.FgStrong
                    $row.RightSecondary = "$(Format-RaidViewCount $item.Salvage) gems"
                    $row.PrimaryFont = $script:F.Med12
                    $row.SubFont = $script:F.Reg12
                    $row.RarityFont = $script:F.Semi11
                    $row.RightFont = $script:F.Med12
                    $row.ShowBottomBorder = ($i -lt ($snap.SalvagedItems.Count - 1))
                    $row.Tag = 'fullwidth'
                    $lInner.Controls.Add($row)
                    $y += 48
                }
            }
        }
    } else {
        # Kept log view (paginated, 50 per page)
        $drops = $snap.KeptDrops
        if ($drops.Count -eq 0) {
            $empty = New-Object CrispLabel
            $empty.SetBounds(0, ($y + 28), $lw, 36)
            $empty.BackColor = $script:C.Bg; $empty.Font = $script:F.Reg12; $empty.ForeColor = $script:C.Dim
            $empty.TextAlign = 'MiddleCenter'; $empty.Text = "No kept items in the $($snap.SpanText.ToLowerInvariant())."
            $empty.Tag = 'fullwidth'
            $lInner.Controls.Add($empty)
            $y += 72
        } else {
            $perPage = 50
            $pages = [int][math]::Ceiling($drops.Count / $perPage)
            if ($script:RaidViewState.Page -gt $pages) { $script:RaidViewState.Page = $pages }
            if ($script:RaidViewState.Page -lt 1) { $script:RaidViewState.Page = 1 }
            $page = $script:RaidViewState.Page
            $slice = @($drops | Select-Object -Skip (($page - 1) * $perPage) -First $perPage)

            $localToday = $nowUtc.ToLocalTime().Date
            for ($i = 0; $i -lt $slice.Count; $i++) {
                $drop = $slice[$i]
                $local = $drop.At.ToLocalTime()
                $timeStr = $local.ToString($(if ($local.Date -eq $localToday) { 'HH:mm' } else { 'MMM d, HH:mm' }), $words)
                $what = if ($drop.Item) { $drop.Item } else { 'Could not read' }
                $metaParts = @()
                if ($drop.Account) { $metaParts += $drop.Account }
                if ($drop.Boss) {
                    $bText = if ($drop.Level) { "$($drop.Boss), $($drop.Level)" } else { $drop.Boss }
                    $metaParts += $bText
                }
                $pic = Get-RaidViewPicturePath $folder $drop.Item $drop.Rarity $false
                $unreadPng = if ($drop.Problem -in 'name', 'rarity') { Get-RaidUnreadPopupPath $drop $folder } else { '' }
                $hasStats = [bool]$drop.Stats
                $rowH = if ($hasStats) { 66 } else { 48 }

                $row = New-Object RaidItemRow
                $row.SetBounds(0, $y, $lw, $rowH)
                $row.ShowIcon = $true
                $row.IconSize = 36
                $row.IconImage = Get-RaidViewIcon $pic
                $row.PrimaryText = $what
                $row.Rarity = $drop.Rarity
                $row.SubText = ($metaParts -join " $dotChar ")
                $row.StatsText = if ($hasStats) { $drop.Stats } else { '' }
                $gText = Format-RaidViewGrade $drop
                $row.RightPrimary = if ($gText) { $gText } else { $dash }
                $row.RightPrimaryColor = if ($gText) { $script:C.FgStrong } else { $script:C.Muted }
                $row.RightSecondary = $timeStr
                $row.PrimaryFont = $script:F.Med12
                $row.SubFont = $script:F.Reg12
                $row.RarityFont = $script:F.Semi11
                $row.RightFont = $script:F.Med12
                $row.ShowBottomBorder = ($i -lt ($slice.Count - 1))
                $row.Tag = 'fullwidth'
                if ($unreadPng) {
                    $row.Clickable = $true
                    $row.Name = $unreadPng
                    if ($script:Tips) { $script:Tips.SetToolTip($row, 'Open popup screenshot') }
                    $row.Add_Click({ param($s, $e) if ($s.Name -and (Test-Path -LiteralPath $s.Name)) { Start-Process -FilePath $s.Name } })
                }
                $lInner.Controls.Add($row)
                $y += $rowH
            }

            if ($pages -gt 1) {
                $y += 10
                $pBar = New-Object System.Windows.Forms.Panel
                $pBar.SetBounds(0, $y, $lw, 30)
                $pBar.BackColor = $script:C.Bg
                $pBar.Tag = 'fullwidth'

                $bPrev = New-Object RaidChipButton
                $bPrev.Text = 'Prev'; $bPrev.Font = $script:F.Med12; $bPrev.Enabled = ($page -gt 1)
                $bPrev.FitWidth(12); $bPrev.Location = New-Object System.Drawing.Point(0, 2)
                $bPrev.Add_Click({ $script:RaidViewState.Page--; Update-RaidRewardsView $true })

                $lPage = New-Object CrispLabel
                $lPage.Font = $script:F.Reg12; $lPage.ForeColor = $script:C.Muted; $lPage.BackColor = $script:C.Bg
                $lPage.Text = "Page $page / $pages"; $lPage.TextAlign = 'MiddleLeft'
                $lPage.SetBounds(($bPrev.Right + 12), 2, 120, 26)

                $bNext = New-Object RaidChipButton
                $bNext.Text = 'Next'; $bNext.Font = $script:F.Med12; $bNext.Enabled = ($page -lt $pages)
                $bNext.FitWidth(12); $bNext.Location = New-Object System.Drawing.Point(($lPage.Right + 4), 2)
                $bNext.Add_Click({ $script:RaidViewState.Page++; Update-RaidRewardsView $true })

                $pBar.Controls.AddRange(@($bPrev, $lPage, $bNext))
                $lInner.Controls.Add($pBar)
                $c.PageBar = $pBar
                $y += 34
            }
        }
    }

    $lInner.Height = [math]::Max(60, $y + 12)
    $lInner.ResumeLayout()

    # Rebuild RIGHT column (Accounts, always populated for 1-click switching)
    $rInner = $c.RightContent
    $rInner.SuspendLayout()
    foreach ($old in @($rInner.Controls)) { $old.Dispose() }
    $rInner.Controls.Clear()

    $rw = [math]::Max(150, $(if ($c.RightScrollHost) { $c.RightScrollHost.ClientSize.Width } else { $c.RightScroll.ClientSize.Width }) - 10)
    $rInner.Width = $rw
    $ry = 4
    $accts = @($snap.AllAccountSummaries)
    if ($accts.Count -eq 0) {
        [void](Add-RaidNoteLine $rInner 'No accounts yet.' $false ($ry + 8) $rw)
        $ry += 36
    } else {
        for ($i = 0; $i -lt $accts.Count; $i++) {
            $acc = $accts[$i]
            $raidWord = if ($acc.Sum.Raids -eq 1) { 'raid' } else { 'raids' }
            $row = New-Object RaidAccountRow
            $row.SetBounds(0, $ry, $rw, 48)
            $row.AccountName = $acc.Name
            $row.SubText = "$(Format-RaidViewCount $acc.Sum.Raids) $raidWord  $dotChar  $(Format-RaidViewCount $acc.Sum.Kept) kept"
            $row.RightText = "$(Format-RaidViewCount $acc.Sum.Gems) gems"
            $row.IsSelected = ($acc.Name -eq $snap.Account)
            $row.ShowBottomBorder = ($i -lt ($accts.Count - 1))
            $row.NameFont = $script:F.Med12
            $row.SubFont = $script:F.Reg12
            $row.RightFont = $script:F.Reg12
            $row.Tag = 'fullwidth'
            $row.Add_Click({
                param($s, $e)
                $clicked = [string]$s.AccountName
                Set-RaidViewAccount $(if ($script:RaidViewState.Account -eq $clicked) { '' } else { $clicked })
            })
            $rInner.Controls.Add($row)
            $ry += 48
        }
    }
    $rInner.Height = [math]::Max(60, $ry + 12)
    $rInner.ResumeLayout()

    $script:RaidViewState.Dirty = $false
    $script:RaidViewState.LastRenderUtc = $nowUtc
    Layout-RaidRewardsPanel
    if ($c.LeftScrollHost) { $c.LeftScrollHost.Bar.Sync() }
    if ($c.RightScrollHost) { $c.RightScrollHost.Bar.Sync() }
}
