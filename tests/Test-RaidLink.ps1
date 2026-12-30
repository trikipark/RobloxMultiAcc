# Offline test of Raid Link: which bot it links to, when it does not start, and what it packs for the bot. It sends nothing and reads no game.
$ErrorActionPreference = 'Stop'
$work = Join-Path ([IO.Path]::GetTempPath()) "LinkTest-$([guid]::NewGuid().ToString('N'))"; [void](New-Item -ItemType Directory -Path "$work\raid-link", "$work\manager")
$repo = Split-Path -Parent $PSScriptRoot
. "$repo\RaidLink.ps1" -ConfigPath "$work\raid-link\config.raidlink.json"
function Assert-Same($what, $got, $expected) { if ("$got" -cne "$expected") { throw "$what`: expected [$expected] but got [$got]" } }
function Write-Line([string]$text) { }
try {
    # ---- the files that come with the manager
    $bot = Get-Content -LiteralPath "$repo\raid-link.json" -Raw | ConvertFrom-Json
    Assert-Same 'which bot' "$($bot.Address -match '^https://[\w.-]+$') $($bot.JoinKey -match '^[0-9a-f]{64}$') $($bot.Bot)" 'True True myPixelPricesBot'
    Assert-Same 'the manager starts Raid Link' ([IO.File]::ReadAllText("$repo\MultiRoblox.ps1") -match "PSScriptRoot 'Raid Link\.bat'") 'True'
    if (Test-Path -LiteralPath "$repo\.git") { Push-Location $repo; try { Assert-Same 'git ignores this PC''s key' "$(& git check-ignore 'raid-link/config.raidlink.json')" 'raid-link/config.raidlink.json' } finally { Pop-Location } }

    # ---- settings: an update can name another mailbox, and this PC stays linked
    [IO.File]::WriteAllText("$work\bot.json", '{"Address":"https://new.example","JoinKey":"join","Bot":"pretend_bot"}')
    $script:Config = Read-Settings $ConfigPath "$work\bot.json"; Assert-Same 'first start' "$($script:Config.Address) $($script:Config.Key)" 'https://new.example '
    Save-Setting 'Key' 'mine'; Save-Setting 'Address' 'https://old.example'
    $again = Read-Settings $ConfigPath "$work\bot.json"; Assert-Same 'after an update' "$($again.Address) $($again.Key)" 'https://new.example mine'
    Assert-Same 'Raid Link.zip has it all in one file' (Read-Settings $ConfigPath "$work\none.json").Address 'https://old.example'
    Assert-Same 'nothing there' (Read-Settings "$work\none.json" "$work\none.json").Address ''

    # ---- never two that read the same games
    function New-Process([string]$line, [int]$id = 1) { return [pscustomobject]@{ ProcessId = $id; CommandLine = $line } }
    Assert-Same 'nothing else runs' (Find-OtherReader @((New-Process 'powershell -File "C:\a b\MultiRoblox.ps1"'), (New-Process 'powershell -File "C:\a b\RaidLink.ps1"' $PID), (New-Process ''), $null)) ''
    Assert-Same 'another copy' (Find-OtherReader (New-Process 'powershell.exe  -NoProfile -File "C:\a b\Raid Link\RaidLink.ps1"')).StartsWith('Raid Link is already running') 'True'
    Assert-Same 'the bot itself' (Find-OtherReader (New-Process 'powershell.exe -File C:\app\PriceBot.ps1')) '@pretend_bot runs on this PC and reads these games already. Just send it /raids.'

    # ---- the manager's settings, also when they are in another folder
    [IO.File]::WriteAllText("$work\manager\MultiRoblox.ps1", '')
    Assert-Same 'its settings' (Get-ManagerConfig "$work\manager") "$work\manager\config.json"
    [IO.File]::WriteAllText("$work\manager\config.path.json", '{"Path":"../other/config.json"}')
    Assert-Same 'its settings somewhere else' (Get-ManagerConfig "$work\manager") "$work\other\config.json"

    # ---- packing: only a rare item takes its popup along, and big ones are cut in parts
    Initialize-RaidLink
    $fresh = [RaidWatch].GetField('Fresh', [Reflection.BindingFlags]'NonPublic, Static').GetValue($null); $popup = [IO.File]::ReadAllBytes("$PSScriptRoot\raid-popups\popup04.png")
    function Add-Drop([string]$item, [string]$rarity, [bool]$salvaged, [int]$ago = 10) {   # as the watcher does: a line in the list, and then its popup
        $reward = New-Object RaidReward -Property @{ At = [datetime]::UtcNow.AddSeconds(-$ago); Account = 'alpha'; Boss = 'Owl Empress'; Level = 'Abyss'; Item = $item; Rarity = $rarity; Salvaged = $salvaged; Gems = 5 }
        [RaidLog]::Add($reward); $fresh.Enqueue((New-Object RaidDrop -Property @{ Popup = $popup; Reward = $reward }))
    }
    # which manager, and so which list: the one that is open, first its own copy and then the one it knows
    $script:Config = [pscustomobject]@{ Key = 'mine'; Manager = "$work\manager" }; $repoOpen = New-Process "powershell -File `"$repo\MultiRoblox.ps1`""
    Assert-Same 'its own copy' (Find-ManagerFolder @((New-Process 'powershell -File C:\x\MultiRoblox.ps1'), $repoOpen)) $repo
    Assert-Same 'the one it knows' (Find-ManagerFolder @((New-Process 'powershell -File C:\x\MultiRoblox.ps1'), (New-Process "powershell -File `"$work\manager\MultiRoblox.ps1`""))) "$work\manager"
    Assert-Same 'another one' (Find-ManagerFolder (New-Process 'powershell -File C:\x\MultiRoblox.ps1')) 'C:\x'
    Assert-Same 'none is open' (Find-ManagerFolder $null) "$work\manager"
    Remove-Item -LiteralPath "$work\manager\config.path.json"; $script:ManagerFolder = "$work\manager"; $script:ManagerPath = Get-ManagerConfig $script:ManagerFolder
    Assert-Same 'a manager without the tab' (Get-ListFolder) "$work\raid-link"
    [IO.File]::WriteAllText("$work\manager\RaidView.ps1", ''); Assert-Same 'the manager''s list' (Get-ListFolder) "$work\manager"
    $script:ManagerPath = ''; Assert-Same 'no manager' (Get-ListFolder) "$work\raid-link"

    $ListFolder = "$work\manager"; [RaidLog]::LoadReadOnly("$ListFolder\raid-rewards.txt", [datetime]::UtcNow.AddDays(-8))
    function Read-Deliveries { return , @(Get-ChildItem "$work\raid-link\raid-outbox\*.json" | Sort-Object Name | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json }) }
    Add-Drop 'A' 'Legendary' $true; Add-Drop 'B' 'Secret' $false; Read-Drops; Save-Delivery; $all = Read-Deliveries
    Assert-Same 'one delivery' "$($all.Count) $(@($all[0].lines).Count) $((@($all[0].popups) | ForEach-Object { $_.line }) -join ',')" '1 2 1'
    foreach ($i in 1..40) { Add-Drop "E$i" 'Secret' $false }; Read-Drops; Save-Delivery; $all = Read-Deliveries
    Assert-Same 'many' "$($all.Count -gt 3) $((@($all | Select-Object -Skip 1) | ForEach-Object { @($_.popups).Count } | Measure-Object -Sum).Sum)" 'True 40'
    Add-Drop 'Young' 'Legendary' $true 0; Read-Drops; Assert-Same 'its popup may still come' $script:Drops.Count 0
    Read-Drops -All; Assert-Same 'at the end it does not wait' $script:Drops.Count 1; Save-Delivery
    if ((Get-ChildItem "$work\raid-link\raid-outbox\*.json" | Measure-Object Length -Maximum).Maximum -gt 700000) { throw 'a delivery is bigger than the mailbox takes' }

    # ---- the next start sends only what came behind the last line that was sent, also when that line is too old to be in the list
    function Get-Waiting { $script:Drops.Clear(); Read-Drops -All; $items = @($script:Drops | ForEach-Object { $_.Reward.Item }); $script:Drops.Clear(); return $items -join ',' }
    function New-Line([string]$item, [double]$hoursAgo, [string]$account = 'alpha', [string]$problem = '') { return [RaidLog]::Write((New-Object RaidReward -Property @{ At = [datetime]::UtcNow.AddHours(-$hoursAgo); Account = $account; Boss = 'Siege Golem'; Level = 'Abyss'; Item = $item; Rarity = 'Legendary'; Salvaged = $true; Gems = 5; Problem = $problem })) }
    $list = "$ListFolder\raid-rewards.txt"; $sentFile = "$work\raid-link\raid-sent.txt"
    Assert-Same 'the last line is kept' ([IO.File]::ReadAllText($sentFile)) ([RaidLog]::LastLine)
    [IO.File]::AppendAllText($list, "$(New-Line 'While closed' 0.01)`r`n"); Open-List; Assert-Same 'what the manager saw meanwhile' (Get-Waiting) 'While closed'
    [IO.File]::WriteAllLines($list, [string[]]@((New-Line 'Before' 5), (New-Line 'After' 3), (New-Line 'Later' 2))); [IO.File]::WriteAllText($sentFile, (New-Line 'Gone' 4)); Open-List
    Assert-Same 'the last line is gone' (Get-Waiting) 'After,Later'
    [IO.File]::WriteAllLines($list, [string[]]@((New-Line 'Old' 175), (New-Line 'Week' 160), (New-Line 'New' 1))); Remove-Item -LiteralPath $sentFile; Open-List
    Assert-Same 'the first link sends seven days' (Get-Waiting) 'Week,New'
    Save-Sent (New-Line 'New' 1); Save-Sent ''; Open-List; Assert-Same 'linked again after it was removed in the bot' (Get-Waiting) 'Week,New'

    # ---- an update: the list that Raid Link had of its own goes into the manager's, and only what it did not have is sent
    $own = "$work\raid-link\raid-rewards.txt"; Remove-Item -LiteralPath $sentFile; $second = 1 / 3600
    [IO.File]::WriteAllLines($list, [string[]]@((New-Line 'Only manager' 9), (New-Line 'Both' 8), (New-Line 'Unclear' 7), (New-Line 'Other account' 6 'beta'), (New-Line 'No name' 5)))
    [IO.File]::WriteAllLines($own, [string[]]@((New-Line 'Both' (8 + 2 * $second)), (New-Line 'Clear' (7 - $second) 'alpha' ''), (New-Line 'Other account' 6), (New-Line 'No name' 5 'Game without an account'), (New-Line 'Only link' 4)))
    $sentBefore = [IO.File]::ReadAllLines($own)
    [void](New-Item -ItemType Directory -Path "$work\raid-link\raid-pictures" -Force); [IO.File]::WriteAllBytes("$work\raid-link\raid-pictures\X.Epic.png", $popup)
    $script:Drops.Clear(); Open-List
    Assert-Same 'one list' ((Get-Content -LiteralPath $list | ForEach-Object { $p = $_ -split "`t"; "$($p[1]):$($p[5])" }) -join ',') 'alpha:Only manager,alpha:Both,alpha:Clear,beta:Other account,alpha:Other account,Game without an account:No name,alpha:Only link'
    Assert-Same 'raids that the bot has stay as it has them' @($sentBefore | Where-Object { (Get-Content -LiteralPath $list) -cnotcontains $_ }).Count 0
    Assert-Same 'only what the bot does not have' (@($script:Drops | ForEach-Object { $_.Reward.Item }) -join ',') 'Only manager,Other account'
    Assert-Same 'the pictures too' (Test-Path -LiteralPath "$ListFolder\raid-pictures\X.Epic.png") 'True'
    $script:Drops.Clear(); Open-List; Assert-Same 'closed before it was saved: again' (@($script:Drops | ForEach-Object { $_.Reward.Item }) -join ',') 'Only manager,Other account'
    Save-Delivery; Assert-Same 'done' "$(Test-Path -LiteralPath $own) $(Test-Path -LiteralPath "$own.old") $(Get-Waiting)" 'False True '

    # ---- no manager at first, so a list of its own; then a manager is opened, and it goes on in that one's list
    [RaidWatch]::GameName = 'NoSuchGame'; [RaidWatch]::Pause = 100; $script:ManagerPath = ''; $script:ListFolder = ''; Remove-Item -LiteralPath $list, $sentFile; Update-List
    try {
        Add-Drop 'Before the manager' 'Legendary' $true; [IO.File]::WriteAllText($list, "$(New-Line 'In the manager' 1)`r`n"); $script:ManagerPath = "$work\manager\config.json"; Update-List
        Assert-Same 'goes on in the manager''s list' "$($script:ListFolder -eq "$work\manager") $([RaidWatch]::Running) $(((Get-Content -LiteralPath $list) | ForEach-Object { ($_ -split "`t")[5] }) -join ',')" 'True True In the manager,Before the manager'
        Assert-Same 'and sends what was only there' (@($script:Drops | ForEach-Object { $_.Reward.Item }) -join ',') 'In the manager'
        Assert-Same 'its own went out before' (@((Read-Deliveries)[-1].lines) -match 'Before the manager').Count 1
        Update-List; Assert-Same 'nothing changes after that' $script:Drops.Count 1
    } finally { [RaidWatch]::Stop() }
    'Raid Link: all tests passed.'
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
