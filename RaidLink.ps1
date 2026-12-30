# Raid Link: runs on another PC and sends what its accounts got from raids to a Telegram bot that runs somewhere else (RaidShare.ps1).
# It only looks at the open games: it never clicks or types in them. It sends this PC's name, the account names, what the raids gave and
# small pictures of the rewards, and nothing else. There are two ways to get it:
# - with the manager (Start bot): raid-link.json says which bot, and what this PC saves goes in the folder raid-link.
# - as Raid Link.zip, which MailboxSetup.ps1 packs: all of that is in config.raidlink.json next to this file.
# On a PC with the manager both use the manager's list (raid-rewards.txt), so its Raid Rewards tab and the bot show the same. While this
# runs it looks at the games, and the manager only follows; when one of them closes, the other goes on. Raids that only the manager saw
# are sent the next time this runs.
param(
    [string]$ConfigPath = $(if (Test-Path -LiteralPath "$PSScriptRoot\raid-link.json") { "$PSScriptRoot\raid-link\config.raidlink.json" } else { "$PSScriptRoot\config.raidlink.json" }),
    [string]$PcName = $env:COMPUTERNAME,
    [int]$SendSeconds = 30,
    [switch]$Quiet   # the tests: does not open Telegram, and does not mind a bot that runs on this PC
)
$script:Folder = Split-Path -Parent $ConfigPath
$script:Outbox = Join-Path $script:Folder 'raid-outbox'
$script:Linked = $false; $script:Code = ''; $script:Hello = [datetime]::MinValue; $script:Problem = ''; $script:Skew = 0.0
$script:Drops = New-Object Collections.ArrayList; $script:SentPictures = @{}
$script:ManagerSeen = ''; $script:ManagerFolder = ''; $script:ManagerPath = ''; $script:ListFolder = ''; $script:ManagerNext = [datetime]::MinValue
$script:Popups = @{}; $script:Sent = ''; $script:SentSaved = ''; $script:OldList = ''; $script:Behind = $false

function Write-Line([string]$text) { Write-Host "$(Get-Date -Format 'HH:mm:ss')  $text" }
function Get-RandomBytes([int]$bytes) {
    $random = New-Object Security.Cryptography.RNGCryptoServiceProvider; $all = New-Object byte[] $bytes
    $random.GetBytes($all); $random.Dispose()
    return $all
}
# raid-link.json comes with the manager's updates, so what it says about the bot goes before what was saved here earlier.
function Read-Settings([string]$path, [string]$botPath) {
    $saved = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json }
    if (!$saved) { $saved = [pscustomobject]@{} }
    if (Test-Path -LiteralPath $botPath) {
        $bot = Get-Content -LiteralPath $botPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($name in 'Address', 'JoinKey', 'Bot') { $saved | Add-Member -NotePropertyName $name -NotePropertyValue "$($bot.$name)" -Force }
    }
    return $saved
}
function Save-Setting([string]$name, $value) {
    $script:Config | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
    [IO.File]::WriteAllText("$ConfigPath.new", (ConvertTo-Json $script:Config), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath "$ConfigPath.new" -Destination $ConfigPath -Force
}

# ---- the mailbox
# Code 0 means that it could not be reached.
function Send-Box([string]$path, [string]$key, $body) {
    try {
        $request = New-Object Net.Http.HttpRequestMessage ([Net.Http.HttpMethod]::Post), "$($script:Config.Address)$path"
        [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $key")
        $request.Content = New-Object Net.Http.StringContent (ConvertTo-Json $body -Compress), ([Text.Encoding]::UTF8), 'application/json'
        $response = $script:Http.SendAsync($request).GetAwaiter().GetResult()
        $answer = [Text.Encoding]::UTF8.GetString($response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
        $answer = try { $answer | ConvertFrom-Json } catch { $null }
        # Windows' own clock can be wrong, and then "last hour" would be too
        if ($answer.now) { $off = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$answer.now).UtcDateTime - [datetime]::UtcNow).TotalSeconds; $script:Skew = $(if ([Math]::Abs($off) -gt 60) { $off } else { 0 }) }
        return [pscustomobject]@{ Code = [int]$response.StatusCode; Body = $answer; Error = "$($answer.error)" }
    } catch { return [pscustomobject]@{ Code = 0; Body = $null; Error = $_.Exception.GetBaseException().Message } }
}
function Show-Problem([string]$text) { if ($text -ne $script:Problem) { $script:Problem = $text; if ($text) { Write-Line $text } } }

# Says hello with a code. The person sends that code to the bot, and then the mailbox takes this PC's raids. $false when this copy is no use any more.
function Send-Hello {
    $first = !$script:Code
    if ($first) { $script:Code = -join (Get-RandomBytes 10 | ForEach-Object { 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'[$_ % 32] }) }
    if (!$script:Config.Key) { $hex = -join (Get-RandomBytes 40 | ForEach-Object { $_.ToString('x2') }); Save-Setting 'Key' "$($hex.Substring(0, 16)).$($hex.Substring(16))" }
    $answer = Send-Box '/pc/hello' "$($script:Config.JoinKey)" @{ key = $script:Config.Key; code = $script:Code; name = $PcName }
    if ($answer.Code -eq 403) { Write-Line 'This copy of Raid Link is too old. Install the newest update of the manager, or ask for a new Raid Link.'; return $false }
    if ($answer.Code -ne 200) { if ($first) { $script:Code = '' }; Show-Problem "Could not reach the mailbox, trying again: $($answer.Error)"; return $true }
    $script:Hello = [datetime]::UtcNow; Show-Problem ''
    if ($answer.Body.linked) { Set-Linked; return $true }
    if ($first) {
        $link = "https://t.me/$($script:Config.Bot)?start=pc_$($script:Code)"
        Write-Host "`n  ONE STEP: press Start in Telegram`n"
        Write-Host "  It opens now. If it does not, open this link yourself: $link"
        Write-Host "  On your phone instead? Send this to @$($script:Config.Bot):  /link $($script:Code)`n"
        if (!$Quiet) { try { Start-Process $link } catch { } }
        Write-Line 'Waiting for you to press Start...'
    }
    return $true
}
function Set-Linked {
    if ($script:Linked) { return }
    $script:Linked = $true
    if (!$script:Config.Linked) { Save-Setting 'Linked' $true }
    Write-Line "Linked. Send /raids to @$($script:Config.Bot) to see your raids. Leave this window open while you play."
}

# ---- the games. The manager knows which game belongs to which account: the one that runs now, the last one that did, or the one next to this file.
function Get-ManagerConfig([string]$folder) {
    if (!$folder -or !(Test-Path -LiteralPath (Join-Path $folder 'MultiRoblox.ps1'))) { return '' }
    $path = Join-Path $folder 'config.json'; $other = Join-Path $folder 'config.path.json'
    if (Test-Path -LiteralPath $other) {
        try { $to = "$((Get-Content -LiteralPath $other -Raw -Encoding UTF8 | ConvertFrom-Json).Path)"; if ($to) { $path = [IO.Path]::GetFullPath($(if ([IO.Path]::IsPathRooted($to)) { $to } else { Join-Path $folder $to })) } } catch { }
    }
    return $path
}
function Find-ManagerFolder($processes) {
    $open = @(foreach ($one in @($processes)) { if ("$($one.CommandLine)" -match '-File\s+(?:"([^"]+)\\MultiRoblox\.ps1"|(\S+)\\MultiRoblox\.ps1)') { "$($Matches[1])$($Matches[2])" } })
    foreach ($known in $PSScriptRoot, "$($script:Config.Manager)") { if ($open -contains $known) { return $known } }   # two of them can be open
    if ($open) { return $open[0] }
    if (Get-ManagerConfig "$($script:Config.Manager)") { return "$($script:Config.Manager)" }
    return $PSScriptRoot
}
function Update-Accounts([datetime]$nowUtc) {
    if ($nowUtc -ge $script:ManagerNext) {
        $script:ManagerNext = $nowUtc.AddSeconds(60); $folder = Find-ManagerFolder (Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue)
        $script:ManagerFolder = $folder; $script:ManagerPath = Get-ManagerConfig $folder
        if ($script:ManagerPath -and $folder -ne "$($script:Config.Manager)") { Save-Setting 'Manager' $folder }
    }
    if (!$script:ManagerPath -or !(Test-Path -LiteralPath $script:ManagerPath)) { return }
    $file = Get-Item -LiteralPath $script:ManagerPath; $stamp = "$($file.FullName)/$($file.LastWriteTimeUtc.Ticks)"
    if ($stamp -eq $script:ManagerSeen) { return }
    try {
        $links = @((Get-Content -LiteralPath $script:ManagerPath -Raw -Encoding UTF8 | ConvertFrom-Json).ClientLinks.PSObject.Properties | Where-Object { $_.Value })
        [RaidWatch]::Link([string[]]@($links | ForEach-Object { [string]$_.Value }), [string[]]@($links | ForEach-Object { [string]$_.Name }))
        $script:ManagerSeen = $stamp
    } catch { }   # the manager is just writing it
}
function Get-Status {
    $open = if ([RaidWatch]::Watching) { [RaidWatch]::Open } else { @(Get-Process ([RaidWatch]::GameName) -ErrorAction SilentlyContinue).Count }   # somebody's own bot looks at them
    return ConvertTo-Json @{ open = $open; trouble = @([RaidWatch]::Trouble() | Select-Object -First 8 | ForEach-Object { if ($_.Length -gt 60) { $_.Substring(0, 60) } else { $_ } }) } -Compress
}

# ---- the list of this PC's raids. raid-sent.txt has the last line that went into a delivery, so what comes behind it is still to be sent.
# The manager's list, when that manager has the Raid Rewards tab. Without one, a list of its own.
function Get-ListFolder {
    if ($script:ManagerPath -and (Test-Path -LiteralPath (Join-Path $script:ManagerFolder 'RaidView.ps1'))) {
        $folder = Split-Path -Parent $script:ManagerPath; if (Test-Path -LiteralPath $folder) { return $folder }
    }
    return $script:Folder
}
function Save-Sent([string]$line) {
    $script:Sent = $line
    if ($line -ceq $script:SentSaved) { return }
    $path = Join-Path $script:Folder 'raid-sent.txt'
    [IO.File]::WriteAllText("$path.new", $line, (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath "$path.new" -Destination $path -Force; $script:SentSaved = $line
}
function Open-List {
    $list = Join-Path $script:ListFolder 'raid-rewards.txt'; $own = Join-Path $script:Folder 'raid-rewards.txt'; $sent = Join-Path $script:Folder 'raid-sent.txt'
    $isNew = !(Test-Path -LiteralPath $sent); $only = $null
    if ($own -ne $list -and (Test-Path -LiteralPath $own)) {
        # The list from before both shared one. All of it was sent, and what only the manager's list had was not.
        $only = [RaidWatch]::TakeIn($script:ListFolder, $own, 10000)
        if ($null -ne $only) {
            $script:OldList = $own; $from = Join-Path $script:Folder 'raid-pictures'; $to = Join-Path $script:ListFolder 'raid-pictures'
            [void](New-Item -ItemType Directory -Path $to -Force)
            foreach ($one in @(Get-ChildItem -LiteralPath $from -Filter *.png -ErrorAction SilentlyContinue)) { if (!(Test-Path -LiteralPath (Join-Path $to $one.Name))) { Copy-Item -LiteralPath $one.FullName -Destination $to } }
        }
    }
    [RaidLog]::LoadReadOnly($list, [datetime]::UtcNow.AddDays(-[RaidLog]::Days))
    $script:Sent = $script:SentSaved = $(if ($isNew) { '' } else { [IO.File]::ReadAllText($sent).Trim("`r", "`n") })
    if ($null -ne $only) {
        $since = [datetime]::UtcNow.AddDays(-7)
        foreach ($line in $only) { $reward = [RaidLog]::Parse($line); if ($reward -and $reward.At -ge $since) { Add-ForBot $reward $null } }
        $script:Sent = [RaidLog]::LastLine
    } elseif ($isNew -and ((Test-Path -LiteralPath $own) -and $script:Config.Key)) { $script:Sent = [RaidLog]::LastLine }   # sent already, before there was a raid-sent.txt
    $late = $script:Drops.Count + [RaidLog]::After($script:Sent, [datetime]::UtcNow.AddDays(-7), [int]::MaxValue).Count
    if ($late) { Write-Line "$late raids were not sent yet. They go out now." }
}
# Starts looking at the games. Another manager that was opened meanwhile has another list, so this goes on in that one.
function Update-List {
    $folder = Get-ListFolder
    if ($folder -eq $script:ListFolder) { return }
    if ([RaidWatch]::Running) { [RaidWatch]::Stop(); do { Read-Drops -All; Save-Delivery } while ($script:Behind) }
    $script:ListFolder = $folder; Open-List; [RaidWatch]::Start($folder, $true)
}
# The picture of a popup that was not clear: the manager's Raid Rewards tab opens it. 30 at most.
function Save-UnreadPopup($drop) {
    if (!$drop.Popup -or !$drop.Reward.Problem -or $script:ListFolder -eq $script:Folder) { return }
    $folder = Join-Path $script:ListFolder 'raid-unread'; [void](New-Item -ItemType Directory -Path $folder -Force)
    if (@(Get-ChildItem -LiteralPath $folder -Filter *.png).Count -lt 30) { [IO.File]::WriteAllBytes((Join-Path $folder "$($drop.Reward.At.ToString('yyyyMMdd-HHmmss'))-$($drop.Reward.Problem).png"), $drop.Popup) }
}

# ---- what goes into the mailbox. Every delivery is a file until it has arrived, so nothing is lost without internet or after a restart.
# The popup of a big window is made smaller: it is for a phone.
function ConvertTo-SmallPng([byte[]]$png) {
    $from = New-Object IO.MemoryStream(, $png); $image = [Drawing.Image]::FromStream($from)
    try {
        if ($image.Width -le 640) { return , $png }
        $small = New-Object Drawing.Bitmap 560, ([int](560 * $image.Height / $image.Width)); $g = [Drawing.Graphics]::FromImage($small); $to = New-Object IO.MemoryStream
        try { $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'; $g.DrawImage($image, 0, 0, $small.Width, $small.Height); $small.Save($to, [Drawing.Imaging.ImageFormat]::Png); return , $to.ToArray() }
        finally { $g.Dispose(); $small.Dispose(); $to.Dispose() }
    } finally { $image.Dispose(); $from.Dispose() }
}
# Only what the bot may send as a message gets its picture: a kept item from Mythic up, or one that could not be read.
function Test-WantsPopup($drop) { return $drop.Popup -and ($drop.Reward.Problem -in 'name', 'rarity' -or (!$drop.Reward.Salvaged -and $drop.Reward.Rarity -in 'Divine', 'Secret', 'Limited', 'Mythic')) }
function Add-ForBot($reward, [byte[]]$png) {
    $popup = ''; if ($png) { try { $popup = [Convert]::ToBase64String((ConvertTo-SmallPng $png)) } catch { } }
    $picture = if ($reward.Item -and !$reward.Problem) { [RaidWatch]::PictureName($reward.Item, $reward.Rarity, $reward.Salvaged) } else { '' }
    [void]$script:Drops.Add(@{ Reward = $reward; Line = [RaidLog]::Write($reward); Popup = $popup; Picture = $picture })
}
# Takes what is new in the list, whoever wrote it there. The popups come from the watcher itself, a moment after their line.
function Read-Drops([switch]$All) {
    while ($note = [RaidWatch]::NextNote()) { Write-Line $note }
    while ($drop = [RaidWatch]::Next()) {
        if (Test-WantsPopup $drop) { $script:Popups[[RaidLog]::Write($drop.Reward)] = $drop.Popup }
        try { Save-UnreadPopup $drop } catch { Write-Line "Could not keep a picture of something unclear: $_" }
        if ($drop.Reward.Problem -in 'name', 'rarity') { Write-Line "$($drop.Reward.Account) got something I could not read." }
        elseif ($drop.Reward.Item -and !$drop.Reward.Salvaged) { Write-Line "$($drop.Reward.Account) got $($drop.Reward.Item) ($($drop.Reward.Rarity))." }
    }
    $now = [datetime]::UtcNow; $new = [RaidLog]::After($script:Sent, $now.AddDays(-7), 2000); $script:Behind = $new.Count -eq 2000
    foreach ($reward in $new) {
        $age = ($now - $reward.At).TotalSeconds
        if (!$All -and $age -gt -2 -and $age -lt 3) { break }   # its popup may still be on the way
        $line = [RaidLog]::Write($reward); Add-ForBot $reward $script:Popups[$line]
        $script:Popups.Remove($line); $script:Sent = $line
    }
}
function Save-Delivery {
    while ($script:Drops.Count) {
        $lines = New-Object Collections.ArrayList; $popups = New-Object Collections.ArrayList; $pictures = New-Object Collections.ArrayList; $size = 0
        while ($script:Drops.Count -and $lines.Count -lt 300) {
            $drop = $script:Drops[0]; $line = $drop.Reward.At.AddSeconds($script:Skew).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) + $drop.Line.Substring($drop.Line.IndexOf("`t"))
            $wants = @(@{ name = $drop.Picture; png = '' } | Where-Object { $_.name -and !$script:SentPictures[$_.name] })
            foreach ($one in $wants) { $file = Join-Path $script:ListFolder "raid-pictures\$($one.name)"; if ((Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -le 60KB) { $one.png = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) } }
            $more = $drop.Line.Length + $drop.Popup.Length + ($wants | ForEach-Object { $_.png.Length } | Measure-Object -Sum).Sum
            if ($lines.Count -and $size + $more -gt 500000) { break }
            $script:Drops.RemoveAt(0); $size += $more
            if ($drop.Popup -and $drop.Popup.Length -lt 400000) { [void]$popups.Add(@{ line = $lines.Count; png = $drop.Popup }) }
            foreach ($one in $wants) { if ($one.png) { [void]$pictures.Add($one); $script:SentPictures[$one.name] = $true } }
            [void]$lines.Add($line)
        }
        [void](New-Item -ItemType Directory -Path $script:Outbox -Force)
        $name = Join-Path $script:Outbox "$([datetime]::UtcNow.Ticks)"
        [IO.File]::WriteAllText("$name.tmp", (ConvertTo-Json @{ lines = @($lines); popups = @($popups); pictures = @($pictures) } -Depth 4 -Compress), (New-Object Text.UTF8Encoding $false))
        Move-Item -LiteralPath "$name.tmp" -Destination "$name.json"
        Start-Sleep -Milliseconds 20   # so the next name is a later one
    }
    Save-Sent $script:Sent   # only now: after a power cut they go out twice, and the bot takes them once
    if ($script:OldList) { Move-Item -LiteralPath $script:OldList -Destination "$($script:OldList).old" -Force; $script:OldList = '' }
}
# Sends what waits, oldest first. $false when this PC was removed from the bot.
function Send-Deliveries {
    $files = @(Get-ChildItem -LiteralPath $script:Outbox -Filter *.json -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($old in @($files | Where-Object { $_.LastWriteTimeUtc -lt [datetime]::UtcNow.AddDays(-8) })) { Remove-Item -LiteralPath $old.FullName }   # the bot does not keep raids that long
    $files = @($files | Where-Object { Test-Path -LiteralPath $_.FullName }); $todo = @($files | Select-Object -First 60)
    if (!$todo.Count -or !$script:Linked) { $todo = @($null) }   # only says that this PC is there
    foreach ($file in $todo) {
        $body = @{ status = Get-Status }; if ($file) { $body.mail = [IO.File]::ReadAllText($file.FullName) }
        $answer = Send-Box '/pc/send' "$($script:Config.Key)" $body
        if ($answer.Code -eq 200) {
            Show-Problem ''
            if ($answer.Body.linked) { Set-Linked } else { break }
            if ($file) { Remove-Item -LiteralPath $file.FullName }
        }
        elseif ($answer.Code -eq 401) {
            if ($script:Config.Linked) { return $false }
            $script:Hello = [datetime]::MinValue; break   # the code was too old
        }
        elseif ($answer.Code -eq 413 -and $file) { Remove-Item -LiteralPath $file.FullName }   # it would never fit
        else { Show-Problem "The mailbox does not answer. Your raids are kept here until it does. ($($answer.Code) $($answer.Error))"; break }
        Read-Drops
    }
    return $true
}

# A click into a console window selects text and stops the program at its next line until a key is pressed. Turn that off here.
function Disable-WindowSelect {
    try {
        $console = Add-Type -PassThru -Name LinkConsole -Namespace RaidLink -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);'
        $keys = $console::GetStdHandle(-10); $mode = [uint32]0
        if ($console::GetConsoleMode($keys, [ref]$mode)) { [void]$console::SetConsoleMode($keys, (($mode -bor 0x80) -band (-bnot 0x40))) }
    } catch { }
}

# Why this PC's games are read already, or ''. With two readers every raid would count twice.
function Find-OtherReader($processes) {
    foreach ($one in @($processes)) {
        if (!$one -or $one.ProcessId -eq $PID) { continue }
        if ("$($one.CommandLine)" -match '-File\s+"?[^"]*\\RaidLink\.ps1') { return 'Raid Link is already running in another window. Leave that one open.' }
        if ("$($one.CommandLine)" -match '-File\s+"?[^"]*\\PriceBot\.ps1') { return "@$($script:Config.Bot) runs on this PC and reads these games already. Just send it /raids." }
    }
    return ''
}

function Initialize-RaidLink {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    [Net.ServicePointManager]::Expect100Continue = $false
    Add-Type -AssemblyName System.Net.Http, System.Drawing
    $script:Http = New-Object Net.Http.HttpClient; $script:Http.Timeout = [TimeSpan]::FromSeconds(20)
    [void]$script:Http.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', 'RaidLink/1')
    if (!('RaidWatch' -as [type])) { Add-Type -Path "$PSScriptRoot\RaidReader.cs", "$PSScriptRoot\RaidWatch.cs" -ReferencedAssemblies System.Drawing, System.Core }
}

# The manager's button stops it. What was won in the last seconds is still saved, and sent when the mailbox can be reached.
function Complete-RaidLink {
    Write-Line 'Stopping...'
    [RaidWatch]::Stop(); Read-Drops -All; Save-Delivery
    if ($script:Linked -and !$script:Problem) { [void](Send-Deliveries) }
}

function Start-RaidLink {
    $script:Config = Read-Settings $ConfigPath "$PSScriptRoot\raid-link.json"
    if (!$script:Config.Address) { Write-Line 'A file of Raid Link is missing. Unzip the whole folder first, or ask for a new one.'; return 2 }
    [void](New-Item -ItemType Directory -Path $script:Folder -Force)
    # RaidView.ps1 in the manager finds both by these names: whether this runs, and how to stop it
    $id = "RaidLink-$([BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($ConfigPath.ToLowerInvariant()))).Replace('-', ''))"
    $script:Stop = New-Object Threading.EventWaitHandle $false, 'ManualReset', "$id-stop"
    $script:Lock = New-Object Threading.Mutex $false, $id
    $free = try { $script:Lock.WaitOne(0) } catch { $true }   # the last one was closed without letting go
    $other = if (!$free) { 'Raid Link is already running in another window. Leave that one open.' }
        elseif (!$Quiet) { Find-OtherReader (Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue) }
    if ($other) { Write-Line $other; return 5 }
    [void]$script:Stop.Reset()
    Disable-WindowSelect; Initialize-RaidLink
    Update-Accounts ([datetime]::UtcNow); Update-List
    Write-Line 'Watching the open games for raid rewards. Keep them open, not minimized: a minimized game cannot be read.'
    if (!$script:ManagerPath) { Write-Line 'I do not see your Roblox manager yet. Open it, so I know which game is which account.' }
    $next = [datetime]::MinValue; $start = [datetime]::UtcNow; $asked = $false
    while ($true) {
        $now = [datetime]::UtcNow
        Update-Accounts $now; Update-List; Read-Drops
        if ($now -ge $next) {
            if ($asked) { Save-Delivery }   # the first answer of the mailbox says whether this PC's clock is right
            if (!$script:Linked -and !$script:Config.Linked -and ($now - $script:Hello).TotalMinutes -ge 10) { if (!(Send-Hello)) { return 3 } }
            if ($script:Hello -gt [datetime]::MinValue -or $script:Config.Linked) {
                if (!(Send-Deliveries)) {
                    Save-Setting 'Key' ''; Save-Setting 'Linked' $false; Save-Sent ''   # the bot forgot them, so the next link sends them again
                    Write-Line 'This PC was removed in the bot, so I stopped sending. Start me again to link it again.'; return 4
                }
            }
            $next = [datetime]::UtcNow.AddSeconds($(if ($script:Linked -or $script:Config.Linked -or ($now - $start).TotalMinutes -gt 10) { $SendSeconds } else { [Math]::Min(4, $SendSeconds) }))   # somebody is waiting for the link
            if (!$asked -or $script:Behind) { $asked = $true; $next = [datetime]::MinValue }
        }
        if ($script:Stop.WaitOne(500)) { Complete-RaidLink; return 0 }
    }
}

if ($MyInvocation.InvocationName -ne '.') { exit (Start-RaidLink) }
