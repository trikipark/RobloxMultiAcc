# Telegram bot that shows its admin what the accounts got from raids. It only looks at the open games: it never clicks or types in them.
# RaidRewards.ps1 has the answers, RaidWatch.cs and RaidReader.cs read the games. The bot token is in config.raidbot.json, which git ignores.
# The first start sets everything up: see Request-Token and New-AdminCode.
param(
    [string]$ConfigPath = "$PSScriptRoot\config.raidbot.json",
    [string]$ApiBase = 'https://api.telegram.org',
    [int]$PollSeconds = 25,
    [switch]$PauseOnError
)

. "$PSScriptRoot\RaidCards.ps1"
. "$PSScriptRoot\RaidRewards.ps1"
$script:AllButton = @{ text = 'All raids'; callback_data = 'raid' }   # the last row of every raid card starts with it
$script:HelpText = "I show what your accounts got from raids.`n`n/raids shows the last 24 hours. I also send you a message when something rare drops."
$script:PrivateText = 'This bot only answers its owner.'
$script:LinkText = 'Almost done. Send me the 8 digits from the Raid Bot window on your PC.'

# ---- small helpers that RaidRewards.ps1 uses too
function New-Reply([string]$text, $buttons = $null, $picture = $null, [string]$caption = '', [bool]$buttonsOnly = $false) {
    return [pscustomobject]@{ Text = $text; Buttons = $buttons; Picture = $picture; Caption = $caption; ButtonsOnly = $buttonsOnly }
}
function Get-Sum([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA1]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
}
function Get-BotErrorFile {
    return Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))) 'raid-bot.error.log'
}
function Clear-BotError {
    try {
        $ef = Get-BotErrorFile
        if (Test-Path -LiteralPath $ef) { Remove-Item -LiteralPath $ef -Force -ErrorAction SilentlyContinue }
    } catch { }
}
function Write-BotError([string]$message) {
    if ($script:Token) { $message = $message.Replace($script:Token, '<token>') }
    Write-BotLog $message
    try {
        $ef = Get-BotErrorFile
        [IO.File]::WriteAllText($ef, ($message -replace '[\r\n]+', ' ').Trim(), (New-Object Text.UTF8Encoding $false))
    } catch { }
}
# One row to turn pages. It goes around, so its three buttons are always there and stay where they are.
function Get-PageButtons([string]$data, [int]$page, [int]$pages) {
    return @(@{ text = [string][char]0x2039; callback_data = "$($data):$(if ($page -gt 1) { $page - 1 } else { $pages })" }
        @{ text = "$page / $pages"; callback_data = "$($data):$page" }
        @{ text = [string][char]0x203A; callback_data = "$($data):$(if ($page -lt $pages) { $page + 1 } else { 1 })" })
}
# True once after every change of a file
$script:HistorySeen = @{}
function Test-FileChanged([string]$path) {
    $stamp = if (Test-Path -LiteralPath $path) { $file = Get-Item -LiteralPath $path; "$($file.LastWriteTimeUtc.Ticks)/$($file.Length)" } else { '' }
    if ($script:HistorySeen[$path] -eq $stamp) { return $false }
    $script:HistorySeen[$path] = $stamp
    return $true
}
function Write-BotLog([string]$message) {
    if ($script:Token) { $message = $message.Replace($script:Token, '<token>') }
    Write-Host "$(Get-Date -Format 'HH:mm:ss')  $message"
}

# Changes one setting in config.raidbot.json and keeps the others. The file is made when it is not there yet.
function Save-Setting([string]$name, [string]$value) {
    $saved = if (Test-Path -LiteralPath $ConfigPath) { Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { [pscustomobject]@{} }
    $saved | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
    $new = $ConfigPath -replace '\.json$', '.new.json'   # git ignores this name too: it holds the token
    [IO.File]::WriteAllText($new, (ConvertTo-Json $saved), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $new -Destination $ConfigPath -Force
}

# ---- setting up, step 1: the token. Only BotFather can make it, so the person copies it there, and the bot takes it from the clipboard.
function Open-Link([string]$link) { try { Start-Process $link } catch { Write-BotLog "Please open this link yourself: $link" } }
function Get-CopyCount { return [RaidBot.Clipboard]::GetClipboardSequenceNumber() }   # goes up with everything that is copied
function Read-Clipboard {
    foreach ($try in 1..5) { try { return "$(Get-Clipboard -Raw -ErrorAction Stop)" } catch { Start-Sleep -Milliseconds 100 } }   # another program is using it
    return ''
}
# The token in a copied text: BotFather's whole message works too
function Find-Token([string]$text) { if ($text -match '(?<![\w:-])(\d{6,}:[A-Za-z0-9_-]{30,})') { return $Matches[1] } else { return '' } }
# Waits until a token is copied that Telegram knows, and saves it. The clipboard is only looked at while this waits, and only for a token.
function Request-Token {
    if (!('RaidBot.Clipboard' -as [type])) { Add-Type -Name Clipboard -Namespace RaidBot -MemberDefinition '[DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();' }
    $seen = Get-CopyCount
    Write-Host "`n  STEP 1 of 2: make your bot`n"
    Write-Host '  Telegram opens a chat with BotFather. Send it these three messages:'
    Write-Host '    /newbot'
    Write-Host '    a name, for example: My raids'
    Write-Host "    a username that ends in bot, for example: raids_$(Get-Random -Minimum 100000 -Maximum 999999)_bot`n"
    Write-Host '  Then click the token in its answer to copy it. You do not have to paste it: I see it by myself.'
    Write-Host "  No Telegram on this PC? Log in on web.telegram.org and open BotFather there.`n"
    if (Find-Token (Read-Clipboard)) { Write-Host "  You copied a token before I started. To use that one, copy it again.`n" }
    Open-Link 'https://t.me/BotFather?text=/newbot'
    Write-BotLog 'Waiting for you to copy the token...'
    while ($true) {
        Start-Sleep -Milliseconds 500
        $count = Get-CopyCount
        if ($count -eq $seen) { continue }
        $seen = $count
        $token = Find-Token (Read-Clipboard)
        if (!$token) { continue }
        $script:Token = $token
        while ($true) {
            $me = Invoke-Telegram 'getMe' @{}
            if ($me.Ok -or $me.Code -in 401, 404) { break }
            Write-BotLog "Telegram problem, trying again: $($me.Error)"
            Start-Sleep -Seconds ([Math]::Max(5, $me.Wait))
        }
        if ($me.Ok) { Save-Setting 'Token' $token; Write-BotLog "Got it, your bot is @$($me.Result.username)."; return }
        Write-BotLog 'Telegram does not know this token. Copy it once more, all of it.'
    }
}

# ---- step 2: the admin, the one Telegram account that gets answers. It is linked once, with a code that only shows in the bot's window
# on this computer. The Start button behind the bot's link sends that code by itself.
$script:Admin = ''; $script:AdminCode = ''; $script:AdminTries = 0; $script:BotLink = ''
# $chat is only filled in for a private chat, and there it is the number of the person's own account.
function Test-Admin([string]$chat) { return [bool]($chat -and $script:Admin -and $chat -eq $script:Admin) }
function New-AdminCode {
    $random = New-Object Security.Cryptography.RNGCryptoServiceProvider; $bytes = New-Object byte[] 8
    $random.GetBytes($bytes); $random.Dispose()
    $script:AdminCode = ([BitConverter]::ToUInt64($bytes, 0) % 100000000).ToString('00000000'); $script:AdminTries = 0
    Write-Host "`n  STEP 2 of 2: press Start in your bot`n"
    Write-Host "  It opens in Telegram: $($script:BotLink)?start=$($script:AdminCode)"
    Write-Host "  On your phone instead? Open your bot there and send it $($script:AdminCode)"
    Write-Host "  The code works once and makes the bot yours, so do not give it to anybody.`n"
}
# Shows /raids in the menu of the admin's chat only
function Set-AdminMenu {
    [void](Invoke-Telegram 'setMyCommands' @{ commands = @(, @{ command = 'raids'; description = 'What your accounts got from raids' }); scope = @{ type = 'chat'; chat_id = [long]$script:Admin } })
}
function Save-Admin([string]$chat) {
    Save-Setting 'Admin' $chat
    $script:Admin = $chat; $script:AdminCode = ''
    Write-BotLog 'All set: the bot is yours. Send it /raids, and leave this window open.'
    Set-AdminMenu
}

# ---- the answers
# The reply to one message, or $null to stay quiet. $chat is empty outside a private chat.
function Get-BotReply([string]$text, [datetime]$nowUtc, [string]$chat = '') {
    if (!$chat -or $text.Trim() -notmatch '^(?:/([A-Za-z0-9_]+)(?:@\w+)?)?\s*([\s\S]*)$') { return $null }
    $command = "$($Matches[1])".ToLowerInvariant(); $rest = $Matches[2].Trim()
    if (Test-Admin $chat) {
        if ($command -in 'raids', 'raid', 'rewards') { return Get-RaidReply $nowUtc }
        return New-Reply $script:HelpText @(, @($script:RaidButton))
    }
    if (!$script:AdminCode) { return New-Reply $script:PrivateText }
    # The Start button sends /start and the code; somebody on their phone sends the code alone
    if ($rest -and ($command -in 'start', 'admin' -or (!$command -and $rest -match '^\d{8}$'))) {
        if ($rest -eq $script:AdminCode) { Save-Admin $chat; return New-Reply "Done, this bot is yours now. It only answers you.`n`n$($script:HelpText)" @(, @($script:RaidButton)) }
        if (++$script:AdminTries -ge 5) { New-AdminCode }
    }
    return New-Reply $script:LinkText
}

# The reply to a tapped button, or $null when it is not the admin or the button is unknown.
function Get-TapReply([string]$data, [datetime]$nowUtc, [string]$chat = '') { if (Test-Admin $chat) { return Get-RaidTap $data $nowUtc } else { return $null } }

# ---- Telegram. The bot asks for new messages at the same time as it sends (Poll), and lets the visible reply take the warm socket first.
$script:Offset = 0; $script:Poll = $null; $script:Polling = $false; $script:Problem = $null; $script:Waiting = New-Object Collections.ArrayList
$script:Background = New-Object Collections.ArrayList; $script:PendingTaps = @{}; $script:PendingTap = $null
$script:PhotoIds = [ordered]@{}; $script:MessageCards = [ordered]@{}
function Clear-BackgroundCalls {
    for ($i = $script:Background.Count - 1; $i -ge 0; $i--) {
        $task = $script:Background[$i]
        if (!$task.IsCompleted) { continue }
        $script:Background.RemoveAt($i)
        try { if ($task.Status -eq 'RanToCompletion' -and $task.Result) { $task.Result.Dispose() } } catch { }
    }
}
function Start-BackgroundCall([string]$method, [hashtable]$body) {
    $task = Start-Call $method $body
    if ($task -is [Threading.Tasks.Task]) { [void]$script:Background.Add($task) }
}
function Flush-PendingTap {
    if (!$script:PendingTap) { return }
    $tap = $script:PendingTap; $script:PendingTap = $null
    [void](Confirm-Tap $tap)
}
function Save-CacheEntry($map, [string]$key, [string]$value, [int]$limit) {
    if ($map.Contains($key)) { $map.Remove($key) }
    $map[$key] = $value
    while ($map.Count -gt $limit) { $map.RemoveAt(0) }
}
function Save-PhotoCache([string]$hash, [string]$chatId, [string]$caption, $sent) {
    if (!$sent -or !$sent.Ok -or !$sent.Result) { return }
    if ($sent.Result.photo) {
        $photos = @($sent.Result.photo)
        $fid = "$($photos[-1].file_id)"
        if ($fid) { Save-CacheEntry $script:PhotoIds $hash $fid 64 }
    }
    if ($sent.Result.message_id) {
        Save-CacheEntry $script:MessageCards "$chatId`:$($sent.Result.message_id)" "$hash|$caption" 100
    }
}
function Start-Call([string]$method, [hashtable]$body, [byte[]]$picture = $null) {
    if ($picture) {
        $content = New-Object System.Net.Http.MultipartFormDataContent
        foreach ($name in $body.Keys) {
            $value = $body[$name]
            if ($value -is [Collections.IDictionary]) { $value = ConvertTo-Json $value -Depth 6 -Compress }
            $content.Add((New-Object System.Net.Http.StringContent([string]$value, [Text.Encoding]::UTF8)), "`"$name`"")
        }
        $file = New-Object System.Net.Http.ByteArrayContent(, $picture)
        $file.Headers.ContentType = 'image/png'
        $content.Add($file, '"photo"', '"raids.png"')
    } else {
        $json = ConvertTo-Json $body -Depth 6 -Compress
        $content = New-Object System.Net.Http.StringContent($json, [Text.Encoding]::UTF8, 'application/json')
    }
    return $script:Http.PostAsync("$ApiBase/bot$($script:Token)/$method", $content)
}
# How a finished call went. Code 0 means that Telegram could not be reached.
function Read-Call($task) {
    $response = $null
    try {
        $response = $task.GetAwaiter().GetResult()
        $reply = [Text.Encoding]::UTF8.GetString($response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()) | ConvertFrom-Json
        return [pscustomobject]@{ Ok = [bool]$reply.ok; Code = [int]$response.StatusCode; Result = $reply.result; Wait = [int]$reply.parameters.retry_after; Error = [string]$reply.description }
    } catch {
        return [pscustomobject]@{ Ok = $false; Code = 0; Result = $null; Wait = 0; Error = $_.Exception.GetBaseException().Message }
    } finally {
        if ($response) { try { $response.Dispose() } catch { } }
    }
}
# Waits until $task is done or the time is over, and takes in new messages meanwhile. Without a task it also ends when Telegram answers.
function Wait-Telegram($task, [int]$milliseconds = [int]::MaxValue) {
    Clear-BackgroundCalls
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (!($task -and $task.IsCompleted) -and $clock.ElapsedMilliseconds -lt $milliseconds) {
        $tasks = [Threading.Tasks.Task[]]@(@($task, $script:Poll) | Where-Object { $_ })
        $left = [int][Math]::Min(1000, [Math]::Max(1, $milliseconds - $clock.ElapsedMilliseconds))
        if ($tasks.Count) { [void][Threading.Tasks.Task]::WaitAny($tasks, $left) } else { Start-Sleep -Milliseconds $left }
        if ((Receive-Updates ([bool]$task)) -and !$task) { return }
    }
}
function Invoke-Telegram([string]$method, [hashtable]$body, [byte[]]$picture = $null, [scriptblock]$afterStart = $null) {
    $task = Start-Call $method $body $picture
    Flush-PendingTap
    if ($script:Polling -and !$script:Poll) { Start-Poll }
    if ($afterStart) { & $afterStart }
    Wait-Telegram $task
    return Read-Call $task
}
function Start-Poll {
    $script:Poll = Start-Call 'getUpdates' @{ offset = $script:Offset; timeout = $PollSeconds; allowed_updates = @('message', 'callback_query') }
}
# Puts new messages and taps in the waiting line and asks for the next ones right away when busy or empty. When idle and updates arrive,
# the visible reply grabs the warm socket first and Invoke-Telegram restarts the poll right after.
function Receive-Updates([bool]$busy = $false) {
    if (!$script:Poll -or !$script:Poll.IsCompleted) { return $false }
    $answer = Read-Call $script:Poll; $script:Poll = $null
    if (!$answer.Ok) { $script:Problem = $answer; return $true }
    foreach ($update in @($answer.Result)) {
        if (!$update) { continue }
        $script:Offset = [long]$update.update_id + 1
        if ($update.callback_query) {
            if (!(Test-Admin (Get-PrivateChat $update.callback_query.message))) { [void](Confirm-Tap $update.callback_query); continue }
            if ($busy) { [void](Confirm-Tap $update.callback_query) }
            else { $script:PendingTaps[[string]$update.callback_query.id] = $true }
        }
        [void]$script:Waiting.Add($update)
    }
    if ($busy -or !$script:Waiting.Count) { Start-Poll }
    return $true
}
function Get-PrivateChat($message) { if ($message.chat.type -eq 'private') { return [string]$message.chat.id } else { return '' } }

# The button keeps loading until this is sent, so nobody waits for it. False when there is nothing more to answer.
function Confirm-Tap($tap) {
    $body = @{ callback_query_id = $tap.id }
    if (!(Test-Admin (Get-PrivateChat $tap.message))) { $body.text = $script:PrivateText }
    Start-BackgroundCall 'answerCallbackQuery' $body
    return !$body.text
}
# Somebody who taps on while an answer is on its way only wants to see the last one. A tap that changes a setting always counts,
# but the same one twice counts once.
function Test-Outdated($update) {
    $tap = $update.callback_query
    if (!$tap) { return $false }
    foreach ($later in $script:Waiting) {
        $next = $later.callback_query
        if (!$next -or $next.message.message_id -ne $tap.message.message_id -or $next.message.chat.id -ne $tap.message.chat.id) { continue }
        if ($next.data -eq $tap.data -or $tap.data -notlike '*:next') { return $true }
    }
    return $false
}
function Send-Answer($update) {
    $now = [datetime]::UtcNow; $tap = $update.callback_query
    if ($tap) {
        $reply = Get-TapReply $tap.data $now (Get-PrivateChat $tap.message)
        if ($reply) { [void](Send-Reply $tap.message.chat.id $reply $tap.message.message_id) }
        return
    }
    $message = $update.message
    if (!$message.text) { return }
    $reply = Get-BotReply $message.text $now (Get-PrivateChat $message)
    if ($reply) { [void](Send-Reply $message.chat.id $reply) }
}

# Tries once more when Telegram is busy or out of reach.
function Send-Telegram([string]$method, [hashtable]$body, [byte[]]$picture = $null, [scriptblock]$afterStart = $null) {
    $sent = Invoke-Telegram $method $body $picture $afterStart
    if (!$sent.Ok -and $sent.Code -in 0, 429) {
        if ($sent.Code) { Write-BotLog "Telegram is busy and asks to wait $($sent.Wait) s." }
        $until = [datetime]::UtcNow.AddSeconds([Math]::Min(60, [Math]::Max(2, $sent.Wait)))
        while ([datetime]::UtcNow -lt $until) { Wait-Telegram $null ([Math]::Max(1, ($until - [datetime]::UtcNow).TotalMilliseconds)) }
        $sent = Invoke-Telegram $method $body $picture
    }
    return $sent
}
# Sends the answer and returns how it went. With $editId, that message turns into the answer, so tapping buttons does not fill the chat.
function Send-Reply($chatId, $reply, $editId = $null) {
    $body = @{ chat_id = $chatId }
    if ($reply.Buttons) { $body.reply_markup = @{ inline_keyboard = $reply.Buttons } }
    if ($editId -and $reply.ButtonsOnly) {
        $sent = Send-Telegram 'editMessageReplyMarkup' ($body + @{ message_id = $editId })
        if ($sent.Ok -or $sent.Error -match 'not modified') { return $sent }
    }
    if ($reply.Picture) {
        $hash = Get-Sum $reply.Picture; $cardSig = "$hash|$($reply.Caption)"; $msgKey = "$chatId`:$editId"
        if ($editId -and $script:MessageCards[$msgKey] -ceq $cardSig) {
            $sent = Send-Telegram 'editMessageReplyMarkup' ($body + @{ message_id = $editId })
            if ($sent.Ok -or $sent.Error -match 'not modified') { return $sent }
        }
        $cachedId = $script:PhotoIds[$hash]
        if ($cachedId) {
            if ($editId) {
                $sent = Send-Telegram 'editMessageMedia' ($body + @{ message_id = $editId; media = @{ type = 'photo'; media = $cachedId; caption = $reply.Caption } })
                if ($sent.Ok -or $sent.Error -match 'not modified') { Save-PhotoCache $hash "$chatId" $reply.Caption $sent; return $sent }
                $script:PhotoIds.Remove($hash)
            } else {
                $sent = Send-Telegram 'sendPhoto' ($body + @{ photo = $cachedId; caption = $reply.Caption })
                if ($sent.Ok) { Save-PhotoCache $hash "$chatId" $reply.Caption $sent; return $sent }
                $script:PhotoIds.Remove($hash)
            }
        }
        $typing = { Start-BackgroundCall 'sendChatAction' @{ chat_id = $chatId; action = 'upload_photo' } }   # shows "sending photo" without taking the warm socket first
        if ($editId) {
            $sent = Send-Telegram 'editMessageMedia' ($body + @{ message_id = $editId; media = @{ type = 'photo'; media = 'attach://photo'; caption = $reply.Caption } }) $reply.Picture $typing
            if ($sent.Ok -or $sent.Error -match 'not modified') { Save-PhotoCache $hash "$chatId" $reply.Caption $sent; return $sent }
        }
        $sent = Send-Telegram 'sendPhoto' ($body + @{ caption = $reply.Caption }) $reply.Picture $typing
        if ($sent.Ok) { Save-PhotoCache $hash "$chatId" $reply.Caption $sent; return $sent }
        Write-BotLog "A picture could not be sent, sending text: $($sent.Error)"
    } elseif ($editId -and !$reply.ButtonsOnly) {
        $sent = Send-Telegram 'editMessageText' ($body + @{ message_id = $editId; text = $reply.Text })
        if ($sent.Ok -or $sent.Error -match 'not modified') { return $sent }   # a picture cannot turn into text
    }
    $sent = Send-Telegram 'sendMessage' ($body + @{ text = $reply.Text })
    if (!$sent.Ok) { Write-BotLog "A reply could not be sent: $($sent.Error)" }
    return $sent
}

# A click into a console window selects text and stops the program at its next line until a key is pressed. Turn that off here.
function Disable-WindowSelect {
    try {
        $console = Add-Type -PassThru -Name BotConsole -Namespace RaidBot -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);'
        $keys = $console::GetStdHandle(-10); $mode = [uint32]0
        if ($console::GetConsoleMode($keys, [ref]$mode)) { [void]$console::SetConsoleMode($keys, (($mode -bor 0x80) -band (-bnot 0x40))) }
    } catch { }
}

function Start-RaidBot {
    # Two of them would take each other's messages
    $script:Lock = New-Object Threading.Mutex $false, "RaidBot-$(Get-Sum ([Text.Encoding]::UTF8.GetBytes($ConfigPath.ToLowerInvariant())))"
    $free = try { $script:Lock.WaitOne(0) } catch { $true }   # the last one was closed without letting go
    if (!$free) { Write-BotError 'The raid bot is already running in another window.'; return 5 }
    Clear-BotError
    if (Test-Path -LiteralPath $ConfigPath) {
        try { $saved = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json; $script:Token = Find-Token "$($saved.Token)"; $script:Admin = "$($saved.Admin)".Trim(); if ("$($saved.RaidAlerts)" -in 'best', 'mythic', 'off') { $script:RaidAlerts = "$($saved.RaidAlerts)" } }
        catch { Write-BotError "Could not read $ConfigPath. Delete that file and start me again to set the bot up from the beginning."; return 2 }
    }

    Disable-WindowSelect
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    [Net.ServicePointManager]::Expect100Continue = $false   # it would ask before every call whether it may send: one more trip
    [Net.ServicePointManager]::UseNagleAlgorithm = $false   # avoid 200ms+ TCP coalescing delays on small JSON and multipart writes
    [Net.ServicePointManager]::DefaultConnectionLimit = 8   # so a call that hangs does not hold up the others
    try { [Net.ServicePointManager]::FindServicePoint([Uri]$ApiBase).SetTcpKeepAlive($true, 20000, 5000) } catch { }
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $script:Http = New-Object System.Net.Http.HttpClient($handler)
    $script:Http.Timeout = [TimeSpan]::FromSeconds($PollSeconds + 15)
    $online = $false; $isNew = $false
    $awareMutex = $null
    try {
        # Tells the manager this bot manages its own tracking mutex (so waiting for a token does not look like active watching).
        if ($script:RaidReady) { $awareMutex = New-Object System.Threading.Mutex($false, ([RaidWatch]::BotAwareMutexName((Get-RaidFolder)))) }
        if (!$script:Token) { Request-Token; $isNew = $true }
        while ($true) {
            Clear-BackgroundCalls
            if (!$online) {
                $me = Invoke-Telegram 'getMe' @{}
                if ($me.Ok) {
                    Clear-BotError
                    $online = $true; $script:Polling = $true; $script:BotLink = "https://t.me/$($me.Result.username)"
                    Write-BotLog "Online as @$($me.Result.username). Close this window to stop."
                    if ($script:Admin -match '^\d+$') {
                        Set-AdminMenu
                        if ($isNew) { Write-BotLog 'Press Start in your new bot, or it cannot write to you.'; Open-Link $script:BotLink }
                    } else { $script:Admin = ''; New-AdminCode; Open-Link "$($script:BotLink)?start=$($script:AdminCode)" }
                } else { $script:Problem = $me }
            }
            if ($script:Problem) {
                $answer = $script:Problem; $script:Problem = $null
                if ($answer.Code -in 401, 404) {
                    if ($script:RaidReady -and [RaidWatch]::Running) { [RaidWatch]::Stop() }
                    Write-BotLog 'Telegram does not know the saved token any more, so I need a new one.'
                    Request-Token
                    $online = $false; $script:Polling = $false; $isNew = $true; $script:Poll = $null; $script:Offset = 0; $script:Waiting.Clear(); $script:PendingTaps.Clear(); $script:PendingTap = $null; $script:PhotoIds.Clear(); $script:MessageCards.Clear()   # it can be another bot
                    continue
                }
                if ($answer.Code -eq 409) { Write-BotError 'This bot is already running somewhere else. Close the other one first.'; return 4 }
                Write-BotLog "Telegram problem, trying again: $($answer.Error)"
                if (!$script:Waiting.Count) { Start-Sleep -Seconds ([Math]::Max(5, $answer.Wait)) }
            }
            # Raids are written down without internet too, but not before a refused token had its chance to end the bot
            if ($script:RaidReady -and ![RaidWatch]::Running) { Start-RaidWatch }
            if (!$online) { continue }
            if (!$script:Poll) { Start-Poll }
            if (!$script:Waiting.Count) { Wait-Telegram $null 5000 }
            for ($left = $script:Waiting.Count; $left -gt 0 -and $script:Waiting.Count; $left--) {
                $update = $script:Waiting[0]; $script:Waiting.RemoveAt(0)
                $tap = $update.callback_query
                $needsConfirm = [bool]($tap -and $script:PendingTaps.ContainsKey([string]$tap.id))
                if ($needsConfirm) { $script:PendingTaps.Remove([string]$tap.id) }
                if (Test-Outdated $update) { if ($needsConfirm) { [void](Confirm-Tap $tap) }; continue }
                if ($needsConfirm) { $script:PendingTap = $tap }
                Send-Answer $update
                Flush-PendingTap
            }
            Send-RaidNews ([datetime]::UtcNow)
        }
    } finally {
        if ($script:RaidReady -and [RaidWatch]::Running) { try { [RaidWatch]::Stop() } catch { } }
        if ($awareMutex) { $awareMutex.Dispose() }
        try { $script:Lock.ReleaseMutex() } catch { }; $script:Lock.Dispose()   # an error window that stays open is not a running bot
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = 1
    try {
        $exitCode = Start-RaidBot
    } catch {
        Write-BotError "Unexpected error: $_"
        $exitCode = 1
    }
    if ($PauseOnError -and $exitCode -ne 0) {
        Write-Host "`n  Press Enter to close this window..."
        try { [void](Read-Host) } catch { }
    }
    exit $exitCode
}
