# Per-account mute.
# Works like the FPS cap (FpsCap.ps1, loaded first): Roblox keeps one master volume for all clients in the same settings file,
# and a client reads it when it starts. A muted account's client starts while that volume is 0.
# While an account is muted, a 0 in the file counts as the manager's. Any other volume is one you chose in a game, so it
# becomes the volume that is put back.
$script:VolumePattern  = '(<float name="MasterVolume">)(\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)(</float>)'
$script:VolumeOriginal = $null   # your own volume, as the text Roblox wrote
$script:MuteFails      = 0

# A saved volume as text, or $null if it is not a volume above 0.
function Get-OwnVolume($value) {
    $n = $value -as [double]
    if ($n -gt 0) { [string]$value } else { $null }
}

function Read-Volume {
    $text = Read-RobloxFile $script:VolumePattern
    if ($text) { return [regex]::Match($text, $script:VolumePattern).Groups[2].Value }
    return $null
}

function Test-AnyMute { @($script:Accounts | Where-Object { $_.Mute }).Count -gt 0 }

# Puts 0 or your own volume in the file. False if the file could not be read or changed.
function Set-RobloxMute([bool]$mute) {
    $volume = Read-Volume
    if ($null -eq $volume) { return $false }
    $own = Get-OwnVolume $volume
    if ($own -and $own -ne $script:VolumeOriginal) { $script:VolumeOriginal = $own; Save-Config }
    if ($mute) { return Write-RobloxSetting $script:VolumePattern '0' }
    if ($null -eq $script:VolumeOriginal) { return $true }   # Roblox was already at 0 before any account was muted
    return Write-RobloxSetting $script:VolumePattern $script:VolumeOriginal
}

# Puts your own volume back. It is forgotten only once no account is muted and no client is left that could write a 0 back.
function Restore-Volume {
    if ($null -eq $script:VolumeOriginal) { return }
    if (-not (Set-RobloxMute $false)) { return }
    if (-not (Test-AnyMute) -and -not (Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)) { $script:VolumeOriginal = $null; Save-Config }
}

# Gets the file ready for an account's client to read.
function Set-ClientMute($acct) {
    if (-not $acct) { return }
    if (-not (Test-AnyMute)) { Restore-Volume; return }
    if (Set-RobloxMute ([bool]$acct.Mute)) { $script:MuteFails = 0; return }
    # One miss can just be a client saving the file at that moment; the next tick tries again.
    $script:MuteFails++
    if ($script:MuteFails -eq 3) {
        Write-Log "Warning: could not set the volume in $($script:FpsPath). Start Roblox once so the file exists, and check it is not read-only."
    }
}

# Every tick, for the same reason as Update-FpsCap: running clients save this file too, with their own volume.
function Update-Mute {
    if ($Snapshot) { return }
    if ($script:Pending.Count) { Set-ClientMute (Find-Account $script:Pending[0].Name) }
    elseif ((Get-Date) -ge $script:LaunchAfter) { Restore-Volume }
}
