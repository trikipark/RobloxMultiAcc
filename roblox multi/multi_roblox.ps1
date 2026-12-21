# Multi-instance Roblox helper.
# Roblox allows only one client because the first one grabs a named mutex. This script grabs it FIRST and holds it,
# so every client you launch afterwards can start. It does not touch, inject into, or modify Roblox in any way.
#
# Usage: close ALL Roblox windows (also the Roblox tray icon), run this script, leave the window open,
#        then launch each account from its own browser profile. Close this window to go back to normal.

$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'ROBLOX_singletonMutex', [ref]$created)
if (-not $created) {
    Write-Host "Roblox is already running and owns the lock. Close every Roblox window/tray icon first, then rerun." -ForegroundColor Red
    Read-Host "Press Enter to exit"
    return
}
Write-Host "Multi-Roblox active. Launch your accounts now. Leave this window open." -ForegroundColor Green
$seen = @{}
try {
    while ($true) {
        $procs = Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            if (-not $seen.ContainsKey($p.Id)) {
                $seen[$p.Id] = $true
                # Background clients at lower priority so your main PC stays responsive. Ignored if Roblox blocks it.
                try { $p.PriorityClass = 'BelowNormal' } catch {}
            }
        }
        $mb = [int](($procs | Measure-Object WorkingSet64 -Sum).Sum / 1MB)
        $free = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1)
        Write-Host ("`r{0} client(s) | Roblox RAM {1} MB | Free RAM {2} GB   " -f @($procs).Count, $mb, $free) -NoNewline
        if ($free -lt 3) { Write-Host "`nLow RAM - do not open more clients." -ForegroundColor Yellow }
        Start-Sleep -Seconds 5
    }
} finally {
    $mutex.ReleaseMutex(); $mutex.Dispose()
}
