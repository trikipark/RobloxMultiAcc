# Frozen games: a client whose window has stopped answering Windows ("Not responding").
# Roblox writes nothing to its log then, so the disconnect check cannot see it. $st is the client's entry in $script:Logs.
$script:FrozenAfterSec = 60   # loading a place can freeze a window for a while, so wait this long before closing it
$script:FrozenMinTicks = 20   # and see it frozen this many times: ticks stop while a macro runs or the PC sleeps

# Called every tick with what Windows says about the window right now. One answer from the game starts the count again.
function Update-Frozen($st, [bool]$hung, $now) {
    if (-not $hung) { $st.HungSince = $null; $st.HungTicks = 0; $st.FrozenLogged = $false; return }
    if (-not $st.HungSince) { $st.HungSince = $now }
    $st.HungTicks = [int]$st.HungTicks + 1
}

# Not answering right now. Macros leave such a window alone.
function Test-Hung($st) { [int]$st.HungTicks -gt 0 }

# Frozen for good, as far as anyone can tell.
function Test-Frozen($st, $now) {
    (Test-Hung $st) -and $st.HungTicks -ge $script:FrozenMinTicks -and ($now - $st.HungSince).TotalSeconds -ge $script:FrozenAfterSec
}

# Why a linked game should be closed so it can rejoin, or $null to leave it alone.
function Get-CloseReason($st, $now) {
    if (-not $st -or $st.Killed) { return $null }
    if ($st.Reason -and ($now - $st.At).TotalSeconds -ge 8) { return "was disconnected ($($st.Reason))" }
    if (Test-Frozen $st $now) { return "is frozen (no response for $([int]($now - $st.HungSince).TotalSeconds) s)" }
    return $null
}
