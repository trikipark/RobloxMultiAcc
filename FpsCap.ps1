# Per-account FPS cap.
# Roblox keeps one "Maximum Frame Rate" setting for all clients, in GlobalBasicSettings_13.xml, and a client reads it when it
# starts. Accounts launch one at a time, so holding that account's cap in the file while its client starts gives each client
# its own cap. $script:FpsOriginal remembers your own setting so it can be put back.
$script:FpsPath     = Join-Path $env:LOCALAPPDATA 'Roblox\GlobalBasicSettings_13.xml'
$script:FpsChoices  = @(0, 15, 30, 45, 60, 120, 144, 240)   # 0 = no cap of its own (your Roblox setting)
$script:FpsPattern  = '(<int name="FramerateCap">)(-?\d+)(</int>)'
$script:FpsOriginal = $null
$script:FpsFails    = 0

function Get-FpsCap($value) {
    $n = $value -as [int]
    if ($script:FpsChoices -contains $n) { $n } else { 0 }
}

# The settings file, or $null if it is missing, has no such value in it, or a client is halfway through writing it.
function Read-RobloxFile($pattern) {
    try {
        $text = [IO.File]::ReadAllText($script:FpsPath)
        if ($text -match $pattern -and $text.TrimEnd().EndsWith('</roblox>')) { return $text }
    } catch { }
    return $null
}

function Read-FpsSetting {
    $text = Read-RobloxFile $script:FpsPattern
    if ($text) { return [int][regex]::Match($text, $script:FpsPattern).Groups[2].Value }
    return $null
}

# Changes only the value the pattern finds. The file is swapped in one step, so a client that is starting never reads a
# half-written one.
function Write-RobloxSetting($pattern, $value) {
    $text = Read-RobloxFile $pattern
    if (-not $text) { return $false }
    $new = [regex]::Replace($text, $pattern, ('${1}' + $value + '${3}'))
    if ($new -ceq $text) { return $true }
    $tmp = "$($script:FpsPath).manager.tmp"
    try {
        [IO.File]::WriteAllText($tmp, $new, (New-Object Text.UTF8Encoding $false))
        [IO.File]::Replace($tmp, $script:FpsPath, [NullString]::Value)
        return $true
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        return $false
    }
}

function Write-FpsSetting($value) { Write-RobloxSetting $script:FpsPattern ([int]$value) }

function Test-AnyFpsCap { @($script:Accounts | Where-Object { Get-FpsCap $_.Fps }).Count -gt 0 }

# Puts your own setting back. It is forgotten only once no account has a cap and no client is left that could write one back.
function Restore-FpsCap {
    if ($null -eq $script:FpsOriginal) { return }
    if (-not (Write-FpsSetting $script:FpsOriginal)) { return }
    if (-not (Test-AnyFpsCap) -and -not (Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)) { $script:FpsOriginal = $null; Save-Config }
}

# Puts an account's cap (or your own setting, if it has none) in the file, ready for its client to read.
function Set-ClientFpsCap($acct) {
    if (-not $acct) { return }
    if (-not (Test-AnyFpsCap)) { Restore-FpsCap; return }
    $cap = Get-FpsCap $acct.Fps
    $current = Read-FpsSetting
    $ok = $null -ne $current
    if ($ok) {
        if ($null -eq $script:FpsOriginal) { $script:FpsOriginal = $current; Save-Config }
        $ok = Write-FpsSetting $(if ($cap) { $cap } else { $script:FpsOriginal })
    }
    if ($ok) { $script:FpsFails = 0; return }
    # One miss can just be a client saving the file at that moment; the next tick tries again.
    $script:FpsFails++
    if ($script:FpsFails -eq 3) {
        Write-Log "Warning: could not set the FPS cap in $($script:FpsPath). Start Roblox once so the file exists, and check it is not read-only."
    }
}

# Every tick. Running clients save this file too, with their own cap, so the launching account's cap is held in place until
# its window is open. Between launches your own setting is kept there, for Roblox windows you open yourself.
function Update-FpsCap {
    if ($Snapshot) { return }
    if ($script:Pending.Count) { Set-ClientFpsCap (Find-Account $script:Pending[0].Name) }
    elseif ((Get-Date) -ge $script:LaunchAfter) { Restore-FpsCap }
}
