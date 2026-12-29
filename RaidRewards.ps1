# What the raids gave, for the admin of the bot only. RaidBot.ps1 loads this file. RaidWatch.cs looks at the open games and saves
# every drop in raid-rewards.txt; this shows them in Telegram and sends a message for a rare one.
try {
    if (!('RaidWatch' -as [type])) { Add-Type -Path "$PSScriptRoot\RaidReader.cs", "$PSScriptRoot\RaidWatch.cs" -ReferencedAssemblies System.Drawing }
    $script:RaidReady = $true
} catch { $script:RaidReady = $false; $script:RaidProblem = "$_" }

$script:RaidAlerts = 'best'   # which kept items are worth a message: best (rarer than Mythic, or a Mythic of grade S), mythic (every Mythic too) or off
$script:RaidUnread = [datetime]::MinValue   # when the last message about an unreadable drop went out
$script:RaidButton = @{ text = 'Raid rewards'; callback_data = 'raid' }
$script:RaidSpans = [ordered]@{ h = @{ Text = 'Last hour'; Hours = 1 }; d = @{ Text = '24 hours'; Hours = 24 }; w = @{ Text = '7 days'; Hours = 168 } }

function Get-ManagerConfigPath {
    $base = Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))
    $link = Join-Path $base 'config.path.json'
    if (Test-Path -LiteralPath $link) {
        try {
            $lp = "$((Get-Content -LiteralPath $link -Raw -Encoding UTF8 | ConvertFrom-Json).Path)".Trim()
            if ($lp) {
                $target = [IO.Path]::GetFullPath($(if ([IO.Path]::IsPathRooted($lp)) { $lp } else { Join-Path $base $lp }))
                if (Test-Path -LiteralPath (Split-Path -Parent $target)) { return $target }
            }
        } catch { }
    }
    return Join-Path $base 'config.json'
}
function Get-RaidFolder { return Split-Path -Parent (Get-ManagerConfigPath) }
function Format-AccountButton([string]$accountName) {
    if ($accountName -eq 'Game without an account') { return 'Unlinked' }
    return $accountName
}
function Get-AccountKey([string]$name) { return (Get-Sum ([Text.Encoding]::UTF8.GetBytes($name))).Substring(0, 8) }
function Format-Count($number) { return ([long]$number).ToString('N0', [Globalization.CultureInfo]::InvariantCulture) }
function Format-Many($number, [string]$one) { return "$(Format-Count $number) $one$(if ($number -ne 1) { 's' })" }

# Starts looking at the games. The manager's settings say which game belongs to which account.
function Start-RaidWatch {
    if (!$script:RaidReady) { Write-BotLog "Raid rewards do not work: $($script:RaidProblem)"; return }
    try {
        [RaidLog]::LoadReadOnly((Join-Path (Get-RaidFolder) 'raid-rewards.txt'), [datetime]::UtcNow.AddDays(-[RaidLog]::Days))
        Update-RaidLinks
        [RaidWatch]::Start((Get-RaidFolder), $true)
        Write-BotLog 'Watching the open games for raid rewards.'
    } catch { Write-BotLog "Could not start watching for raid rewards: $_" }
}
function Update-RaidLinks {
    $path = Get-ManagerConfigPath
    if (!(Test-FileChanged $path) -or !(Test-Path -LiteralPath $path)) { return }
    try {
        $links = @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json).ClientLinks.PSObject.Properties | Where-Object { $_.Value })
        [RaidWatch]::Link([string[]]@($links | ForEach-Object { [string]$_.Value }), [string[]]@($links | ForEach-Object { [string]$_.Name }))
    } catch { $script:HistorySeen.Remove($path) }   # the manager is just writing it
}

function Save-RaidAlerts([string]$level) {
    $script:RaidAlerts = $level
    try {
        $saved = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $saved | Add-Member -NotePropertyName RaidAlerts -NotePropertyValue $level -Force
        $new = $ConfigPath -replace '\.json$', '.new.json'   # git ignores this name too: it holds the token
        [IO.File]::WriteAllText($new, (ConvertTo-Json $saved), (New-Object Text.UTF8Encoding $false))
        Move-Item -LiteralPath $new -Destination $ConfigPath -Force
    } catch { Write-BotLog "Could not save the setting for raid messages: $_" }
}

# ---- the cards
function Format-Grade($item) { if ($item.Grade) { return "$($item.Grade) $($item.Quality)%" } else { return '' } }
function Get-RaidPicture($item) {
    foreach ($dark in $false, $true) {
        $path = Join-Path (Join-Path (Get-RaidFolder) 'raid-pictures') ([RaidWatch]::PictureName($item.Name, $item.Rarity, $dark))
        if (Test-Path -LiteralPath $path) { return $path }
    }
    return ''
}
# One item: its picture, name and rarity on the left, up to two short texts on the right.
function Add-RaidRow($g, [float]$y, $row, [float]$end) {
    Add-CardLine $g $y 'RowLine' $script:CardEdge ($end - $script:CardEdge)
    Add-CardPicture $g $row.Picture $row.Rarity $script:CardEdge ($y + 7) 36 6
    $used = Add-CardText $g $row.Right 'Row' 'Strong' $end ($y + 16.5) 180 -Right
    [void](Add-CardText $g $row.Name 'Row' 'Text' 66 ($y + 16.5) ($end - 66 - $used - 12))
    if ($row.Rarity) { Add-CardRarity $g $row.Rarity 66 ($y + 34.5) }
    if ($row.Under) { [void](Add-CardText $g $row.Under 'Small' 'Label' $end ($y + 34.5) 220 -Right) }
    if ($row.Stats) { [void](Add-CardText $g $row.Stats $(if ($row.Stats.Length -gt 56) { 'Sign' } else { 'Small' }) 'Muted' 66 ($y + 52) ($end - 66)) }
}
# $parts, from top to bottom: { Head }, { Label, Value }, { Row } or { Line, Color }
function New-RaidCard([string]$title, [string]$when, $parts) {
    $high = $(if ($parts.Count -and $parts[0].Row) { 55 } else { 60 })   # the line under the header is also the first row's
    foreach ($part in $parts) { $part.Y = $high; $high += $(if ($part.Head) { 34 } elseif ($part.Row) { if ($part.Row.Stats) { 68 } else { 50 } } elseif ($part.Label) { 34 } else { 28 }) }
    $across = 420; $end = $across - $script:CardEdge
    return , (New-Card ($high + 10) {
        param($g)
        Add-CardHeader $g $title $when $false $end
        foreach ($part in $parts) {
            if ($part.Head) { [void](Add-CardText $g $part.Head 'Label' 'Label' $script:CardEdge ($part.Y + 21)) }
            elseif ($part.Row) { Add-RaidRow $g $part.Y $part.Row $end }
            elseif ($part.Label) { Add-CardPair $g ($part.Y + 17) $part.Label 'Row' 'Muted' $part.Value 'Row' 'Strong' $end }
            else { [void](Add-CardText $g $part.Line 'Small' $(if ($part.Color) { $part.Color } else { 'Label' }) $script:CardEdge ($part.Y + 14) ($end - $script:CardEdge)) }
        }
    } $across)
}

# ---- the answers
function Sort-RaidItems($items) {
    return @($items | Sort-Object { $place = [array]::IndexOf($script:Rarities, [string]$_.Rarity); if ($place -lt 0) { -1 } else { $place } }, { - $_.Count }, Name)
}

# $span is h, d or w. $account is the key of one account, or 0 for all. $page 0 is the summary, and from 1 on the kept items one by one.
function Get-RaidReply([datetime]$nowUtc, [string]$span = 'd', [string]$account = '0', [int]$page = 0, [bool]$pickAccount = $false, [bool]$buttonsOnly = $false) {
    $back = @($script:AllButton)
    if (!$script:RaidReady) { return New-Reply "I can't read the raid rewards: $($script:RaidProblem)" @(, $back) }
    if (!$script:RaidSpans[$span]) { $span = 'd' }
    $since = $nowUtc.AddHours(-$script:RaidSpans[$span].Hours); $names = @([RaidLog]::Accounts($nowUtc.AddDays(-7)))
    $name = "$($names | Where-Object { (Get-AccountKey $_) -eq $account } | Select-Object -First 1)"; if (!$name) { $account = '0' }
    $sum = [RaidLog]::Sum($since, $name); $kept = @([RaidLog]::Kept($since, $name)); $words = [Globalization.CultureInfo]::InvariantCulture
    $pages = [int][Math]::Ceiling($kept.Count / 8); $page = [Math]::Min($page, $pages)
    $title = if ($name) { $name } elseif ($page) { 'Kept items' } else { 'Raid rewards' }
    $when = "$($script:RaidSpans[$span].Text), until $($nowUtc.ToLocalTime().ToString('HH:mm', $words))"

    $parts = New-Object Collections.ArrayList; $text = New-Object Collections.ArrayList
    [void]$text.Add("$title ($when)")
    if ($page) {
        foreach ($drop in @($kept | Select-Object -Skip (8 * ($page - 1)) -First 8)) {
            $local = $drop.At.ToLocalTime(); $time = $local.ToString($(if ($local.Date -eq $nowUtc.ToLocalTime().Date) { 'HH:mm' } else { 'MMM d, HH:mm' }), $words)
            $what = if ($drop.Item) { $drop.Item } else { 'Could not read' }
            [void]$parts.Add(@{ Row = @{ Name = $what; Rarity = $drop.Rarity; Picture = (Get-RaidPicture @{ Name = $drop.Item; Rarity = $drop.Rarity }); Right = $(if ($drop.Grade) { Format-Grade $drop } else { $time }); Under = (@($(if (!$name) { $drop.Account }), $drop.Boss, $(if ($drop.Grade) { $time })) | Where-Object { $_ }) -join ', '; Stats = $(if ($drop.Stats) { $drop.Stats } else { ' ' }) } })
            [void]$text.Add("$time  $($drop.Account): $what$(if ($drop.Rarity) { " ($($drop.Rarity))" })$(if ($drop.Grade) { ", $(Format-Grade $drop)" })$(if ($drop.Stats) { ", $($drop.Stats)" })")
        }
    } else {
        foreach ($fact in @(@{ Label = 'Raids won'; Value = Format-Count $sum.Raids }, @{ Label = 'Gems'; Value = Format-Count $sum.Gems }) + @($sum.Loot.Keys | ForEach-Object { @{ Label = $_; Value = Format-Count $sum.Loot[$_] } })) {
            [void]$parts.Add($fact); [void]$text.Add("$($fact.Label): $($fact.Value)")
        }
        $items = @(Sort-RaidItems $sum.List)
        foreach ($group in @{ Head = 'Kept'; Most = 10 }, @{ Head = 'Salvaged'; Most = 10 }) {
            $isKept = $group.Head -eq 'Kept'
            $rows = @($items | Where-Object { $(if ($isKept) { $_.Kept } else { $_.Count - $_.Kept }) -gt 0 })
            if (!$rows.Count) { if ($isKept -and $sum.Raids) { [void]$parts.Add(@{ Head = 'Kept' }); [void]$parts.Add(@{ Line = 'Nothing: everything was salvaged' }); [void]$text.Add("`nKept: nothing") }; continue }
            [void]$parts.Add(@{ Head = $group.Head }); [void]$text.Add("`n$($group.Head):")
            foreach ($item in @($rows | Select-Object -First $group.Most)) {
                $count = if ($isKept) { $item.Kept } else { $item.Count - $item.Kept }
                [void]$parts.Add(@{ Row = @{ Name = $item.Name; Rarity = $item.Rarity; Picture = (Get-RaidPicture $item); Right = "x$(Format-Count $count)"; Under = $(if (!$isKept) { "$(Format-Count $item.Salvage) gems" } elseif ($item.Grade) { "$(if ($count -gt 1) { 'best: ' })$(Format-Grade $item)" }) } })
                [void]$text.Add("$($item.Name)$(if ($item.Rarity) { " ($($item.Rarity))" }): x$(Format-Count $count)$(if ($isKept -and $item.Grade) { " ($(if ($count -gt 1) { 'best: ' })$(Format-Grade $item))" })")
            }
            if ($rows.Count -gt $group.Most) { [void]$parts.Add(@{ Line = "and $($rows.Count - $group.Most) more" }) }
        }
        $each = @(if (!$name) { foreach ($one in $names) { $its = [RaidLog]::Sum($since, $one); if ($its.Raids) { @{ Name = $one; Sum = $its } } } })
        if ($each.Count -gt 1) {
            [void]$parts.Add(@{ Head = 'Accounts' }); [void]$text.Add("`nAccounts:")
            foreach ($one in $each) {
                $value = "$(Format-Many $one.Sum.Raids 'raid'), $(Format-Count $one.Sum.Gems) gems, $(Format-Count $one.Sum.Kept) kept"
                [void]$parts.Add(@{ Label = $one.Name; Value = $value }); [void]$text.Add("$($one.Name): $value")
            }
        }
    }
    # What is missing in these numbers
    $notes = @(if (!$sum.Raids) { 'No raid rewards in this time yet.' }
        $first = [RaidLog]::Sum([datetime]::MinValue, '').First
        if ($sum.Raids -and $first -gt $since.AddMinutes(5)) { "I started counting on $($first.ToLocalTime().ToString('MMM d, HH:mm', $words))." }
        if ([RaidWatch]::Running) { if (![RaidWatch]::Open) { 'No game is open on the PC right now.' }; foreach ($one in [RaidWatch]::Trouble()) { "I can't see $one." } })
    foreach ($note in $notes) { [void]$parts.Add(@{ Line = $note; Color = $(if ($note -match "can't see|No game") { 'Amber' } else { 'Label' }) }); [void]$text.Add($note) }

    $dot = "$([char]0x2022) "; $mark = { param([bool]$on, [string]$label) if ($on) { "$dot$label" } else { $label } }
    $buttons = New-Object Collections.ArrayList
    if ($pickAccount -and $names.Count -gt 1) {
        [void]$buttons.Add(@(@{ text = (& $mark ($account -eq '0') 'All accounts'); callback_data = "raid:$($span):0:$([Math]::Min(1, $page))" }))
        $acctButtons = @($names | ForEach-Object { $key = Get-AccountKey $_; @{ text = (& $mark ($key -eq $account) (Format-AccountButton $_)); callback_data = "raid:$($span):$($key):$([Math]::Min(1, $page))" } })
        for ($i = 0; $i -lt $acctButtons.Count; $i += 2) { [void]$buttons.Add(@($acctButtons | Select-Object -Skip $i -First 2)) }
        [void]$buttons.Add(@(@{ text = "$([char]0x2039) Back"; callback_data = "raid:$($span):$($account):$($page)" }))
    } else {
        if ($pages -gt 1 -and $page) { [void]$buttons.Add((Get-PageButtons "raid:$($span):$account" $page $pages)) }
        [void]$buttons.Add(@($script:RaidSpans.Keys | ForEach-Object { @{ text = (& $mark ($_ -eq $span) $script:RaidSpans[$_].Text); callback_data = "raid:$($_):$($account):$([Math]::Min(1, $page))" } }))
        $viewBtn = if ($page) { @{ text = "$([char]0x2039) Summary"; callback_data = "raid:$($span):$($account):0" } } else { @{ text = "Kept items ($($kept.Count))"; callback_data = "raid:$($span):$($account):1" } }
        if ($names.Count -gt 1) {
            $acctText = if ($name) { "Account: $(Format-AccountButton $name) $([char]0x25BE)" } else { "Account: All ($($names.Count)) $([char]0x25BE)" }
            [void]$buttons.Add(@($viewBtn, @{ text = $acctText; callback_data = "raid:$($span):$($account):$($page):acc" }))
        } else {
            [void]$buttons.Add(@($viewBtn))
        }
        $level = @{ best = 'Alerts: Best'; mythic = 'Alerts: Mythic+'; off = 'Alerts: Off' }[$script:RaidAlerts]
        [void]$buttons.Add(@(@{ text = $level; callback_data = "raid:$($span):$($account):$($page):next" }, @{ text = 'Refresh'; callback_data = "raid:$($span):$($account):$($page)" }))
    }
    $all = $text -join "`n"; if ($all.Length -gt 3900) { $all = $all.Substring(0, 3900) + '...' }
    if ($buttonsOnly) { return New-Reply $all $buttons $null '' $true }
    $picture = try { New-RaidCard $title $when $parts } catch { Write-BotLog "Could not draw a card: $_" }
    return New-Reply $all $buttons $picture
}

# A tapped button: raid, or raid:<span>:<account>:<page>, with :next (cycle alerts) or :acc (pick account) behind it.
function Get-RaidTap([string]$data, [datetime]$nowUtc) {
    if ($data -notmatch '^raid(?::([hdw]):(0|[0-9A-F]{8}):([0-9]{1,3})(?::(next|acc))?)?$') { return $null }
    $span = "$($Matches[1])"; $account = "$($Matches[2])"; $page = [int]$Matches[3]; $action = "$($Matches[4])"
    if ($action -eq 'next') { Save-RaidAlerts $(switch ($script:RaidAlerts) { 'best' { 'mythic' } 'mythic' { 'off' } default { 'best' } }) }
    if (!$span) { $span = 'd'; $account = '0' }
    return Get-RaidReply $nowUtc $span $account $page ($action -eq 'acc') ($action -in 'acc', 'next')
}

# ---- messages for rare drops
function Test-RareDrop($reward) {
    if ($script:RaidAlerts -eq 'off' -or $reward.Salvaged) { return $false }
    $place = [array]::IndexOf($script:Rarities, [string]$reward.Rarity); $mythic = [array]::IndexOf($script:Rarities, 'Mythic')
    return $place -ge 0 -and $place -lt $mythic + [int]($script:RaidAlerts -eq 'mythic' -or $reward.Grade -like 'S*')
}
function Get-DropReply($drop, [int]$more = 0) {
    $reward = $drop.Reward; $unread = $reward.Problem -in 'name', 'rarity'
    $lines = @(if ($unread) { "$($reward.Account) got something I could not read. Here is the picture." } else { "$($reward.Account) got $($reward.Item) ($($reward.Rarity))$(if ($reward.Grade) { ", $(Format-Grade $reward)" })"; if ($reward.Stats) { $reward.Stats } }
        if ($reward.Boss) { "$($reward.Boss)$(if ($reward.Level) { ", $($reward.Level)" })" }
        if ($more) { "And $(Format-Many $more 'more rare drop'): see Kept items." })
    $text = $lines -join "`n"
    return New-Reply $text @(, @(@{ text = 'Kept items'; callback_data = 'raid:d:0:1' }, $script:RaidButton)) $drop.Popup $text
}
# Keeps the picture of a popup that was not clear, so the reader can be improved. 30 at most.
function Save-UnreadPopup($drop) {
    if (!$drop.Popup) { return }
    $folder = Join-Path (Get-RaidFolder) 'raid-unread'
    [void](New-Item -ItemType Directory -Path $folder -Force)
    if (@(Get-ChildItem -LiteralPath $folder -Filter *.png).Count -lt 30) { [IO.File]::WriteAllBytes((Join-Path $folder "$($drop.Reward.At.ToString('yyyyMMdd-HHmmss'))-$($drop.Reward.Problem).png"), $drop.Popup) }
}

# Called all the time: takes in new drops and sends what is worth a message.
function Send-RaidNews([datetime]$nowUtc) {
    if (!$script:RaidReady) { return }
    Update-RaidLinks
    while ($note = [RaidWatch]::NextNote()) { Write-BotLog $note }
    $due = New-Object Collections.ArrayList
    while ($drop = [RaidWatch]::Next()) {
        if ($drop.Reward.Problem) { try { Save-UnreadPopup $drop } catch { Write-BotLog "Could not keep an unclear popup: $_" } }
        if (Test-RareDrop $drop.Reward) { [void]$due.Add($drop) }
        elseif ($drop.Reward.Problem -in 'name', 'rarity' -and $script:RaidAlerts -ne 'off' -and $drop.Popup -and ($nowUtc - $script:RaidUnread).TotalMinutes -ge 30) { $script:RaidUnread = $nowUtc; [void]$due.Add($drop) }
    }
    if (!$due.Count -or $script:Admin -notmatch '^\d+$') { return }
    # After a long time without internet there can be many: the newest three, and the rest in the list.
    $show = @($due | Select-Object -Last 3)
    foreach ($i in 0..($show.Count - 1)) {
        $sent = Send-Reply ([long]$script:Admin) (Get-DropReply $show[$i] $(if ($i -eq $show.Count - 1) { $due.Count - $show.Count } else { 0 }))
        if ($sent.Ok) { Write-BotLog "Sent a message about $($show[$i].Reward.Item)." }
    }
}
