# Multi Roblox Manager - GUI
#
# * Holds Roblox's singleton mutex so more than one client can run (same trick as multi_roblox.ps1).
# * Shows every running client (RAM, uptime, priority) and lets you close them.
# * Accounts: each account = a browser profile that is logged in to Roblox + a game to join.
#   "Launch" opens the game in that profile; Roblox then starts a client as usual.
# * Auto-rejoin: when a client we launched closes (crash, kick, you leave), the account is launched again.
#
# It does not inject into or modify Roblox. It does NOT touch Roblox's human-verification prompts - you still
# have to complete those yourself.
param([string]$Snapshot,   # dev/test only: saves a screenshot of the window to this path and exits
      [switch]$Minimized,  # used by "Start with Windows"
      [switch]$TileOnly)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ConfigPath = Join-Path $PSScriptRoot 'config.json'
$script:Accounts   = New-Object System.Collections.ArrayList   # hashtables: Name, Browser, Profile, Url, Rejoin
$script:Cfg        = @{ LowPriority = $true; Rejoin = $true; DelaySec = 15; MaxTries = 5; LowRamGb = 3; MinTray = $false; AutoLaunch = $false
                       RefreshSec = 12; RefreshTries = 2; CloseBrowser = $true   # no client after RefreshSec s -> press F5 in the browser window (up to RefreshTries times; 0 = off)
                       BossRush = $false }
$script:BossSteps  = New-Object System.Collections.ArrayList   # hashtables: X, Y (0..1 of the client area), Wait (ms to wait after the click)
$script:Boss       = @{ Recording = $false; Running = $false; Abort = $false; LastClick = $null; WasDown = $false }
. (Join-Path $PSScriptRoot 'BossSchedule.ps1')
$script:InTick     = $false
$script:Logs      = @{}   # client pid -> @{ Path; Pos; Reason; At; Tries; Killed }  (Roblox log watching = disconnect detection)
$script:Mutex      = $null
$script:Bindings   = @{}   # account name -> @{ Pid; At }
$script:Pending    = New-Object System.Collections.ArrayList   # @{ Name; Time; Hinted } launches waiting for a client
$script:Queue      = New-Object System.Collections.ArrayList   # @{ Name; NotBefore } accounts waiting for their turn to launch (one at a time)
$script:LaunchAfter = [datetime]::MinValue
$script:InstallerBusy = $false
$script:Due        = @{}   # account name -> datetime to (re)launch at
$script:CloseQueue = New-Object System.Collections.ArrayList   # @{ Name; Hwnd; At } browser windows to close once their game has opened
$script:Tries      = @{}   # account name -> rejoin attempts used
$script:Seen       = @{}   # pids already handled (priority applied)
$script:FreeGb     = 0.0
$script:TickCount  = 0

function RGB($hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }
$script:C = @{
    Bg = RGB '#14161b'; Panel = RGB '#1c1f26'; Row = RGB '#1c1f26'; Header = RGB '#262a33'; Sel = RGB '#2f3b5c'
    Btn = RGB '#2b303b'; BtnHot = RGB '#363c4a'; Fg = RGB '#e6e8ee'; Muted = RGB '#8b93a7'
    Accent = RGB '#5b8cff'; Green = RGB '#3ecf8e'; Red = RGB '#ff5d6c'; Amber = RGB '#f5b942'
}
$script:Font     = New-Object System.Drawing.Font('Segoe UI', 9.5)
$script:FontBold = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
$script:FontMono = New-Object System.Drawing.Font('Consolas', 9)

# ---------------------------------------------------------------- window tiling (Win32)
# Monitor work areas are read in physical pixels (per-monitor DPI aware for the duration of the call), then windows are moved there.
if (-not ('Tiler' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class Tiler {
    delegate bool EnumWindowsProc(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc cb, IntPtr p);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern int GetClassName(IntPtr h, StringBuilder sb, int max);
    [DllImport("user32.dll")] static extern int GetWindowTextLength(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    // Visible top-level windows of a Chromium browser (process name e.g. "brave"), topmost first.
    public static long[] GetBrowserWindows(string procName) {
        List<long> list = new List<long>();
        Dictionary<uint, bool> match = new Dictionary<uint, bool>();
        EnumWindows(delegate(IntPtr h, IntPtr p) {
            if (!IsWindowVisible(h) || GetWindowTextLength(h) == 0) return true;
            StringBuilder cls = new StringBuilder(64); GetClassName(h, cls, 64);
            if (cls.ToString() != "Chrome_WidgetWin_1") return true;
            uint pid; GetWindowThreadProcessId(h, out pid);
            bool ok;
            if (!match.TryGetValue(pid, out ok)) {
                try { ok = string.Equals(Process.GetProcessById((int)pid).ProcessName, procName, StringComparison.OrdinalIgnoreCase); } catch { ok = false; }
                match[pid] = ok;
            }
            if (ok) list.Add(h.ToInt64());
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder sb, int max);
    // Title of a window, or null if the window no longer exists.
    public static string GetTitle(long hwnd) {
        IntPtr h = new IntPtr(hwnd);
        if (!IsWindow(h)) return null;
        StringBuilder sb = new StringBuilder(512); GetWindowText(h, sb, 512); return sb.ToString();
    }
    // Asks one browser window to close (WM_CLOSE, same as clicking its X). The browser's other windows stay open.
    public static bool Close(long hwnd) {
        IntPtr h = new IntPtr(hwnd);
        return IsWindow(h) && PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero);
    }
    // Brings the window to the front and presses F5 (the "refresh the page" fix). False if the window is gone or would not take focus.
    public static bool Refresh(long hwnd) {
        IntPtr h = new IntPtr(hwnd);
        if (!IsWindow(h)) return false;
        if (IsIconic(h)) ShowWindow(h, 9);
        keybd_event(0x12, 0, 0, UIntPtr.Zero);            // tap ALT so Windows lets us take the foreground
        SetForegroundWindow(h);
        keybd_event(0x12, 0, 2, UIntPtr.Zero);
        Thread.Sleep(250);
        if (GetForegroundWindow() != h) return false;     // never send F5 to some other app
        keybd_event(0x74, 0, 0, UIntPtr.Zero);            // F5 down
        keybd_event(0x74, 0, 2, UIntPtr.Zero);            // F5 up
        return true;
    }
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public int dwFlags; }
    delegate bool MonitorEnumProc(IntPtr h, IntPtr hdc, ref RECT r, IntPtr d);
    [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc cb, IntPtr d);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr h, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref POINT p);
    [DllImport("user32.dll")] static extern bool ScreenToClient(IntPtr h, ref POINT p);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    // ---- Boss Rush helpers
    public static long Foreground() { return GetForegroundWindow().ToInt64(); }
    public static bool IsForeground(long hwnd) { return GetForegroundWindow() == new IntPtr(hwnd); }
    public static uint ProcessIdOf(long hwnd) { uint id; GetWindowThreadProcessId(new IntPtr(hwnd), out id); return id; }
    public static bool KeyDown(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }
    // Brings a window to the front. False if it is gone or would not take focus.
    public static bool Focus(long hwnd) {
        IntPtr h = new IntPtr(hwnd);
        if (!IsWindow(h)) return false;
        if (IsIconic(h)) ShowWindow(h, 9);
        keybd_event(0x12, 0, 0, UIntPtr.Zero);            // tap ALT so Windows lets us take the foreground
        SetForegroundWindow(h);
        keybd_event(0x12, 0, 2, UIntPtr.Zero);
        Thread.Sleep(250);
        return GetForegroundWindow() == h;
    }
    // Where the cursor is inside a window's client area, as fractions { x, y } of its width / height. Null if it is outside.
    public static double[] CursorRatio(long hwnd) {
        IntPtr h = new IntPtr(hwnd);
        if (!IsWindow(h)) return null;
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try {
            POINT p = new POINT(); RECT r = new RECT();
            if (!GetCursorPos(out p)) return null;
            if (!GetClientRect(h, out r)) return null;
            if (!ScreenToClient(h, ref p)) return null;
            int w = r.R - r.L, ht = r.B - r.T;
            if (w <= 0 || ht <= 0 || p.X < 0 || p.Y < 0 || p.X >= w || p.Y >= ht) return null;
            return new double[] { (double)p.X / w, (double)p.Y / ht };
        } finally { if (old != IntPtr.Zero) SetThreadDpiAwarenessContext(old); }
    }
    // Left-clicks at a fraction (0..1) of a window's client area, so it still works after the window is moved or resized.
    public static bool ClickRatio(long hwnd, double fx, double fy) {
        IntPtr h = new IntPtr(hwnd);
        if (!IsWindow(h)) return false;
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try {
            RECT r = new RECT();
            if (!GetClientRect(h, out r)) return false;
            POINT p = new POINT();
            p.X = (int)Math.Round(fx * (r.R - r.L)); p.Y = (int)Math.Round(fy * (r.B - r.T));
            if (!ClientToScreen(h, ref p)) return false;
            SetCursorPos(p.X - 3, p.Y - 3); Thread.Sleep(40);   // small nudge so the game registers the hover
            SetCursorPos(p.X, p.Y); Thread.Sleep(60);
            mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(60);   // left down
            mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);                     // left up
            return true;
        } finally { if (old != IntPtr.Zero) SetThreadDpiAwarenessContext(old); }
    }
    // each item: left, top, right, bottom of the work area, isPrimary (1/0)
    public static int[][] GetMonitors() {
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try {
            List<int[]> list = new List<int[]>();
            MonitorEnumProc cb = delegate(IntPtr h, IntPtr hdc, ref RECT r, IntPtr d) {
                MONITORINFO mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
                if (GetMonitorInfo(h, ref mi)) list.Add(new int[] { mi.rcWork.L, mi.rcWork.T, mi.rcWork.R, mi.rcWork.B, (mi.dwFlags & 1) });
                return true;
            };
            EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero);
            return list.ToArray();
        } finally { if (old != IntPtr.Zero) SetThreadDpiAwarenessContext(old); }
    }
    public static void Place(IntPtr hwnd, int x, int y, int w, int h, bool bringForward) {
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try {
            if (IsIconic(hwnd) || IsZoomed(hwnd)) ShowWindow(hwnd, 9);          // SW_RESTORE
            uint flags = 0x0010 | 0x0040; // NOACTIVATE | SHOWWINDOW
            if (!bringForward) flags |= 0x0004; // NOZORDER; otherwise use HWND_TOP
            if (!SetWindowPos(hwnd, IntPtr.Zero, x, y, w, h, flags)) throw new InvalidOperationException("Could not tile Roblox window " + hwnd);
        } finally { if (old != IntPtr.Zero) SetThreadDpiAwarenessContext(old); }
    }
}
'@
}

# ---------------------------------------------------------------- start with Windows
$script:RunKey  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$script:RunName = 'MultiRobloxManager'
function Get-Autostart { try { $null -ne (Get-ItemProperty -Path $script:RunKey -Name $script:RunName -ErrorAction Stop).$($script:RunName) } catch { $false } }
function Get-AutostartCommand { 'powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Minimized' -f $PSCommandPath }
function Set-Autostart($on) {
    if ($on) { Set-ItemProperty -Path $script:RunKey -Name $script:RunName -Value (Get-AutostartCommand) }
    else { Remove-ItemProperty -Path $script:RunKey -Name $script:RunName -ErrorAction SilentlyContinue }
}

function New-AppIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAlias'
    $g.FillEllipse((New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml('#5b8cff'))), 1, 1, 30, 30)
    $sf = New-Object System.Drawing.StringFormat; $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $g.DrawString('M', (New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold)), [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
    $g.Dispose()
    [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

# ---------------------------------------------------------------- config
function Import-Config {
    if (-not (Test-Path $script:ConfigPath)) { return }
    try {
        $j = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
        foreach ($k in 'LowPriority', 'Rejoin', 'DelaySec', 'MaxTries', 'LowRamGb', 'MinTray', 'AutoLaunch', 'RefreshSec', 'RefreshTries', 'CloseBrowser', 'BossRush') { if ($null -ne $j.$k) { $script:Cfg[$k] = $j.$k } }
        # Old versions used BossRush for hourly replay of recorded clicks.
        if ($null -eq $j.BossNext) { $script:Cfg.BossRush = $false }
        Import-BossDeadlines $j.BossNext ([datetime]::UtcNow)
        foreach ($s in @($j.BossSteps)) {
            if ($s -and $null -ne $s.X -and $null -ne $s.Y) { [void]$script:BossSteps.Add(@{ X = [double]$s.X; Y = [double]$s.Y; Wait = [int]$s.Wait }) }
        }
        foreach ($a in @($j.Accounts)) {
            if ($a) {
                $prof = [string]$a.Profile
                $real = Resolve-ProfileFolder ([string]$a.Browser) $prof   # fixes accounts saved with a display name like "roblox 3"
                if ($real) { $prof = $real }
                [void]$script:Accounts.Add(@{ Name = [string]$a.Name; Browser = [string]$a.Browser; Profile = $prof
                                              Url = [string]$a.Url; Rejoin = [bool]$a.Rejoin; Delay = [int]$a.Delay; Raid = Get-RaidIndex $a.Raid })
            }
        }
    } catch { }
}

function Save-Config {
    if ($Snapshot) { return }
    $o = @{ LowPriority = [bool]$script:chkPrio.Checked; Rejoin = [bool]$script:chkRejoin.Checked
            DelaySec = [int]$script:numDelay.Value; MaxTries = [int]$script:numMax.Value
            LowRamGb = $script:Cfg.LowRamGb; RefreshSec = $script:Cfg.RefreshSec; RefreshTries = $script:Cfg.RefreshTries; CloseBrowser = [bool]$script:chkClose.Checked; MinTray = [bool]$script:chkTray.Checked; AutoLaunch = [bool]$script:chkAuto.Checked
            BossRush = [bool]$script:chkBoss.Checked; BossNext = $script:BossNext; BossSteps = @($script:BossSteps)
            Accounts = @($script:Accounts) }
    $o | ConvertTo-Json -Depth 5 | Set-Content -Path $script:ConfigPath -Encoding UTF8
}

# ---------------------------------------------------------------- helpers
function Write-Log($msg) {
    if ($TileOnly) { Write-Host $msg; return }
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg
    $script:txtLog.AppendText($line + "`r`n")
    if ($script:txtLog.TextLength -gt 20000) { $script:txtLog.Text = $script:txtLog.Text.Substring(10000) }
}

function Get-StartTime($p) { try { $p.StartTime } catch { $null } }

function Find-Account($name) { $script:Accounts | Where-Object { $_.Name -eq $name } | Select-Object -First 1 }

function ConvertTo-GameUrl($text) {
    $t = "$text".Trim()
    if ($t -match '^\d+$') { return "https://www.roblox.com/games/start?placeId=$t" }
    if ($t -match '^https://(www\.)?roblox\.com/\S*$') { return $t }
    return $null
}

function Get-BrowserPath($browser) {
    $pf86 = ${env:ProgramFiles(x86)}
    $list = switch ($browser) {
        'Edge'  { @("$pf86\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") }
        'Brave' { @("$env:ProgramFiles\BraveSoftware\Brave-Browser\Application\brave.exe", "$pf86\BraveSoftware\Brave-Browser\Application\brave.exe",
                    "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\Application\brave.exe") }
        default { @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "$pf86\Google\Chrome\Application\chrome.exe",
                    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe") }
    }
    $list | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}

function Get-UserDataDir($browser) {
    switch ($browser) {
        'Edge'  { "$env:LOCALAPPDATA\Microsoft\Edge\User Data" }
        'Brave' { "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data" }
        default { "$env:LOCALAPPDATA\Google\Chrome\User Data" }
    }
}

# Real profiles of a browser, read from its 'Local State' file: Folder (what --profile-directory needs) + Display (what you see in the browser)
function Get-BrowserProfiles($browser) {
    $out = @()
    $ls = Join-Path (Get-UserDataDir $browser) 'Local State'
    if (Test-Path $ls) {
        try {
            $j = Get-Content $ls -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.profile.info_cache.PSObject.Properties) { $out += [pscustomobject]@{ Folder = $p.Name; Display = [string]$p.Value.name } }
        } catch { }
    }
    $out
}

# Accepts a folder name ("Profile 2") or the display name ("roblox 3"); returns the real folder name, or $null if there is no such profile.
function Resolve-ProfileFolder($browser, $text) {
    $profiles = @(Get-BrowserProfiles $browser); $t = "$text".Trim()
    $m = $profiles | Where-Object { $_.Folder -ieq $t } | Select-Object -First 1
    if ($m) { return $m.Folder }
    $m = @($profiles | Where-Object { $_.Display -ieq $t })
    if ($m.Count -eq 1) { return $m[0].Folder }
    return $null
}

function Start-Account($acct) {
    $path = Get-BrowserPath $acct.Browser
    if (-not $path) { Write-Log "'$($acct.Name)': $($acct.Browser) was not found on this PC."; return }
    # never pass an unknown profile name to the browser: it would silently create a brand-new profile
    $folder = Resolve-ProfileFolder $acct.Browser $acct.Profile
    if (-not $folder) {
        $have = (@(Get-BrowserProfiles $acct.Browser) | ForEach-Object { "$($_.Display) [$($_.Folder)]" }) -join ', '
        Write-Log "'$($acct.Name)': $($acct.Browser) has no profile '$($acct.Profile)', so nothing was launched. Edit the account and pick one. Available: $have"
        return
    }
    if ($folder -ne $acct.Profile) { $acct.Profile = $folder; Save-Config }
    if (-not $script:Mutex) { Write-Log "Warning: the multi-instance lock is OFF - a second client will probably refuse to start." }
    if ($script:FreeGb -gt 0 -and $script:FreeGb -lt $script:Cfg.LowRamGb) { Write-Log "Warning: free RAM is low ($($script:FreeGb) GB)." }
    # --new-window: every launch gets its own window that comes to the front (browsers can suppress the "Open Roblox?" hand-off in background tabs)
    $proc = [IO.Path]::GetFileNameWithoutExtension($path)
    $before = @([Tiler]::GetBrowserWindows($proc))   # so the new window can be recognised later, for the refresh fix
    Start-Process -FilePath $path -ArgumentList @("--profile-directory=`"$folder`"", '--new-window', $acct.Url) | Out-Null
    [void]$script:Pending.Add(@{ Name = $acct.Name; Time = Get-Date; Hinted = $false; Proc = $proc; Before = $before; Hwnd = [long]0; Refreshes = 0 })
    Write-Log "Launching '$($acct.Name)' in $($acct.Browser) (profile folder $folder). If the browser asks to open Roblox, allow it."
}

# Finds the browser window a launch opened: the topmost browser window that did not exist before the launch and that no other launch has claimed.
function Resolve-PendingWindow($pend) {
    if ($pend.Hwnd) { return }
    $claimed = @(@($script:Pending | ForEach-Object { $_.Hwnd }) + @($script:CloseQueue | ForEach-Object { $_.Hwnd }))
    $new = @([Tiler]::GetBrowserWindows($pend.Proc) | Where-Object { ($pend.Before -notcontains $_) -and ($claimed -notcontains $_) })
    if ($new.Count) { $pend.Hwnd = [long]$new[0] }
}

# Presses F5 in the browser window a launch opened.
function Invoke-PendingRefresh($pend) {
    $pend.Refreshes++
    Resolve-PendingWindow $pend
    if (-not $pend.Hwnd) { Write-Log "'$($pend.Name)': no client yet, but its browser window was not found to refresh."; return }
    if ([Tiler]::Refresh($pend.Hwnd)) { Write-Log "'$($pend.Name)': no client yet - refreshed the page (try $($pend.Refreshes) of $($script:Cfg.RefreshTries))." }
    else { Write-Log "'$($pend.Name)': could not refresh the browser window (closed, or it would not take focus)." }
}

function Stop-AccountClient($name) {
    $script:Due.Remove($name)
    foreach ($q in @($script:Queue | Where-Object { $_.Name -eq $name })) { $script:Queue.Remove($q) }
    foreach ($p in @($script:Pending | Where-Object { $_.Name -eq $name })) { $script:Pending.Remove($p) }
    if ($script:Bindings.ContainsKey($name)) {
        $clientPid = $script:Bindings[$name].Pid
        $script:Bindings.Remove($name)
        try { Stop-Process -Id $clientPid -Force -ErrorAction Stop } catch { }
        Write-Log "Stopped '$name' (PID $clientPid)."
    }
}

# Launching needs the multi-instance lock; without it the 2nd client refuses to start.
function Assert-Lock($interactive) {
    if ($script:Mutex) { return $true }
    if (Enable-Lock) { Write-Log 'Multi-instance lock acquired.'; Update-LockUi; return $true }
    $msg = 'Roblox is already running and holds the lock, so extra clients cannot start. Close all Roblox windows (the red Multi-instance button offers to do it), then launch again.'
    Write-Log $msg
    if ($interactive) { [System.Windows.Forms.MessageBox]::Show($msg, 'Multi Roblox') | Out-Null }
    return $false
}

# Every launch goes through this queue so accounts start one at a time (see Update-Tick).
function Add-ToQueue($acct, $delaySec) {
    $n = $acct.Name
    if (@($script:Queue | Where-Object { $_.Name -eq $n }).Count -or @($script:Pending | Where-Object { $_.Name -eq $n }).Count) { return $false }
    [void]$script:Queue.Add(@{ Name = $n; NotBefore = (Get-Date).AddSeconds([math]::Max(0, [int]$delaySec)) })
    return $true
}

function Start-AllAccounts($interactive) {
    if (-not (Assert-Lock $interactive)) { return }
    $i = 0
    foreach ($a in $script:Accounts) {
        if (-not $script:Bindings.ContainsKey($a.Name)) { $script:Tries[$a.Name] = 0; if (Add-ToQueue $a ([int]$a.Delay)) { $i++ } }
    }
    if ($i) { Write-Log "Queued $i account(s). Checking startup before launching the next account." }
}

# ---------------------------------------------------------------- disconnect detection (reads Roblox's own log files)
# Each client writes %LOCALAPPDATA%\Roblox\logs\<ver>_<UTC start time>_Player_<id>_last.log. The start time in the name matches the process start.
function Find-ClientLog($p, $claimed) {
    $start = Get-StartTime $p
    $dir = Join-Path $env:LOCALAPPDATA 'Roblox\logs'
    if (-not $start -or -not (Test-Path $dir)) { return $null }
    $utc = $start.ToUniversalTime(); $best = $null; $bestD = 1e9
    foreach ($f in Get-ChildItem $dir -File -Filter '*_Player_*_last.log' -ErrorAction SilentlyContinue) {
        if ($f.Name -match 'CrashHandler' -or $claimed -contains $f.FullName) { continue }
        if ($f.Name -match '_(\d{8}T\d{6}Z)_Player_') {
            $t = [datetime]::ParseExact($Matches[1], 'yyyyMMdd\THHmmss\Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
            $d = [math]::Abs(($t - $utc).TotalSeconds)
            if ($d -lt $bestD) { $bestD = $d; $best = $f.FullName }
        }
    }
    if ($bestD -le 20) { $best } else { $null }
}

# Reads only the new bytes of a client's log. A disconnect is a "Lost connection with reason" / "Client has been disconnected with reason"
# line; a later "Connection accepted" (teleport / reconnect) cancels it.
function Read-ClientLog($st) {
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($st.Path, 'Open', 'Read', 'ReadWrite,Delete')   # Roblox keeps the file open for writing
        $len = $fs.Length
        if ($st.Pos -lt 0) { $st.Pos = [math]::Max(0, $len - 200KB) }
        if ($len -le $st.Pos) { return }
        $n = [int][math]::Min($len - $st.Pos, 2MB)
        [void]$fs.Seek($st.Pos, 'Begin')
        $buf = New-Object byte[] $n
        $read = $fs.Read($buf, 0, $n)
        $st.Pos += $read
        $text = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
        $dis = [regex]::Matches($text, '(?:Lost connection with reason\s*:|Client has been disconnected with reason\s*:)\s*(?<r>[^\r\n]+)')
        $acc = [regex]::Matches($text, 'Connection accepted from')
        $lastDis = if ($dis.Count) { $dis[$dis.Count - 1].Index } else { -1 }
        $lastAcc = if ($acc.Count) { $acc[$acc.Count - 1].Index } else { -1 }
        if ($lastDis -ge 0 -and $lastDis -gt $lastAcc) {
            $st.Reason = $dis[$dis.Count - 1].Groups['r'].Value.Trim()
            if (-not $st.At) { $st.At = Get-Date }
        } elseif ($lastAcc -ge 0 -and $lastAcc -gt $lastDis) { $st.Reason = $null; $st.At = $null }
    } catch { } finally { if ($fs) { $fs.Dispose() } }
}

# ---------------------------------------------------------------- tiling
function Update-Screens {
    $keep = $script:cmbScreen.SelectedIndex
    $script:cmbScreen.Items.Clear(); $i = 1; $primary = 0
    foreach ($m in [Tiler]::GetMonitors()) {
        $tag = if ($m[4] -eq 1) { ' (primary)'; $primary = $i - 1 } else { '' }
        [void]$script:cmbScreen.Items.Add(('Screen {0}{1}  {2}x{3}' -f $i, $tag, ($m[2] - $m[0]), ($m[3] - $m[1]))); $i++
    }
    if ($keep -ge 0 -and $keep -lt $script:cmbScreen.Items.Count) { $script:cmbScreen.SelectedIndex = $keep } elseif ($script:cmbScreen.Items.Count) { $script:cmbScreen.SelectedIndex = $primary }
}

function Invoke-Tile($procs) {
    $mons = [Tiler]::GetMonitors()
    if (-not $mons.Count) { Write-Log 'Could not read the monitor layout.'; return }
    if ($TileOnly) {
        $idx = 0
        for ($j = 0; $j -lt $mons.Count; $j++) {
            if ($mons[$j][4]) { $idx = $j; break }
        }
    } else {
        $idx = $script:cmbScreen.SelectedIndex
        if ($idx -lt 0 -or $idx -ge $mons.Count) { $idx = 0 }
    }
    $m = $mons[$idx]
    if (-not $procs) { $procs = Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue }
    $wins = @($procs | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Sort-Object { Get-StartTime $_ })
    if (-not $wins.Count) { Write-Log 'No Roblox windows to tile.'; return }
    $n = $wins.Count
    if ($n -eq 4) {
        # Raise the lower pair by 80 pixels on a 1080-pixel work area.
        $width = $m[2] - $m[0]
        $height = $m[3] - $m[1]
        $leftWidth = [int][math]::Floor($width / 2)
        $offset = [int]($height * 460 / 1080)
        $tileHeight = $height - $offset
        # Raise all four above other apps, bottom pair last so it covers the overlap.
        for ($row = 0; $row -lt 2; $row++) {
            $y = $m[1] + $row * $offset
            [Tiler]::Place($wins[2 * $row].MainWindowHandle, $m[0], $y, $leftWidth, $tileHeight, $true)
            [Tiler]::Place($wins[2 * $row + 1].MainWindowHandle, $m[0] + $leftWidth, $y, $width - $leftWidth, $tileHeight, $true)
        }
        Write-Log "Tiled 4 windows on screen $($idx + 1). Lower row starts $offset px from the top."
        return $true
    }
    $cols = [int][math]::Ceiling([math]::Sqrt($n)); $rows = [int][math]::Ceiling($n / $cols)
    $cw = [int](($m[2] - $m[0]) / $cols); $ch = [int](($m[3] - $m[1]) / $rows)
    for ($i = 0; $i -lt $n; $i++) {
        [Tiler]::Place($wins[$i].MainWindowHandle, $m[0] + ($i % $cols) * $cw, $m[1] + [int][math]::Floor($i / $cols) * $ch, $cw, $ch, $false)
    }
    Write-Log "Tiled $n window(s) in a ${cols}x${rows} grid on screen $($idx + 1)."
    return $true
}

# ---------------------------------------------------------------- mutex lock
function Enable-Lock {
    $created = $false
    $m = New-Object System.Threading.Mutex($true, 'ROBLOX_singletonMutex', [ref]$created)
    if (-not $created) { $m.Dispose(); return $false }
    $script:Mutex = $m
    return $true
}

function Disable-Lock {
    if ($script:Mutex) { try { $script:Mutex.ReleaseMutex() } catch { }; $script:Mutex.Dispose(); $script:Mutex = $null }
}

function Update-LockUi {
    if ($script:Mutex) {
        $script:btnLock.Text = 'Multi-instance: ON';  $script:btnLock.BackColor = RGB '#1f6f4d'
        $script:lblLock.Text = 'Extra Roblox clients can start.'; $script:lblLock.ForeColor = $script:C.Green
    } else {
        $script:btnLock.Text = 'Multi-instance: OFF'; $script:btnLock.BackColor = RGB '#7a2b34'
        $script:lblLock.Text = 'Only one Roblox client can run. Click to turn on.'; $script:lblLock.ForeColor = $script:C.Muted
    }
}

function Toggle-Lock {
    if ($script:Mutex) { Disable-Lock; Write-Log 'Multi-instance lock released.' }
    else {
        if (-not (Enable-Lock)) {
            $ans = [System.Windows.Forms.MessageBox]::Show("Roblox is already running and owns the lock.`n`nClose all running Roblox clients and turn the lock on?",
                'Multi Roblox', 'YesNo', 'Question')
            if ($ans -eq 'Yes') {
                Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 1200
                if (-not (Enable-Lock)) { Write-Log 'Still could not take the lock. Check the Roblox tray icon / Task Manager.' }
            }
        }
        if ($script:Mutex) { Write-Log 'Multi-instance lock acquired.' }
    }
    Update-LockUi
}

# ---------------------------------------------------------------- UI building blocks
function New-Button($text) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.FlatStyle = 'Flat'; $b.AutoSize = $true; $b.Cursor = 'Hand'
    $b.FlatAppearance.BorderSize = 0; $b.FlatAppearance.MouseOverBackColor = $script:C.BtnHot
    $b.BackColor = $script:C.Btn; $b.ForeColor = $script:C.Fg; $b.Font = $script:Font
    $b.Padding = New-Object System.Windows.Forms.Padding(6, 1, 6, 1); $b.MinimumSize = New-Object System.Drawing.Size(0, 30)
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 4, 6, 4)
    $b
}

function New-Label($text, $muted) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $true; $l.Font = $script:Font
    $l.ForeColor = if ($muted) { $script:C.Muted } else { $script:C.Fg }
    $l.Margin = New-Object System.Windows.Forms.Padding(0, 9, 6, 0)
    $l
}

function New-Toolbar {
    $f = New-Object System.Windows.Forms.FlowLayoutPanel
    $f.Dock = 'Top'; $f.Height = 40; $f.WrapContents = $false; $f.BackColor = $script:C.Bg
    $f.Padding = New-Object System.Windows.Forms.Padding(8, 0, 8, 0)
    $f
}

function New-DarkList($columns) {
    $lv = New-Object System.Windows.Forms.ListView
    $lv.Dock = 'Fill'; $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.HideSelection = $false; $lv.MultiSelect = $true
    $lv.BorderStyle = 'None'; $lv.BackColor = $script:C.Row; $lv.ForeColor = $script:C.Fg; $lv.Font = $script:Font
    $lv.OwnerDraw = $true; $lv.HeaderStyle = 'Nonclickable'
    $lv.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($lv, $true, $null)
    foreach ($c in $columns) { [void]$lv.Columns.Add($c[0], $c[1]) }
    # stretch the last column so the header bar spans the full width
    $lv.Add_Resize({ param($s, $e)
        $n = $s.Columns.Count; if ($n -lt 2) { return }
        $used = 0; for ($i = 0; $i -lt $n - 1; $i++) { $used += $s.Columns[$i].Width }
        $s.Columns[$n - 1].Width = [math]::Max(120, $s.ClientSize.Width - $used)
    })
    $lv.Add_DrawColumnHeader({ param($s, $e)
        $e.Graphics.FillRectangle((New-Object System.Drawing.SolidBrush $script:C.Header), $e.Bounds)
        $r = $e.Bounds; $r.X += 6
        [System.Windows.Forms.TextRenderer]::DrawText($e.Graphics, $e.Header.Text, $script:FontBold, $r, $script:C.Muted,
            [System.Windows.Forms.TextFormatFlags]::Left -bor [System.Windows.Forms.TextFormatFlags]::VerticalCenter)
    })
    $lv.Add_DrawItem({ param($s, $e) })
    $lv.Add_DrawSubItem({ param($s, $e)
        $bg = if ($e.Item.Selected) { $script:C.Sel } else { $script:C.Row }
        $e.Graphics.FillRectangle((New-Object System.Drawing.SolidBrush $bg), $e.Bounds)
        $r = $e.Bounds; $r.X += 6; $r.Width -= 8
        $fg = if ($e.Item.Tag -and $e.Item.Tag.Color -and $e.ColumnIndex -eq $e.Item.Tag.ColorCol) { $e.Item.Tag.Color } else { $script:C.Fg }
        [System.Windows.Forms.TextRenderer]::DrawText($e.Graphics, $e.SubItem.Text, $script:Font, $r, $fg,
            [System.Windows.Forms.TextFormatFlags]::Left -bor [System.Windows.Forms.TextFormatFlags]::VerticalCenter -bor [System.Windows.Forms.TextFormatFlags]::EndEllipsis)
    })
    $lv
}

# ---------------------------------------------------------------- account dialog
function Update-ProfileList($preselect) {
    $d = $script:dlg
    $browser = [string]$d.Browser.SelectedItem
    $d.Profile.Items.Clear()
    $d.ProfileList = @(Get-BrowserProfiles $browser)
    foreach ($p in $d.ProfileList) { [void]$d.Profile.Items.Add(('{0}   [{1}]' -f $p.Display, $p.Folder)) }
    if ($preselect) {
        $folder = Resolve-ProfileFolder $browser $preselect
        for ($i = 0; $i -lt $d.ProfileList.Count; $i++) { if ($d.ProfileList[$i].Folder -eq $folder) { $d.Profile.SelectedIndex = $i } }
    }
}

function Show-AccountDialog($acct) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = if ($acct) { 'Edit account' } else { 'Add account' }
    $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.ClientSize = New-Object System.Drawing.Size(470, 496); $f.BackColor = $script:C.Panel; $f.ForeColor = $script:C.Fg; $f.Font = $script:Font

    function Add-Field($text, $y, $ctl, $hint) {
        $l = New-Label $text $false; $l.Location = New-Object System.Drawing.Point(18, $y); $f.Controls.Add($l)
        $ctl.Location = New-Object System.Drawing.Point(18, ($y + 24)); $ctl.Width = 434
        $ctl.BackColor = $script:C.Bg; $ctl.ForeColor = $script:C.Fg; $ctl.Font = $script:Font
        $f.Controls.Add($ctl)
        if ($hint) { $h = New-Label $hint $true; $h.Location = New-Object System.Drawing.Point(18, ($y + 52)); $h.Font = New-Object System.Drawing.Font('Segoe UI', 8.5); $f.Controls.Add($h) }
    }
    $txtName = New-Object System.Windows.Forms.TextBox
    $cmbBrowser = New-Object System.Windows.Forms.ComboBox; $cmbBrowser.DropDownStyle = 'DropDownList'; $cmbBrowser.FlatStyle = 'Flat'
    [void]$cmbBrowser.Items.AddRange(@('Chrome', 'Edge', 'Brave'))
    $cmbProfile = New-Object System.Windows.Forms.ComboBox; $cmbProfile.DropDownStyle = 'DropDownList'; $cmbProfile.FlatStyle = 'Flat'
    $txtGame = New-Object System.Windows.Forms.TextBox
    Add-Field 'Account name' 12 $txtName $null
    Add-Field 'Browser' 70 $cmbBrowser $null
    Add-Field 'Browser profile' 128 $cmbProfile 'Pick the profile that is signed in to this Roblox account.'
    Add-Field 'Game to join' 204 $txtGame 'A place ID, or a roblox.com game / private-server link.'
    $lblDelay = New-Label 'Start delay' $false; $lblDelay.Location = New-Object System.Drawing.Point(18, 282); $f.Controls.Add($lblDelay)
    $numDelayAcct = New-Object System.Windows.Forms.NumericUpDown; $numDelayAcct.Minimum = 0; $numDelayAcct.Maximum = 3600; $numDelayAcct.Width = 70
    $numDelayAcct.Location = New-Object System.Drawing.Point(18, 306); $numDelayAcct.BackColor = $script:C.Bg; $numDelayAcct.ForeColor = $script:C.Fg; $f.Controls.Add($numDelayAcct)
    $hd = New-Label 'extra seconds before it starts in "Launch all".' $true
    $hd.Location = New-Object System.Drawing.Point(96, 309); $hd.Font = New-Object System.Drawing.Font('Segoe UI', 8.5); $f.Controls.Add($hd)
    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Text = 'Auto-rejoin this account when its client closes or disconnects'; $chk.AutoSize = $true; $chk.Location = New-Object System.Drawing.Point(18, 346); $chk.ForeColor = $script:C.Fg
    $f.Controls.Add($chk)

    $raid = New-Object System.Windows.Forms.ComboBox
    $raid.DropDownStyle = 'DropDownList'
    $raid.Items.AddRange($script:RaidChoices)
    Add-Field 'After Boss Rush (solo, Abyss)' 380 $raid $null
    $raid.SelectedIndex = Get-RaidIndex $acct.Raid

    # handlers must NOT use GetNewClosure(): that gives them a private $script: scope and the result would be lost
    $script:dlgResult = $null
    $script:dlg = @{ Form = $f; Name = $txtName; Browser = $cmbBrowser; Profile = $cmbProfile; ProfileList = @(); Game = $txtGame; Rejoin = $chk; Delay = $numDelayAcct; Raid = $raid; Editing = $acct }
    if ($acct) {
        $txtName.Text = $acct.Name; $cmbBrowser.SelectedItem = $acct.Browser; $txtGame.Text = $acct.Url; $chk.Checked = $acct.Rejoin
        $numDelayAcct.Value = [math]::Min(3600, [math]::Max(0, [int]$acct.Delay))
        Update-ProfileList $acct.Profile
    } else {
        $cmbBrowser.SelectedIndex = 0; $chk.Checked = $true
        Update-ProfileList $null
    }
    $cmbBrowser.Add_SelectedIndexChanged({ Update-ProfileList $null })

    $ok = New-Button 'Save'; $ok.BackColor = $script:C.Accent; $ok.Location = New-Object System.Drawing.Point(290, 450); $ok.MinimumSize = New-Object System.Drawing.Size(80, 32)
    $cancel = New-Button 'Cancel'; $cancel.Location = New-Object System.Drawing.Point(376, 450); $cancel.MinimumSize = New-Object System.Drawing.Size(76, 32)
    $cancel.DialogResult = 'Cancel'
    $f.Controls.AddRange(@($ok, $cancel)); $f.CancelButton = $cancel

    $ok.Add_Click({
        $d = $script:dlg
        $name = $d.Name.Text.Trim(); $url = ConvertTo-GameUrl $d.Game.Text
        $profile = if ($d.Profile.SelectedIndex -ge 0) { $d.ProfileList[$d.Profile.SelectedIndex].Folder } else { $null }
        $err = $null
        if (-not $name) { $err = 'Give the account a name.' }
        elseif ($script:Accounts | Where-Object { $_.Name -eq $name -and $_ -ne $d.Editing }) { $err = 'An account with that name already exists.' }
        elseif (-not $profile) { $err = 'Pick a browser profile. (If the list is empty, open that browser once so it creates its profiles.)' }
        elseif (-not $url) { $err = 'Game must be a place ID or a https://www.roblox.com/... link.' }
        if ($err) { [System.Windows.Forms.MessageBox]::Show($err, 'Multi Roblox') | Out-Null; return }
        $script:dlgResult = @{ Name = $name; Browser = [string]$d.Browser.SelectedItem; Profile = $profile; Url = $url; Rejoin = [bool]$d.Rejoin.Checked; Delay = [int]$d.Delay.Value; Raid = $d.Raid.SelectedIndex }
        $d.Form.DialogResult = 'OK'
    })

    $f.AcceptButton = $ok
    if ($f.ShowDialog($script:form) -eq 'OK') { return $script:dlgResult }
    return $null
}

# ---------------------------------------------------------------- Boss Rush (hourly click sequence)
# Steps are stored as fractions of the Roblox client area, so they survive window moves / resizes / tiling.
# Record: every left click you make inside a Roblox window is captured (and still goes through to the game, so the menus advance as you go).
function Wait-Ui($ms) {   # sleeps but keeps the window responsive; the Cancel button sets Boss.Abort
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms -and -not $script:Boss.Abort) { Start-Sleep -Milliseconds 50; [System.Windows.Forms.Application]::DoEvents() }
}

function Set-BossUi {
    $n = $script:BossSteps.Count
    if ($script:Boss.Recording) { $script:lblBoss.Text = "Recording... $n step(s). Click through the menus in Roblox, then press Stop (or F8)."; $script:lblBoss.ForeColor = $script:C.Amber; return }
    if ($script:Boss.Running)   { $script:lblBoss.Text = 'Running Boss Rush / raid checks...'; $script:lblBoss.ForeColor = $script:C.Amber; return }
    $script:btnBossRun.Enabled = !$script:chkBoss.Checked
    $script:btnBossRec.Enabled = !$script:chkBoss.Checked
    if ($script:chkBoss.Checked) { $script:lblBoss.Text = 'Auto on - tiles windows and checks each account.'; $script:lblBoss.ForeColor = $script:C.Green }
    else { $script:lblBoss.Text = "Auto off. Manual recording: $n step(s)."; $script:lblBoss.ForeColor = $script:C.Muted }
}

function Invoke-BossRush($why) {
    if ($script:Boss.Running -or $script:Boss.Recording) { return }
    if (-not $script:BossSteps.Count) { Write-Log 'Boss Rush: no steps recorded yet. Press "Record steps", then click through the menus in Roblox.'; return }
    $wins = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Sort-Object { Get-StartTime $_ })
    if (-not $wins.Count) { Write-Log "Boss Rush ($why): no Roblox windows are open."; return }
    $script:Boss.Running = $true; $script:Boss.Abort = $false
    $script:btnBossRun.Text = 'Cancel run'; Set-BossUi
    Write-Log "Boss Rush ($why): clicking through $($script:BossSteps.Count) step(s) in $($wins.Count) client(s)."
    try {
        foreach ($w in $wins) {
            if ($script:Boss.Abort) { break }
            $h = [long]$w.MainWindowHandle
            if (-not [Tiler]::Focus($h)) { Write-Log "Boss Rush: could not bring client PID $($w.Id) to the front, skipped it."; continue }
            Wait-Ui 400
            $ok = $true
            foreach ($s in $script:BossSteps) {
                if ($script:Boss.Abort) { break }
                if (-not [Tiler]::IsForeground($h)) { Write-Log "Boss Rush: client PID $($w.Id) lost focus, stopped its clicks."; $ok = $false; break }
                [void][Tiler]::ClickRatio($h, [double]$s.X, [double]$s.Y)
                Wait-Ui ([int]$s.Wait)
            }
            if ($ok -and -not $script:Boss.Abort) { Write-Log "Boss Rush: finished clicking in client PID $($w.Id)." }
        }
        if ($script:Boss.Abort) { Write-Log 'Boss Rush: cancelled.' }
    } finally {
        $script:Boss.Running = $false; $script:btnBossRun.Text = 'Replay steps'; Set-BossUi
    }
}

function Start-BossRecord {
    if ($script:Boss.Running) { return }
    if ($script:BossSteps.Count) {
        $ans = [System.Windows.Forms.MessageBox]::Show("Replace the $($script:BossSteps.Count) recorded step(s) with a new recording?", 'Multi Roblox', 'YesNo', 'Question')
        if ($ans -ne 'Yes') { return }
    }
    $script:BossSteps.Clear()
    $script:Boss.Recording = $true; $script:Boss.LastClick = $null; $script:Boss.WasDown = [Tiler]::KeyDown(0x01)
    $script:btnBossRec.Text = 'Stop recording'; $script:recTimer.Start(); Set-BossUi
    Write-Log 'Boss Rush recording: in Roblox, click the buttons in the order that leads to the Boss Rush. Press Stop recording (or F8) when you are there.'
}

function Stop-BossRecord {
    $script:recTimer.Stop(); $script:Boss.Recording = $false
    $script:btnBossRec.Text = 'Record steps'
    Save-Config; Set-BossUi
    Write-Log "Boss Rush recording stopped: $($script:BossSteps.Count) step(s) saved."
}

# runs every 40 ms while recording: a new left-button press inside a Roblox window = one step
function Update-BossRecord {
    if ([Tiler]::KeyDown(0x77)) { Stop-BossRecord; return }   # F8
    $down = [Tiler]::KeyDown(0x01)
    if ($down -and -not $script:Boss.WasDown) {
        $fg = [Tiler]::Foreground()
        $p = Get-Process -Id ([Tiler]::ProcessIdOf($fg)) -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq 'RobloxPlayerBeta') {
            $r = [Tiler]::CursorRatio($fg)
            if ($r) {
                $t = Get-Date
                $n = $script:BossSteps.Count
                # the pause between two clicks becomes the wait after the earlier one (0.5 - 15 s)
                if ($script:Boss.LastClick -and $n) { $script:BossSteps[$n - 1].Wait = [int][math]::Min(15000, [math]::Max(500, ($t - $script:Boss.LastClick).TotalMilliseconds)) }
                [void]$script:BossSteps.Add(@{ X = [math]::Round($r[0], 5); Y = [math]::Round($r[1], 5); Wait = 1500 })
                $script:Boss.LastClick = $t
                Set-BossUi
            }
        }
    }
    $script:Boss.WasDown = $down
}

# ---------------------------------------------------------------- periodic update
function Update-Tick {
    $script:TickCount++
    $now = Get-Date
    $procs = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)

    # new clients -> priority
    foreach ($p in $procs) {
        if (-not $script:Seen.ContainsKey($p.Id)) {
            $script:Seen[$p.Id] = $true
            if ($script:chkPrio.Checked) { try { $p.PriorityClass = 'BelowNormal' } catch { } }
        }
    }
    foreach ($k in @($script:Seen.Keys)) { if (-not ($procs.Id -contains $k)) { $script:Seen.Remove($k) } }

    # watch each client's Roblox log for a disconnect
    foreach ($k in @($script:Logs.Keys)) { if (-not ($procs.Id -contains $k)) { $script:Logs.Remove($k) } }
    $claimed = @($script:Logs.Values | Where-Object { $_.Path } | ForEach-Object { $_.Path })
    foreach ($p in $procs) {
        if (-not $script:Logs.ContainsKey($p.Id)) { $script:Logs[$p.Id] = @{ Path = $null; Pos = -1; Reason = $null; At = $null; Tries = 0; Killed = $false } }
        $st = $script:Logs[$p.Id]
        if (-not $st.Path -and $st.Tries -lt 30) {
            $st.Tries++
            $st.Path = Find-ClientLog $p $claimed
            if ($st.Path) { $claimed += $st.Path }
        }
        if ($st.Path) { Read-ClientLog $st }
    }

    # a bound client that stayed open on a disconnect screen: close it so the rejoin logic below brings it back
    foreach ($name in @($script:Bindings.Keys)) {
        $b = $script:Bindings[$name]; $st = $script:Logs[$b.Pid]
        if ($st -and $st.Reason -and -not $st.Killed -and (($now - $st.At).TotalSeconds -ge 8)) {
            $acct = Find-Account $name
            if ($script:chkRejoin.Checked -and $acct -and $acct.Rejoin) {
                $st.Killed = $true
                Write-Log "'$name' was disconnected ($($st.Reason)). Closing the client so it can rejoin."
                try { Stop-Process -Id $b.Pid -Force -ErrorAction Stop } catch { }
            }
        }
    }

    # Window creation can precede installer shutdown. Gate both launches and page retries.
    $installing = $false
    if ($script:Pending.Count -or $script:Queue.Count -or $script:InstallerBusy) {
        $installing = @(Get-Process -Name RobloxPlayerInstaller,RobloxPlayerLauncher,RobloxInstaller,RobloxPlayerInstallerBeta -ErrorAction SilentlyContinue).Count -gt 0
        if ($installing) {
            if (-not $script:InstallerBusy) { Write-Log 'Waiting for the Roblox installer to finish. Dismiss any installer error dialog to continue.' }
            $script:LaunchAfter = $now.AddSeconds(10)
        } elseif ($script:InstallerBusy) {
            $script:LaunchAfter = $now.AddSeconds(10)
            Write-Log 'Roblox installer exited. Waiting for startup to finish.'
        }
        $script:InstallerBusy = $installing
    }

    # bind freshly started clients to the account we just launched
    foreach ($pend in @($script:Pending)) {
        Resolve-PendingWindow $pend   # remember this launch's browser window early, before anything else can open one
        $bound = @($script:Bindings.Values | ForEach-Object { $_.Pid })
        # A windowless process can still be starting. Do not count it as a game or retry over it.
        $age = ($now - $pend.Time).TotalSeconds
        if ($installing) { $pend.SawInstaller = $true }
        $newPlayers = @($procs | Where-Object { ($bound -notcontains $_.Id) -and ((Get-StartTime $_) -gt $pend.Time.AddSeconds(-2)) })
        $cand = $newPlayers | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
                Sort-Object { Get-StartTime $_ } | Select-Object -First 1
        if ($cand) {
            # The first player can show a temporary window during an update. Keep the
            # browser open and follow a replacement PID before advancing the batch.
            if ($pend.ColdStart) {
                if ($installing) { $pend.StableSince = $null; continue }
                if ($pend.CandidateId -ne $cand.Id -or -not $pend.StableSince) {
                    if ($pend.CandidateId) { $pend.Replaced = $true }
                    $pend.CandidateId = $cand.Id
                    $pend.StableSince = $now
                    $pend.CheckSeconds = if ($pend.SawInstaller -or $pend.Replaced) { 20 } else { 8 }
                    Write-Log "'$($pend.Name)': checking first window (PID $($cand.Id)) for $($pend.CheckSeconds) seconds."
                    continue
                }
                if (($now - $pend.StableSince).TotalSeconds -lt $pend.CheckSeconds) { continue }
            }
            $script:Bindings[$pend.Name] = @{ Pid = $cand.Id; At = $now }
            # Advance a normal batch on the next tick. Keep the last client's
            # loading time before Boss Rush and the longer installer handoff.
            $gap = if ($script:Queue.Count -and !$pend.SawInstaller -and !$pend.Replaced) { 2 } else { 10 }
            $script:LaunchAfter = $now.AddSeconds($gap)
            if ($script:chkClose.Checked -and $pend.Hwnd) { [void]$script:CloseQueue.Add(@{ Name = $pend.Name; Hwnd = $pend.Hwnd; At = $now.AddSeconds(5) }) }   # short wait so the browser can finish handing off to Roblox
            [void]$script:Pending.Remove($pend)
            Write-Log "'$($pend.Name)' is running (PID $($cand.Id))."
            Sync-BossBinding $pend.Name $cand ([datetime]::UtcNow)
        } else {
            if ($pend.StableSince) {
                Write-Log "'$($pend.Name)': first window disappeared. Waiting for a replacement."
                $pend.StableSince = $null
                $script:LaunchAfter = $now.AddSeconds(10)
            }
            if ($age -gt 120 -and -not $installing -and $now -ge $script:LaunchAfter) {
                [void]$script:Pending.Remove($pend)
                Write-Log "'$($pend.Name)': no stable Roblox window after 2 minutes. Check the browser, then select this account and click Launch."
                continue
            }
            # the game page sometimes loads without starting Roblox; refreshing the same link fixes it
            if (-not $installing -and $now -ge $script:LaunchAfter -and -not $newPlayers.Count -and $pend.Refreshes -lt $script:Cfg.RefreshTries -and $age -gt ([double]$script:Cfg.RefreshSec * ($pend.Refreshes + 1))) {
                Invoke-PendingRefresh $pend
                $script:LaunchAfter = $now.AddSeconds([math]::Max(10.0, [double]$script:Cfg.RefreshSec))
            }
            if (-not $installing -and $now -ge $script:LaunchAfter -and -not $newPlayers.Count -and -not $pend.Hinted -and $age -gt 30) {
                $pend.Hinted = $true
                $pa = Find-Account $pend.Name
                Write-Log "'$($pend.Name)': no Roblox client after 30 s. Check that $($pa.Browser) window: if it says 'Download Roblox' or shows an 'Open Roblox?' prompt, click Play / Open once and tick 'Always allow', then Launch again."
            }
        }
    }

    # browser windows whose game has opened -> close them (only that one window, and only while its title still says Roblox)
    foreach ($c in @($script:CloseQueue)) {
        if ($now -lt $c.At) { continue }
        [void]$script:CloseQueue.Remove($c)
        $title = [Tiler]::GetTitle($c.Hwnd)
        if ($null -eq $title) { continue }   # already closed
        if ($title -notmatch 'Roblox') { Write-Log "'$($c.Name)': left its browser window open (its title is '$title', not a Roblox page)."; continue }
        if ([Tiler]::Close($c.Hwnd)) { Write-Log "Closed the browser window of '$($c.Name)'." }
    }

    # clients that closed -> maybe schedule a rejoin
    foreach ($name in @($script:Bindings.Keys)) {
        $b = $script:Bindings[$name]
        if (-not ($procs.Id -contains $b.Pid)) {
            $script:Bindings.Remove($name)
            $lived = [int]($now - $b.At).TotalSeconds
            Write-Log "'$name' client closed after ${lived}s."
            if ($lived -gt 120) { $script:Tries[$name] = 0 }
            $acct = Find-Account $name
            if ($script:chkRejoin.Checked -and $acct -and $acct.Rejoin) {
                $t = [int]$script:Tries[$name]
                if ($t -lt $script:numMax.Value) {
                    $script:Tries[$name] = $t + 1
                    $script:Due[$name] = $now.AddSeconds([double]$script:numDelay.Value)
                    Write-Log "Rejoining '$name' in $($script:numDelay.Value)s (try $($t + 1) of $($script:numMax.Value))."
                } else { Write-Log "'$name': reached the max of $($script:numMax.Value) rejoin tries - giving up until you launch it again." }
            }
        }
    }

    # rejoins that are due join the launch queue
    foreach ($name in @($script:Due.Keys)) {
        if ($now -ge $script:Due[$name]) {
            $script:Due.Remove($name)
            $acct = Find-Account $name
            if ($acct -and -not $script:Bindings.ContainsKey($name)) { [void](Add-ToQueue $acct 0) }
        }
    }

    # Do not let a slow launch overlap the next account or claim its client.
    if ($script:Queue.Count -and -not $script:Pending.Count -and -not $installing -and $now -ge $script:LaunchAfter) {
        $head = $script:Queue[0]
        if ($now -ge $head.NotBefore) {
            $script:Queue.RemoveAt(0)
            $acct = Find-Account $head.Name
            if ($acct -and -not $script:Bindings.ContainsKey($acct.Name)) {
                Start-Account $acct
                if ($script:Pending.Count -and $script:Queue.Count -and -not $procs.Count) {
                    $script:Pending[0].ColdStart = $true
                }
            }
        }
    }

    # RAM (CIM is slowish, refresh every 3rd tick)
    if ($script:TickCount % 3 -eq 1) {
        try { $script:FreeGb = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1) } catch { }
    }
    $mb = [int](($procs | Measure-Object WorkingSet64 -Sum).Sum / 1MB)
    $script:lblStats.Text = '{0} client(s)    Roblox RAM {1} MB    Free RAM {2} GB' -f $procs.Count, $mb, $script:FreeGb
    $script:lblStats.ForeColor = if ($script:FreeGb -gt 0 -and $script:FreeGb -lt $script:Cfg.LowRamGb) { $script:C.Amber } else { $script:C.Muted }

    # clients list
    $sel = @($script:lvClients.SelectedItems | ForEach-Object { $_.Tag.Pid })
    $script:lvClients.BeginUpdate(); $script:lvClients.Items.Clear()
    foreach ($p in ($procs | Sort-Object { Get-StartTime $_ })) {
        $start = Get-StartTime $p
        $up = if ($start) { $ts = $now - $start; '{0}:{1:00}:{2:00}' -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds } else { '?' }
        $acctName = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $p.Id } | Select-Object -First 1).Key
        $prio = try { [string]$p.PriorityClass } catch { '?' }
        $lg = $script:Logs[$p.Id]
        if ($lg -and $lg.Reason) { $state = "Disconnected: $($lg.Reason)"; $stCol = $script:C.Red } else { $state = 'Running'; $stCol = $script:C.Green }
        $it = New-Object System.Windows.Forms.ListViewItem([string]$p.Id)
        [void]$it.SubItems.Add($(if ($acctName) { $acctName } else { '-' }))
        [void]$it.SubItems.Add($state)
        [void]$it.SubItems.Add($up)
        [void]$it.SubItems.Add(('{0} MB' -f [int]($p.WorkingSet64 / 1MB)))
        [void]$it.SubItems.Add($prio)
        [void]$it.SubItems.Add($p.MainWindowTitle)
        $it.Tag = @{ Pid = $p.Id; Color = $stCol; ColorCol = 2 }
        if ($sel -contains $p.Id) { $it.Selected = $true }
        [void]$script:lvClients.Items.Add($it)
    }
    $script:lvClients.EndUpdate()

    # accounts list
    $selA = @($script:lvAccts.SelectedItems | ForEach-Object { $_.Text })
    $script:lvAccts.BeginUpdate(); $script:lvAccts.Items.Clear()
    foreach ($a in $script:Accounts) {
        $n = $a.Name
        if ($script:Bindings.ContainsKey($n)) { $status = "Running (PID $($script:Bindings[$n].Pid))"; $col = $script:C.Green }
        elseif ($script:Due.ContainsKey($n)) { $s = [int][math]::Max(0, ($script:Due[$n] - $now).TotalSeconds); $status = "Launching in ${s}s"; $col = $script:C.Amber }
        elseif (@($script:Queue | Where-Object { $_.Name -eq $n }).Count) { $status = 'Queued'; $col = $script:C.Amber }
        elseif (@($script:Pending | Where-Object { $_.Name -eq $n }).Count) {
            $status = if ($installing) { 'Installer active' } elseif ($script:Pending[0].StableSince) { 'Checking first window...' } else { 'Waiting for client...' }
            $col = $script:C.Amber
        }
        else { $status = 'Stopped'; $col = $script:C.Muted }
        $it = New-Object System.Windows.Forms.ListViewItem($n)
        [void]$it.SubItems.Add("$($a.Browser) / $($a.Profile)")
        [void]$it.SubItems.Add($a.Url)
        [void]$it.SubItems.Add($(if ($a.Rejoin) { 'Yes' } else { 'No' }))
        [void]$it.SubItems.Add($(if ([int]$a.Delay -gt 0) { "$([int]$a.Delay)s" } else { '-' }))
        [void]$it.SubItems.Add($status)
        [void]$it.SubItems.Add($script:RaidChoices[(Get-RaidIndex $a.Raid)])
        $it.Tag = @{ Color = $col; ColorCol = 5 }
        if ($selA -contains $n) { $it.Selected = $true }
        [void]$script:lvAccts.Items.Add($it)
    }
    $script:lvAccts.EndUpdate()

    Set-BossUi
    Update-BossSchedule $procs
}

# ---------------------------------------------------------------- build the window
function Build-Form {
    $form = New-Object System.Windows.Forms.Form
    $script:form = $form
    $form.Text = 'Multi Roblox Manager'; $form.StartPosition = 'CenterScreen'; $form.ClientSize = New-Object System.Drawing.Size(980, 700)
    $form.MinimumSize = New-Object System.Drawing.Size(860, 560); $form.BackColor = $script:C.Bg; $form.ForeColor = $script:C.Fg; $form.Font = $script:Font
    $script:AppIcon = New-AppIcon; $form.Icon = $script:AppIcon

    $tl = New-Object System.Windows.Forms.TableLayoutPanel
    $tl.Dock = 'Fill'; $tl.ColumnCount = 1; $tl.RowCount = 5; $tl.BackColor = $script:C.Bg
    [void]$tl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 72)))
    [void]$tl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 34)))
    [void]$tl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 40)))
    [void]$tl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Absolute', 44)))   # Boss Rush bar
    [void]$tl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 26)))
    $form.Controls.Add($tl)

    # header
    $hdr = New-Object System.Windows.Forms.Panel; $hdr.Dock = 'Fill'; $hdr.BackColor = $script:C.Panel
    $script:btnLock = New-Button 'Multi-instance: OFF'; $script:btnLock.Location = New-Object System.Drawing.Point(14, 14)
    $script:btnLock.Font = $script:FontBold; $script:btnLock.MinimumSize = New-Object System.Drawing.Size(190, 36)
    $script:btnLock.Add_Click({ Toggle-Lock })
    $script:lblLock = New-Label '' $true; $script:lblLock.Location = New-Object System.Drawing.Point(220, 14)
    $script:lblStats = New-Label '' $true; $script:lblStats.Location = New-Object System.Drawing.Point(220, 36); $script:lblStats.Margin = 0
    $script:lblStats.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
    # app settings, top right
    $opts = New-Object System.Windows.Forms.FlowLayoutPanel
    $opts.Dock = 'Right'; $opts.Width = 330; $opts.WrapContents = $true; $opts.BackColor = $script:C.Panel; $opts.Padding = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    function New-OptCheck($text, $checked) {
        $c = New-Object System.Windows.Forms.CheckBox
        $c.Text = $text; $c.AutoSize = $true; $c.ForeColor = $script:C.Fg; $c.Checked = $checked; $c.Margin = New-Object System.Windows.Forms.Padding(0, 0, 14, 6)
        $c
    }
    $script:chkTray   = New-OptCheck 'Minimize to tray' ([bool]$script:Cfg.MinTray)
    $script:chkWin    = New-OptCheck 'Start with Windows' (Get-Autostart)
    $script:chkAuto   = New-OptCheck 'Launch all accounts on start' ([bool]$script:Cfg.AutoLaunch)
    $opts.Controls.AddRange(@($script:chkTray, $script:chkWin, $script:chkAuto))
    $hdr.Controls.Add($opts)
    $hdr.Controls.AddRange(@($script:btnLock, $script:lblLock, $script:lblStats))
    $tl.Controls.Add($hdr, 0, 0)

    # clients
    $pc = New-Object System.Windows.Forms.Panel; $pc.Dock = 'Fill'; $pc.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $script:lvClients = New-DarkList @(@('PID', 70), @('Account', 130), @('Status', 220), @('Uptime', 80), @('RAM', 80), @('Priority', 110), @('Window', 280))
    $tb = New-Toolbar
    $tb.Controls.Add((New-Label 'Running clients' $false))
    $bClose = New-Button 'Close selected'; $bCloseAll = New-Button 'Close all'
    $script:chkPrio = New-Object System.Windows.Forms.CheckBox
    $script:chkPrio.Text = 'Lower priority'; $script:chkPrio.AutoSize = $true; $script:chkPrio.ForeColor = $script:C.Fg
    $script:chkPrio.Margin = New-Object System.Windows.Forms.Padding(8, 8, 14, 0); $script:chkPrio.Checked = [bool]$script:Cfg.LowPriority
    $bTile = New-Button 'Tile windows on'
    $script:cmbScreen = New-Object System.Windows.Forms.ComboBox; $script:cmbScreen.DropDownStyle = 'DropDownList'; $script:cmbScreen.FlatStyle = 'Flat'
    $script:cmbScreen.Width = 250; $script:cmbScreen.BackColor = $script:C.Bg; $script:cmbScreen.ForeColor = $script:C.Fg; $script:cmbScreen.Margin = New-Object System.Windows.Forms.Padding(0, 7, 0, 0)
    Update-Screens
    $tb.Controls.AddRange(@($bClose, $bCloseAll, $script:chkPrio, $bTile, $script:cmbScreen))
    $pc.Controls.Add($script:lvClients); $pc.Controls.Add($tb)
    $tl.Controls.Add($pc, 0, 1)

    # accounts
    $pa = New-Object System.Windows.Forms.Panel; $pa.Dock = 'Fill'; $pa.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $script:lvAccts = New-DarkList @(@('Account', 140), @('Browser / profile', 150), @('Game', 135), @('Auto-rejoin', 90), @('Delay', 60), @('Status', 180), @('After Rush', 125))
    $tb2 = New-Toolbar
    $tb2.Controls.Add((New-Label 'Accounts' $false))
    $bAdd = New-Button 'Add'; $bEdit = New-Button 'Edit'; $bDup = New-Button 'Duplicate'; $bDel = New-Button 'Remove'
    $bLaunch = New-Button 'Launch'; $bLaunch.BackColor = $script:C.Accent
    $bLaunchAll = New-Button 'Launch all'; $bStop = New-Button 'Stop'
    $tb2.Controls.AddRange(@($bAdd, $bEdit, $bDup, $bDel, $bLaunch, $bLaunchAll, $bStop))
    $tb3 = New-Toolbar; $tb3.Height = 36
    $script:chkRejoin = New-Object System.Windows.Forms.CheckBox
    $script:chkRejoin.Text = 'Auto-rejoin when a client closes or disconnects, after'; $script:chkRejoin.AutoSize = $true; $script:chkRejoin.ForeColor = $script:C.Fg
    $script:chkRejoin.Margin = New-Object System.Windows.Forms.Padding(0, 6, 4, 0); $script:chkRejoin.Checked = [bool]$script:Cfg.Rejoin
    $script:numDelay = New-Object System.Windows.Forms.NumericUpDown; $script:numDelay.Minimum = 3; $script:numDelay.Maximum = 600; $script:numDelay.Width = 56
    $script:numDelay.Value = [int]$script:Cfg.DelaySec; $script:numDelay.BackColor = $script:C.Bg; $script:numDelay.ForeColor = $script:C.Fg; $script:numDelay.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
    $script:numMax = New-Object System.Windows.Forms.NumericUpDown; $script:numMax.Minimum = 1; $script:numMax.Maximum = 50; $script:numMax.Width = 50
    $script:numMax.Value = [int]$script:Cfg.MaxTries; $script:numMax.BackColor = $script:C.Bg; $script:numMax.ForeColor = $script:C.Fg; $script:numMax.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
    $l1 = New-Label 's, up to' $false; $l1.Margin = New-Object System.Windows.Forms.Padding(6, 8, 6, 0)
    $l2 = New-Label 'tries in a row' $false; $l2.Margin = New-Object System.Windows.Forms.Padding(6, 8, 0, 0)
    $script:chkClose = New-Object System.Windows.Forms.CheckBox
    $script:chkClose.Text = 'Close the browser window once the game opens'; $script:chkClose.AutoSize = $true; $script:chkClose.ForeColor = $script:C.Fg
    $script:chkClose.Margin = New-Object System.Windows.Forms.Padding(24, 6, 0, 0); $script:chkClose.Checked = [bool]$script:Cfg.CloseBrowser
    $tb3.Controls.AddRange(@($script:chkRejoin, $script:numDelay, $l1, $script:numMax, $l2, $script:chkClose))
    $pa.Controls.Add($script:lvAccts); $pa.Controls.Add($tb3); $pa.Controls.Add($tb2)
    $tl.Controls.Add($pa, 0, 2)

    # Boss Rush bar
    $tb4 = New-Toolbar; $tb4.Dock = 'Fill'; $tb4.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0); $tb4.BackColor = $script:C.Panel
    $script:chkBoss = New-Object System.Windows.Forms.CheckBox
    $script:chkBoss.Text = 'Auto Boss Rush (1h)'; $script:chkBoss.AutoSize = $true; $script:chkBoss.ForeColor = $script:C.Fg
    $script:chkBoss.Margin = New-Object System.Windows.Forms.Padding(0, 8, 4, 0); $script:chkBoss.Checked = [bool]$script:Cfg.BossRush
    $script:btnBossRec = New-Button 'Record steps'; $bBossClear = New-Button 'Clear steps'; $script:btnBossRun = New-Button 'Replay steps'
    $script:lblBoss = New-Label '' $true; $script:lblBoss.Margin = New-Object System.Windows.Forms.Padding(8, 13, 0, 0)
    $tb4.Controls.AddRange(@($script:chkBoss, $script:btnBossRec, $bBossClear, $script:btnBossRun, $script:lblBoss))
    $tl.Controls.Add($tb4, 0, 3)

    # log
    $script:txtLog = New-Object System.Windows.Forms.TextBox
    $script:txtLog.Multiline = $true; $script:txtLog.ReadOnly = $true; $script:txtLog.ScrollBars = 'Vertical'; $script:txtLog.Dock = 'Fill'
    $script:txtLog.BackColor = $script:C.Panel; $script:txtLog.ForeColor = $script:C.Muted; $script:txtLog.Font = $script:FontMono; $script:txtLog.BorderStyle = 'None'
    $script:txtLog.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $tl.Controls.Add($script:txtLog, 0, 4)

    # ---- actions
    $bClose.Add_Click({
        foreach ($it in @($script:lvClients.SelectedItems)) {
            $id = $it.Tag.Pid
            foreach ($k in @($script:Bindings.Keys)) { if ($script:Bindings[$k].Pid -eq $id) { $script:Bindings.Remove($k); $script:Due.Remove($k) } }   # user closed it: no auto-rejoin
            try { Stop-Process -Id $id -Force -ErrorAction Stop; Write-Log "Closed client PID $id." } catch { Write-Log "Could not close PID ${id}: $($_.Exception.Message)" }
        }
    })
    $bCloseAll.Add_Click({
        $script:Bindings.Clear(); $script:Due.Clear(); $script:Pending.Clear(); $script:Queue.Clear()
        Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Write-Log 'Closed all Roblox clients.'
    })
    $bAdd.Add_Click({
        $r = Show-AccountDialog $null
        if ($r) { [void]$script:Accounts.Add($r); Save-Config; Write-Log "Added account '$($r.Name)'." }
    })
    $edit = {
        $it = $script:lvAccts.SelectedItems | Select-Object -First 1
        if (-not $it) { return }
        $a = Find-Account $it.Text
        $r = Show-AccountDialog $a
        if ($r) {
            $old = $a.Name
            foreach ($k in 'Name', 'Browser', 'Profile', 'Url', 'Rejoin', 'Delay', 'Raid') { $a[$k] = $r[$k] }
            if ($old -ne $r.Name) {
                foreach ($tbl in $script:Bindings, $script:Due, $script:Tries) { if ($tbl.ContainsKey($old)) { $tbl[$r.Name] = $tbl[$old]; $tbl.Remove($old) } }
                foreach ($p in $script:Pending) { if ($p.Name -eq $old) { $p.Name = $r.Name } }
                foreach ($q in $script:Queue) { if ($q.Name -eq $old) { $q.Name = $r.Name } }
            }
            Save-Config
        }
    }
    $bEdit.Add_Click($edit)
    $script:lvAccts.Add_DoubleClick($edit)
    $bDel.Add_Click({
        foreach ($it in @($script:lvAccts.SelectedItems)) {
            $n = $it.Text
            Stop-AccountClient $n
            $a = Find-Account $n; if ($a) { $script:Accounts.Remove($a) }
        }
        Save-Config
    })
    $bLaunch.Add_Click({
        if (@($script:lvAccts.SelectedItems).Count -eq 0) { return }
        if (-not (Assert-Lock $true)) { return }
        foreach ($it in @($script:lvAccts.SelectedItems)) {
            $a = Find-Account $it.Text
            if ($a -and -not $script:Bindings.ContainsKey($a.Name)) { $script:Tries[$a.Name] = 0; [void](Add-ToQueue $a 0) }
            elseif ($a) { Write-Log "'$($a.Name)' is already running." }
        }
    })
    $bLaunchAll.Add_Click({ Start-AllAccounts $true })
    $bStop.Add_Click({ foreach ($it in @($script:lvAccts.SelectedItems)) { Stop-AccountClient $it.Text } })
    $bDup.Add_Click({
        $it = $script:lvAccts.SelectedItems | Select-Object -First 1
        if (-not $it) { return }
        $a = Find-Account $it.Text
        $copy = @{}; foreach ($k in 'Name', 'Browser', 'Profile', 'Url', 'Rejoin', 'Delay', 'Raid') { $copy[$k] = $a[$k] }
        $base = "$($a.Name) copy"; $n = $base; $i = 2
        while (Find-Account $n) { $n = "$base $i"; $i++ }
        $copy.Name = $n
        $r = Show-AccountDialog $copy
        if ($r) { [void]$script:Accounts.Add($r); Save-Config; Write-Log "Added account '$($r.Name)' (copy of '$($a.Name)')." }
    })
    $bTile.Add_Click({ try { [void](Invoke-Tile) } catch { Write-Log $_.Exception.Message } })

    # Boss Rush buttons
    $script:recTimer = New-Object System.Windows.Forms.Timer; $script:recTimer.Interval = 40
    $script:recTimer.Add_Tick({ try { Update-BossRecord } catch { } })
    $script:btnBossRec.Add_Click({ if ($script:Boss.Recording) { Stop-BossRecord } else { Start-BossRecord } })
    $bBossClear.Add_Click({
        if ($script:Boss.Recording -or $script:Boss.Running) { return }
        $script:BossSteps.Clear(); Save-Config; Set-BossUi; Write-Log 'Boss Rush steps cleared.'
    })
    $script:btnBossRun.Add_Click({
        if ($script:Boss.Running) { $script:Boss.Abort = $true }
        else { Invoke-BossRush 'manual' }
    })
    $script:cmbScreen.Add_DropDown({ Update-Screens })

    # ---- tray icon
    $script:notify = New-Object System.Windows.Forms.NotifyIcon
    $script:notify.Icon = $script:AppIcon; $script:notify.Text = 'Multi Roblox Manager'; $script:notify.Visible = $true
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miShow = $menu.Items.Add('Show'); $miExit = $menu.Items.Add('Exit')
    $script:notify.ContextMenuStrip = $menu
    $showMain = { $script:form.Show(); $script:form.WindowState = 'Normal'; $script:form.Activate() }
    $miShow.Add_Click($showMain); $script:notify.Add_DoubleClick($showMain)
    $miExit.Add_Click({ $script:form.Close() })
    $form.Add_Resize({ if ($script:form.WindowState -eq 'Minimized' -and $script:chkTray.Checked) { $script:form.Hide() } })

    $script:chkBoss.Add_CheckedChanged({
        $script:BossLayout = $null
        if (!$script:chkBoss.Checked) { $script:Boss.Abort = $true }
        if ($script:chkBoss.Checked -and $script:Boss.Recording) { Stop-BossRecord }
        Save-Config
        Set-BossUi
    })
    foreach ($c in $script:chkPrio, $script:chkRejoin, $script:chkTray, $script:chkAuto, $script:chkClose ) { $c.Add_CheckedChanged({ Save-Config; Set-BossUi }) }
    foreach ($c in $script:numDelay, $script:numMax) { $c.Add_ValueChanged({ Save-Config; Set-BossUi }) }
    $script:chkWin.Add_CheckedChanged({
        try { Set-Autostart $script:chkWin.Checked; Write-Log $(if ($script:chkWin.Checked) { 'Will start with Windows (minimized).' } else { 'Will no longer start with Windows.' }) }
        catch { Write-Log "Could not change the startup setting: $($_.Exception.Message)" }
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    # InTick: a Boss Rush run waits with DoEvents inside a tick; skip the ticks that fire meanwhile
    $timer.Add_Tick({
        if ($script:InTick) { return }
        $script:InTick = $true
        try { Update-Tick } catch { Write-Log "Update error: $($_.Exception.Message)" } finally { $script:InTick = $false }
    })
    $script:timer = $timer

    $form.Add_FormClosing({ param($s, $e)
        if (-not $Snapshot -and ($script:Bindings.Count -gt 0 -or $script:Due.Count -gt 0)) {
            $ans = [System.Windows.Forms.MessageBox]::Show("Accounts are running. Closing the manager turns off the multi-instance lock and auto-rejoin (the Roblox clients themselves keep running).`n`nClose anyway?",
                'Multi Roblox', 'YesNo', 'Question')
            if ($ans -ne 'Yes') { $e.Cancel = $true; return }
        }
        $script:Boss.Abort = $true; $script:recTimer.Stop()
        $script:timer.Stop(); Save-Config; Disable-Lock
        $script:notify.Visible = $false; $script:notify.Dispose()
    })
    $form.Add_Shown({
        if (Enable-Lock) { Write-Log 'Multi-instance lock acquired. Add accounts below, or launch Roblox yourself.' }
        else { Write-Log 'Roblox is already running, so the lock is OFF. Click the red button to close it and turn the lock on.' }
        Update-LockUi
        try { Update-Tick } catch { Write-Log "Update error: $($_.Exception.Message)" }
        $script:timer.Start()
        if ($script:chkAuto.Checked -and $script:Accounts.Count -and -not $Snapshot) { Write-Log 'Launching all accounts on start...'; Start-AllAccounts $false }
        if ($Minimized) { $script:form.WindowState = 'Minimized' }
    })
    $form
}

# ---------------------------------------------------------------- main
if ($TileOnly) { [void](Invoke-Tile); return }
try {
    Import-Config
    $form = Build-Form
    if ($Snapshot) {
        [void]$script:Accounts.Add(@{ Name = 'Main account'; Browser = 'Chrome'; Profile = 'Default'; Url = 'https://www.roblox.com/games/start?placeId=920587237'; Rejoin = $true })
        [void]$script:Accounts.Add(@{ Name = 'Alt 1'; Browser = 'Chrome'; Profile = 'Profile 1'; Url = 'https://www.roblox.com/games/start?placeId=920587237'; Rejoin = $true })
        $script:Bindings['Main account'] = @{ Pid = 4242; At = Get-Date }
        $form.Show(); [System.Windows.Forms.Application]::DoEvents()
        Update-Tick; Start-Sleep -Milliseconds 400; [System.Windows.Forms.Application]::DoEvents()
        $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($form.Location, [System.Drawing.Point]::Empty, $form.Size)
        $bmp.Save($Snapshot); $g.Dispose(); $bmp.Dispose()
        Disable-Lock; $form.Close()
    } else {
        [System.Windows.Forms.Application]::Run($form)
    }
} catch {
    $msg = ($_ | Out-String)
    Set-Content -Path (Join-Path $PSScriptRoot 'error.log') -Value $msg
    [System.Windows.Forms.MessageBox]::Show("Multi Roblox Manager hit an error:`n`n$($_.Exception.Message)`n`n(details saved to error.log)", 'Multi Roblox') | Out-Null
}
