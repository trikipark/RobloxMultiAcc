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
    function Add-Drop([string]$item, [string]$rarity, [bool]$salvaged) { $fresh.Enqueue((New-Object RaidDrop -Property @{ Popup = $popup; Reward = (New-Object RaidReward -Property @{ At = [datetime]::UtcNow; Account = 'alpha'; Boss = 'Owl Empress'; Level = 'Abyss'; Item = $item; Rarity = $rarity; Salvaged = $salvaged; Gems = 5 }) })) }
    function Read-Deliveries { return , @(Get-ChildItem "$work\raid-link\raid-outbox\*.json" | Sort-Object Name | ForEach-Object { [IO.File]::ReadAllText($_.FullName) | ConvertFrom-Json }) }
    Add-Drop 'A' 'Legendary' $true; Add-Drop 'B' 'Secret' $false; Read-Drops; Save-Delivery; $all = Read-Deliveries
    Assert-Same 'one delivery' "$($all.Count) $(@($all[0].lines).Count) $((@($all[0].popups) | ForEach-Object { $_.line }) -join ',')" '1 2 1'
    foreach ($i in 1..40) { Add-Drop "E$i" 'Secret' $false }; Read-Drops; Save-Delivery; $all = Read-Deliveries
    Assert-Same 'many' "$($all.Count -gt 3) $((@($all | Select-Object -Skip 1) | ForEach-Object { @($_.popups).Count } | Measure-Object -Sum).Sum)" 'True 40'
    if ((Get-ChildItem "$work\raid-link\raid-outbox\*.json" | Measure-Object Length -Maximum).Maximum -gt 700000) { throw 'a delivery is bigger than the mailbox takes' }
    'Raid Link: all tests passed.'
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
