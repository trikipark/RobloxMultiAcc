# Offline test of the raid rewards: reading real popups at many window sizes, saving, adding up, the answers and the messages.
# It never touches Roblox, Telegram or your saved rewards. The popups are in tests\raid-popups, cut out of real windows.
$ErrorActionPreference = 'Stop'
$work = Join-Path ([IO.Path]::GetTempPath()) "RaidTest-$([guid]::NewGuid().ToString('N'))"
[void](New-Item -ItemType Directory -Path $work)
. "$PSScriptRoot\..\RaidBot.ps1" -ConfigPath "$work\config.raidbot.json"
function Assert-Same($what, $got, $expected) { if ("$got" -cne "$expected") { throw "$what`: expected [$expected] but got [$got]" } }
if (!$script:RaidReady) { throw "The reader does not load: $($script:RaidProblem)" }

# A window of this size with the popup where the game puts it
function New-Window([string]$popup, [double]$size) {
    $cut = [Drawing.Image]::FromFile($popup); $window = New-Object Drawing.Bitmap ([int](944 * $size)), ([int](599 * $size)); $g = [Drawing.Graphics]::FromImage($window)
    try {
        $g.Clear([Drawing.Color]::FromArgb(20, 24, 48)); $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'
        $g.DrawImage($cut, [single](234 * $size), [single](86 * $size), [single](476 * $size), [single](408 * $size))
        return [RaidFrame]::FromBitmap($window)
    } finally { $g.Dispose(); $window.Dispose(); $cut.Dispose() }
}
function Format-Reading($r) { if (!$r) { return 'nothing' }; return ($r.Boss, $r.Level, $r.Item, $r.Rarity, $r.Salvage, $r.Gems, $r.Loot) -join '|' }

try {
    # ---- reading
    $popups = @(Get-Content "$PSScriptRoot\raid-popups\expected.txt" | Where-Object { $_ } | ForEach-Object { , ($_ -split "`t") })
    if ($popups.Count -lt 13) { throw 'The sample popups are missing' }
    foreach ($size in 0.85, 0.983, 1, 1.05, 1.3, 2) {
        foreach ($popup in $popups) {
            $r = [RaidReader]::Read((New-Window "$PSScriptRoot\raid-popups\$($popup[0]).png" $size))
            Assert-Same "$($popup[0]) at $size" (Format-Reading $r) ($popup[1..7] -join '|')
            Assert-Same "$($popup[0]) at $size is trusted" $r.Problem ''
            # At a size that the picture was not made for, a grade may be unclear, but never wrong
            if ($size -eq 1 -or (Format-Grade $r)) { Assert-Same "$($popup[0]) at $size, grade" (Format-Grade $r) "$($popup[9])" }
            if ($size -eq 1) { Assert-Same "$($popup[0]) stats" $r.Stats $popup[8]; Assert-Same "$($popup[0]) salvaged" $r.Salvaged ($popup[5] -ne '0') }
        }
    }
    $empty = New-Object Drawing.Bitmap 944, 599
    Assert-Same 'no popup' (Format-Reading ([RaidReader]::Read([RaidFrame]::FromBitmap($empty)))) 'nothing'; $empty.Dispose()
    $why = ''
    Assert-Same 'a window that is gone' "$([RaidReader]::Take([IntPtr]1, [ref]$why))$why" 'no picture'
    Assert-Same 'names' ([RaidReader]::Nice('MASK OF THE  OWL EMPRESS')) 'Mask of the Owl Empress'

    # ---- one popup is read several times and saved once
    $start = [datetime]::new(2026, 12, 29, 6, 0, 0, [DateTimeKind]::Utc)
    function New-Reward([string]$item, [string]$rarity = 'Legendary', [bool]$salvaged = $true, [string]$account = 'beta', $at = $start, [string]$problem = '') {
        $r = New-Object RaidReward -Property @{ At = $at; Account = $account; Boss = 'Siege Golem'; Level = 'Abyss'; Seconds = 26; Item = $item; Rarity = $rarity; Salvaged = $salvaged; Gems = 2145; Loot = '4 Large XP Scrolls'; Stats = '+10 HP'; Problem = $problem }
        if ($salvaged) { $r.Salvage = 150 }
        return $r
    }
    function Test-Eye([object[]]$frames) {   # one reading a second; returns what gets saved
        $eye = New-Object RaidEye; $second = 0
        return @($frames | ForEach-Object { $r = $_; $got = $eye.Look($r, $start.AddSeconds($second)); $second++; if ($got) { "$($got.Item)$(if ($got.Problem) { '?' })" } }) -join ','
    }
    Assert-Same 'one popup' (Test-Eye @($null, (New-Reward A), (New-Reward A), (New-Reward A), $null)) 'A'
    Assert-Same 'two popups' (Test-Eye (@((New-Reward A), (New-Reward A)) + @($null) * 14 + @((New-Reward A), (New-Reward A), $null))) 'A,A'
    Assert-Same 'hidden for a moment' (Test-Eye @((New-Reward A), (New-Reward A), $null, (New-Reward A), (New-Reward A), $null)) 'A'
    Assert-Same 'seen once' (Test-Eye @($null, (New-Reward A), $null)) 'A'
    Assert-Same 'still opening, then clear' (Test-Eye @((New-Reward X -problem name), (New-Reward A), (New-Reward A), $null)) 'A'
    Assert-Same 'never clear' (Test-Eye @((New-Reward X -problem name), (New-Reward X -problem name), $null)) 'X?'
    Assert-Same 'clear once, then covered' (Test-Eye @((New-Reward A), (New-Reward X -problem name), $null)) 'A'

    # ---- saving, reading back, adding up
    $file = "$work\raid-rewards.txt"; $now = $start.AddHours(1)
    [RaidLog]::Load($file, $now.AddDays(-8))
    [RaidLog]::Add((New-Reward 'Too Old' -at $now.AddDays(-9)))
    [RaidLog]::Add((New-Reward 'Crimson Core' -at $now.AddDays(-2)))
    foreach ($i in 1..3) { [RaidLog]::Add((New-Reward 'Crimson Core' -at $now.AddMinutes(-30 - $i))) }
    [RaidLog]::Add((New-Reward 'Frostbite Katana' 'Mythic' $false 'alpha' $now.AddMinutes(-20)))
    [RaidLog]::Add((New-Reward 'Mask of the Owl Empress' 'Secret' $false 'beta' $now.AddMinutes(-10)))
    [RaidLog]::Add((New-Reward '?a?k' '' $false 'beta' $now.AddMinutes(-5) 'name'))
    [IO.File]::AppendAllText($file, "half a li")
    [RaidLog]::Load($file, $now.AddDays(-8))
    Assert-Same 'old and broken lines are gone from the file' @(Get-Content $file).Count 7
    $sum = [RaidLog]::Sum($now.AddHours(-24), '')
    Assert-Same 'a day' "$($sum.Raids) $($sum.Gems) $($sum.Kept) $($sum.Loot['Large XP Scrolls'])" "6 $(6 * 2145 + 3 * 150) 3 24"
    Assert-Same 'a week' ([RaidLog]::Sum($now.AddDays(-7), '')).Raids 7
    Assert-Same 'one account' ([RaidLog]::Sum($now.AddDays(-7), 'alpha')).Raids 1
    # the oldest drop is two days old, so it is eight days old six days later
    Assert-Same 'nothing is old yet' "$([RaidLog]::Trim($now)) $(@(Get-Content $file).Count)" 'False 7'
    Assert-Same 'just too old waits for more' "$([RaidLog]::Trim($now.AddDays(6).AddHours(5))) $(@(Get-Content $file).Count)" 'False 7'
    Assert-Same 'old drops go while the bot runs' "$([RaidLog]::Trim($now.AddDays(6).AddHours(7))) $(@(Get-Content $file).Count) $([RaidLog]::Sum([datetime]::MinValue, '').Raids)" 'True 6 6'
    Assert-Same 'once is enough' ([RaidLog]::Trim($now.AddDays(6).AddHours(7))) 'False'
    [RaidLog]::Load($file, $now.AddDays(-8)); Assert-Same 'the rest is read back' ([RaidLog]::Sum($now.AddDays(-7), '')).Raids 6
    [RaidLog]::Add((New-Reward 'Crimson Core' -at $now.AddDays(-2))); [RaidLog]::Load($file, $now.AddDays(-8))
    $graded = New-Reward 'Graded' 'Mythic' $false; $graded.Grade = 'S'; $graded.Quality = 92; $back = [RaidLog]::Parse([RaidLog]::Write($graded))
    Assert-Same 'a line read back' "$(Format-Reading $back)|$($back.Stats)|$(Format-Grade $back)|$($back.Seconds)|$($back.Account)" 'Siege Golem|Abyss|Graded|Mythic|0|2145|4 Large XP Scrolls|+10 HP|S 92%|26|beta'
    Assert-Same 'kept, newest first' ((@([RaidLog]::Kept($now.AddDays(-7), '')) | ForEach-Object { $_.Rarity }) -join ',') ',Secret,Mythic'

    # ---- the answers
    function Get-Labels($reply) { return (($reply.Buttons | ForEach-Object { ($_ | ForEach-Object { $_.text }) -join ',' }) -join '/').Replace([string][char]0x2022, '*') }
    $script:Admin = '42'
    $all = Get-BotReply '/raids' $now '42'
    $clock = $now.ToLocalTime().ToString('HH:mm')
    Assert-Same 'summary' ($all.Text -replace "`nI started counting on .*") "Raid rewards (24 hours, until $clock)`nRaids won: 6`nGems: 13,320`nLarge XP Scrolls: 24`n`nKept:`nCould not read: x1`nMask of the Owl Empress (Secret): x1`nFrostbite Katana (Mythic): x1`n`nSalvaged:`nCrimson Core (Legendary): x3`n`nAccounts:`nalpha: 1 raid, 2,145 gems, 1 kept`nbeta: 5 raids, 11,175 gems, 2 kept"
    $down = [string][char]0x25BE; $left = [string][char]0x2039
    Assert-Same 'its buttons' (Get-Labels $all) "Last hour,* 24 hours,7 days/Kept items (3),Account: All (2) $down/Alerts: Best,Refresh"
    if (!$all.Picture -or $all.Picture.Length -gt 150KB) { throw "The card is $($all.Picture.Length) bytes" }
    $kept = Get-TapReply $all.Buttons[1][0].callback_data $now '42'
    Assert-Same 'kept items' ($kept.Text -split "`n")[2] "$($now.AddMinutes(-10).ToLocalTime().ToString('HH:mm'))  beta: Mask of the Owl Empress (Secret), +10 HP"
    Assert-Same 'kept buttons' (Get-Labels $kept) "Last hour,* 24 hours,7 days/$left Summary,Account: All (2) $down/Alerts: Best,Refresh"
    $picker = Get-TapReply $all.Buttons[1][1].callback_data $now '42'
    Assert-Same 'account picker skips PNG render' "$($picker.ButtonsOnly)|$([bool]$picker.Picture)" 'True|False'
    Assert-Same 'account picker buttons' (Get-Labels $picker) "* All accounts/alpha,beta/$left Back"
    $kbJson = ConvertTo-Json @{ inline_keyboard = $picker.Buttons } -Depth 6 -Compress
    $kbParsed = $kbJson | ConvertFrom-Json
    Assert-Same 'picker inline_keyboard is 2D array' "$($kbParsed.inline_keyboard.Count):$($kbParsed.inline_keyboard[0] -is [array]):$($kbParsed.inline_keyboard[1] -is [array]):$($kbParsed.inline_keyboard[2] -is [array])" '3:True:True:True'
    foreach ($row in $picker.Buttons) { foreach ($b in $row) { if ([Text.Encoding]::UTF8.GetByteCount($b.callback_data) -gt 64) { throw 'Telegram allows 64 bytes in a button' } } }
    $alpha = Get-TapReply $picker.Buttons[1][0].callback_data $now '42'
    Assert-Same 'one account' ($alpha.Text -split "`n")[0..1] "alpha (24 hours, until $clock) Raids won: 1"
    Assert-Same 'one account picker label' $alpha.Buttons[1][1].text "Account: alpha $down"
    Assert-Same 'picker back returns main layout' (Get-Labels (Get-TapReply $picker.Buttons[2][0].callback_data $now '42')) (Get-Labels $all)
    Assert-Same 'unlinked button short label' "$(Format-AccountButton 'Game without an account')|$(Format-AccountButton 'Zaizenti12')" 'Unlinked|Zaizenti12'
    Assert-Same 'an account that is gone shows all' (Get-TapReply 'raid:d:00000000:0' $now '42').Text $all.Text
    Assert-Same 'a quiet hour' (Get-TapReply 'raid:h:0:0' $now.AddHours(5) '42').Text.Contains('No raid rewards in this time yet.') 'True'
    foreach ($row in $all.Buttons) { foreach ($b in $row) { if ([Text.Encoding]::UTF8.GetByteCount($b.callback_data) -gt 64) { throw 'Telegram allows 64 bytes in a button' } } }

    # ---- config.path.json resolution
    $linked = Join-Path $work 'linked'
    [void](New-Item -ItemType Directory -Path $linked)
    [IO.File]::WriteAllText((Join-Path $linked 'config.json'), '{}')
    $linkFile = Join-Path $work 'config.path.json'
    [IO.File]::WriteAllText($linkFile, '{"Path": "linked\\config.json"}')
    Assert-Same 'config.path.json manager config' (Get-ManagerConfigPath) (Join-Path $linked 'config.json')
    Assert-Same 'config.path.json raid folder' (Get-RaidFolder) $linked
    $fwdLinked = ($linked -replace '\\', '/') + '/config.json'
    [IO.File]::WriteAllText($linkFile, "{`"Path`": `"  $fwdLinked  `"}")
    Assert-Same 'config.path.json forward-slash absolute path' (Get-ManagerConfigPath) ([IO.Path]::GetFullPath((Join-Path $linked 'config.json')))
    [IO.File]::WriteAllText($linkFile, '{"Path": "missing-folder/config.json"}')
    Assert-Same 'config.path.json missing folder falls back' (Get-RaidFolder) $work
    [IO.File]::WriteAllText($linkFile, '{broken')
    Assert-Same 'config.path.json broken json falls back' (Get-RaidFolder) $work
    Remove-Item -LiteralPath $linkFile -Force
    Assert-Same 'without config.path.json falls back' (Get-RaidFolder) $work

    # ---- single-account and odd-account-count picker layouts
    $singleFile = Join-Path $work 'single-rewards.txt'
    [RaidLog]::Load($singleFile, $now.AddDays(-8))
    [RaidLog]::Add((New-Reward 'Solo Blade' 'Mythic' $false 'solo' $now.AddMinutes(-5)))
    $solo = Get-BotReply '/raids' $now '42'
    Assert-Same 'single account buttons' (Get-Labels $solo) 'Last hour,* 24 hours,7 days/Kept items (1)/Alerts: Best,Refresh'
    $soloJson = ConvertTo-Json @{ inline_keyboard = $solo.Buttons } -Depth 6 -Compress | ConvertFrom-Json
    Assert-Same 'single account full-width middle row is array' ($soloJson.inline_keyboard[1] -is [array]) 'True'
    Assert-Same 'single account :acc returns main layout' (Get-Labels (Get-TapReply 'raid:d:0:0:acc' $now '42')) (Get-Labels $solo)

    $oddFile = Join-Path $work 'odd-rewards.txt'
    [RaidLog]::Load($oddFile, $now.AddDays(-8))
    [RaidLog]::Add((New-Reward 'A' 'Mythic' $false 'alpha' $now.AddMinutes(-5)))
    [RaidLog]::Add((New-Reward 'B' 'Mythic' $false 'beta' $now.AddMinutes(-4)))
    [RaidLog]::Add((New-Reward 'C' 'Mythic' $false 'Game without an account' $now.AddMinutes(-3)))
    $oddPicker = Get-TapReply 'raid:d:0:0:acc' $now '42'
    Assert-Same 'odd picker buttons' (Get-Labels $oddPicker) "* All accounts/alpha,beta/Unlinked/$left Back"
    $oddJson = ConvertTo-Json @{ inline_keyboard = $oddPicker.Buttons } -Depth 6 -Compress | ConvertFrom-Json
    Assert-Same 'odd picker trailing single account row is array' ($oddJson.inline_keyboard[2] -is [array]) 'True'
    $unlinkedView = Get-TapReply $oddPicker.Buttons[2][0].callback_data $now '42'
    Assert-Same 'unlinked picker label after select' $unlinkedView.Buttons[1][1].text "Account: Unlinked $down"
    [RaidLog]::Load($file, $now.AddDays(-8))

    # Nobody but the admin sees any of it
    Assert-Same 'a stranger' (Get-BotReply '/raids' $now '7').Text $script:PrivateText
    Assert-Same 'a stranger taps' (Get-TapReply 'raid' $now '7') ''
    Assert-Same 'the admin in a group' (Get-BotReply '/raids' $now '') ''

    Assert-Same 'the admin finds it under /start' ((Get-BotReply '/start' $now '42').Buttons[0][0].callback_data) 'raid'
    # What the tapped button shows, and which taps count when several wait
    function Start-Call($method, $body, $picture) { $script:called = "$method $($body.text)" }
    function New-Tap([string]$data, [string]$from = '42') { return ('{"callback_query":{"id":"1","data":"' + $data + '","message":{"message_id":5,"chat":{"id":' + $from + ',"type":"private"}}}}' | ConvertFrom-Json) }
    Assert-Same 'confirms the admin''s tap' "$(Confirm-Tap (New-Tap 'raid:d:0:0').callback_query) $($script:called)" 'True answerCallbackQuery '
    Assert-Same 'refuses a stranger''s tap' "$(Confirm-Tap (New-Tap 'raid:d:0:0' '7').callback_query) $($script:called)" 'False answerCallbackQuery This bot only answers its owner.'
    [void]$script:Waiting.Add((New-Tap 'raid:w:0:0'))
    Assert-Same 'only the last view counts, but a setting always does' "$(Test-Outdated (New-Tap 'raid:h:0:0')) $(Test-Outdated (New-Tap 'raid:h:0:0:next'))" 'True False'
    $script:Waiting.Clear()


    # ---- setting up, step 1: the token is taken from the clipboard. These stand in for the clipboard, the browser and Telegram.
    function Write-BotLog($message) { }
    function Write-Host($text) { }
    function Start-Sleep($Seconds, $Milliseconds) { }
    function Open-Link($link) { $script:opened = $link }
    $good = "12345678:$('Ab-_5' * 7)"; $bad = "87654321:$('Zz9_-' * 7)"
    Assert-Same 'a token alone' (Find-Token $good) $good
    Assert-Same 'the token in BotFather''s message' (Find-Token "Use this token to access the HTTP API:`n$good`nKeep your token secure") $good
    foreach ($other in '', 'hello', '12:30', 'https://example.com:8080/a', '12345678:short', "x$good") { Assert-Same "no token in '$other'" (Find-Token $other) '' }
    $script:copies = New-Object Collections.Queue; $script:copied = "old $good"; $script:count = 0; $script:asked = New-Object Collections.ArrayList
    function Get-CopyCount {
        if ($script:started -and $script:copies.Count) { $script:copied = $script:copies.Dequeue(); $script:count++ } elseif ($script:started) { throw 'It waits for more' }
        $script:started = $true; return $script:count
    }
    function Read-Clipboard { return $script:copied }
    function Invoke-Telegram($method, $body, $picture) {
        [void]$script:asked.Add("$method $($script:Token)")
        if ($script:offline) { $script:offline = $false; return [pscustomobject]@{ Ok = $false; Code = 0; Wait = 0; Error = 'no internet' } }
        $ok = $script:Token -ceq $good
        return [pscustomobject]@{ Ok = $ok; Code = $(if ($ok) { 200 } else { 401 }); Wait = 0; Error = ''; Result = [pscustomobject]@{ username = 'my_raids_bot' } }
    }
    foreach ($copy in 'hello', $bad, "HTTP API:`n$good`nKeep") { $script:copies.Enqueue($copy) }
    $script:offline = $true; Request-Token
    Assert-Same 'it opens BotFather' $script:opened 'https://t.me/BotFather?text=/newbot'
    Assert-Same 'it only asks Telegram about tokens, and again when it was out of reach' ($script:asked -join ',') "getMe $bad,getMe $bad,getMe $good"
    Assert-Same 'the token is saved in a new file' "$((Get-Content $ConfigPath -Raw | ConvertFrom-Json).Token)" $good
    [IO.File]::WriteAllText($ConfigPath, '{"Token":"","Admin":"42","RaidAlerts":"mythic"}'); $script:started = $false; $script:copies.Enqueue($good); Request-Token
    $saved = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    Assert-Same 'a new token keeps the other settings' "$($saved.Token) $($saved.Admin) $($saved.RaidAlerts)" "$good 42 mythic"
    Remove-Item function:Start-Sleep

    # ---- step 2: linking the admin with the code from the bot's window
    function Invoke-Telegram($method, $body, $picture) { $script:called = "$method $($body.scope.chat_id)" }
    [IO.File]::WriteAllText($ConfigPath, '{"Token":"123:abc"}'); $script:Admin = ''; New-AdminCode; $code = $script:AdminCode
    Assert-Same 'the code' ($code -match '^\d{8}$') 'True'
    Assert-Same 'before linking' (Get-BotReply '/raids' $now '42').Text $script:LinkText
    Assert-Same 'a wrong code' "$((Get-BotReply '/admin 1' $now '7').Text) $($script:Admin)" "$($script:LinkText) "
    foreach ($text in '/start', 'hello', '/raids', '1234', '/start') { [void](Get-BotReply $text $now '7') }
    Assert-Same 'only codes count as tries' "$($script:AdminTries) $($script:AdminCode -eq $code)" '1 True'
    foreach ($text in '/start 1', '/admin 1', '/start 1', $(if ($code -eq '00000000') { '11111111' } else { '00000000' })) { [void](Get-BotReply $text $now '7') }
    Assert-Same 'five wrong codes make a new one' ($script:AdminCode -ne $code) 'True'
    Assert-Same 'the old code is worth nothing' "$((Get-BotReply "/start $code" $now '7').Text) $($script:Admin)" "$($script:LinkText) "
    Assert-Same 'the code in a group' "$(Get-BotReply "/admin $($script:AdminCode)" $now '')$($script:Admin)" ''
    foreach ($way in '/admin ', '') {   # the old way, and the code alone from a phone
        New-AdminCode; $script:Admin = ''; [void](Get-BotReply "$way$($script:AdminCode)" $now '42')
        Assert-Same "linking with '$way'" $script:Admin '42'
    }
    New-AdminCode; $script:Admin = ''; $script:called = ''; $used = $script:AdminCode
    Assert-Same 'the Start button' "$((Get-BotReply "/start $used" $now '42').Text -match 'this bot is yours now') $($script:Admin) $($script:called)" 'True 42 setMyCommands 42'
    $saved = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    Assert-Same 'it is saved next to the token' "$($saved.Token) $($saved.Admin)" '123:abc 42'
    Assert-Same 'the code works once' "$((Get-BotReply "/admin $used" $now '7').Text) $($script:Admin)" "$($script:PrivateText) 42"
    # ---- messages
    function Get-Rare { return (@('Divine', 'Secret', 'Limited', 'Mythic', 'Legendary', '') | Where-Object { Test-RareDrop (New-Reward 'Thing' $_ $false) }) -join ',' }
    Assert-Same 'above Mythic' (Get-Rare) 'Divine,Secret,Limited'
    $top = New-Reward 'Thing' 'Mythic' $false; $top.Grade = 'S'; $top.Quality = 92
    Assert-Same 'a Mythic of grade S' "$(Test-RareDrop $top) $(Format-Grade $top)" 'True S 92%'
    Assert-Same 'salvaged ones never' (Test-RareDrop (New-Reward 'Thing' 'Secret' $true)) 'False'
    [IO.File]::WriteAllText($ConfigPath, '{"Token":"123:abc","Admin":"42"}')
    $next = Get-TapReply $all.Buttons[2][0].callback_data $now '42'
    Assert-Same 'alert cycle skips PNG render' "$($next.ButtonsOnly)|$([bool]$next.Picture)" 'True|False'
    Assert-Same 'Mythic too' "$(Get-Rare) $((Get-Labels $next) -match 'Alerts: Mythic\+')" 'Divine,Secret,Limited,Mythic True'
    $saved = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    Assert-Same 'the choice is saved, and the rest stays' "$($saved.Token) $($saved.Admin) $($saved.RaidAlerts)" '123:abc 42 mythic'
    [void](Get-TapReply $all.Buttons[2][0].callback_data $now '42'); Assert-Same 'off' "$($script:RaidAlerts) $(Get-Rare)" 'off '
    [void](Get-TapReply $all.Buttons[2][0].callback_data $now '42'); Assert-Same 'and around' $script:RaidAlerts 'best'
    $drop = New-Object RaidDrop -Property @{ Reward = (New-Reward 'Mask of the Owl Empress' 'Secret' $false); Popup = [IO.File]::ReadAllBytes("$PSScriptRoot\raid-popups\popup04.png") }
    Assert-Same 'the message' (Get-DropReply $drop).Caption "beta got Mask of the Owl Empress (Secret)`n+10 HP`nSiege Golem, Abyss"
    Assert-Same 'more of them' (Get-DropReply $drop 2).Caption.EndsWith('And 2 more rare drops: see Kept items.') 'True'
    Save-UnreadPopup (New-Object RaidDrop -Property @{ Reward = (New-Reward '?' '' $false -problem 'name'); Popup = $drop.Popup })
    Assert-Same 'an unclear popup is kept' @(Get-ChildItem "$work\raid-unread\*-name.png").Count 1

    # ---- fast Send-Reply paths: buttons-only markup edit, same-card skip, file_id reuse, stale file_id fallback
    $script:PhotoIds.Clear(); $script:MessageCards.Clear()
    $script:sentCalls = New-Object Collections.ArrayList
    $script:rejectCachedFileId = $false
    function Send-Telegram([string]$method, [hashtable]$body, [byte[]]$picture = $null, [scriptblock]$afterStart = $null) {
        [void]$script:sentCalls.Add([pscustomobject]@{ Method = $method; HasBytes = [bool]$picture; Media = $(if ($body.media) { "$($body.media.media)" } else { '' }); MsgId = $body.message_id })
        if ($script:rejectCachedFileId -and $body.media -and "$($body.media.media)" -eq 'fid-1') {
            $script:rejectCachedFileId = $false
            return [pscustomobject]@{ Ok = $false; Code = 400; Result = $null; Wait = 0; Error = 'Bad Request: wrong file identifier' }
        }
        $result = [pscustomobject]@{ message_id = $(if ($body.message_id) { $body.message_id } else { 99 }); photo = @([pscustomobject]@{ file_id = 'fid-1' }) }
        return [pscustomobject]@{ Ok = $true; Code = 200; Result = $result; Wait = 0; Error = '' }
    }
    $samplePng = [byte[]](137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3)
    $btnReply = New-Reply 'picker' $picker.Buttons $null '' $true
    [void](Send-Reply '42' $btnReply 10)
    $picReply = New-Reply 'card' $all.Buttons $samplePng 'cap'
    [void](Send-Reply '42' $picReply 10)
    [void](Send-Reply '42' $picReply 10)
    [void](Send-Reply '42' $picReply 11)
    $script:rejectCachedFileId = $true
    [void](Send-Reply '42' $picReply 12)
    $trace = ($script:sentCalls | ForEach-Object { "$($_.Method):$($_.HasBytes):$($_.Media):$($_.MsgId)" }) -join '|'
    Assert-Same 'Send-Reply fast paths' $trace 'editMessageReplyMarkup:False::10|editMessageMedia:True:attach://photo:10|editMessageReplyMarkup:False::10|editMessageMedia:False:fid-1:11|editMessageMedia:False:fid-1:12|editMessageMedia:True:attach://photo:12'
    'Raid rewards: all tests passed.'
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
