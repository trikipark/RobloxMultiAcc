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
                       BossRush = $false; AutoFeed = $false; Pixelmas = $false }
$script:BossSteps  = New-Object System.Collections.ArrayList   # hashtables: X, Y (0..1 of the client area), Wait (ms to wait after the click)
$script:Boss       = @{ Recording = $false; Running = $false; Abort = $false; LastClick = $null; WasDown = $false }
. (Join-Path $PSScriptRoot 'BossSchedule.ps1')
. (Join-Path $PSScriptRoot 'AutoUpdate.ps1')
. (Join-Path $PSScriptRoot 'FpsCap.ps1')
. (Join-Path $PSScriptRoot 'Mute.ps1')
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
    Bg = RGB '#000000'; Panel = RGB '#0c0c0c'; Row = RGB '#0c0c0c'; Header = RGB '#161616'; Sel = RGB '#2a2a2a'
    Btn = RGB '#1b1b1b'; BtnHot = RGB '#333333'; Fg = RGB '#ededed'; Muted = RGB '#8e8e8e'
    Accent = RGB '#ffffff'; Green = RGB '#86b89c'; Red = RGB '#e0808a'; Amber = RGB '#d3b172'
    Line = RGB '#242424'; New = RGB '#14201a'; Backdrop = RGB '#000000'; GreenLine = RGB '#285c4a'; RedLine = RGB '#6b323c'
}
$script:Font     = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
$script:FontBold = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
$script:FontMono = New-Object System.Drawing.Font('Segoe UI Semibold', 9)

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
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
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
    public static int[] GetSize(IntPtr hwnd) {
        IntPtr old = SetThreadDpiAwarenessContext(new IntPtr(-4));
        try {
            RECT r = new RECT();
            if (!GetWindowRect(hwnd, out r)) return new int[] { 0, 0 };
            return new int[] { r.R - r.L, r.B - r.T };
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
# On only if Windows starts this copy: after the folder is moved or replaced, the old entry still points at the old one.
function Get-Autostart { try { ([string](Get-ItemProperty -Path $script:RunKey -Name $script:RunName -ErrorAction Stop).$($script:RunName)).IndexOf($PSCommandPath, [StringComparison]::OrdinalIgnoreCase) -ge 0 } catch { $false } }
function Get-AutostartCommand { 'powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Minimized' -f $PSCommandPath }
function Set-Autostart($on) {
    if ($on) { Set-ItemProperty -Path $script:RunKey -Name $script:RunName -Value (Get-AutostartCommand) }
    else { Remove-ItemProperty -Path $script:RunKey -Name $script:RunName -ErrorAction SilentlyContinue }
}

function New-AppIcon {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAlias'
    $g.FillEllipse((New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml('#ffffff'))), 1, 1, 30, 30)
    $sf = New-Object System.Drawing.StringFormat; $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $g.DrawString('M', (New-Object System.Drawing.Font('Segoe UI Semibold', 14)), [System.Drawing.Brushes]::Black, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
    $g.Dispose()
    [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

# ---------------------------------------------------------------- config
function Import-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return }
    try {
        $j = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
        if ($null -eq $j) { throw 'config.json is empty' }
        foreach ($k in 'LowPriority', 'Rejoin', 'DelaySec', 'MaxTries', 'LowRamGb', 'MinTray', 'AutoLaunch', 'RefreshSec', 'RefreshTries', 'CloseBrowser', 'BossRush', 'AutoFeed', 'Pixelmas') {
            if ($null -eq $j.$k -or ($script:Cfg[$k] -isnot [bool] -and $null -eq ($j.$k -as [double]))) { continue }   # a number that isn't one keeps its default
            $script:Cfg[$k] = $j.$k
        }
        # Old versions used BossRush for hourly replay of recorded clicks.
        if ($null -eq $j.BossNext) { $script:Cfg.BossRush = $false }
        Import-BossDeadlines $j.BossNext ([datetime]::UtcNow)
        if ($null -ne $j.FpsOriginal) { $script:FpsOriginal = $j.FpsOriginal -as [int] }
        $script:VolumeOriginal = Get-OwnVolume $j.VolumeOriginal
        foreach ($s in @($j.BossSteps)) {
            if ($s -and $null -ne $s.X -and $null -ne $s.Y) { [void]$script:BossSteps.Add(@{ X = [double]$s.X; Y = [double]$s.Y; Wait = [int]$s.Wait }) }
        }
        foreach ($a in @($j.Accounts)) {
            if ($a) {
                $prof = [string]$a.Profile
                $real = Resolve-ProfileFolder ([string]$a.Browser) $prof   # fixes accounts saved with a display name like "roblox 3"
                if ($real) { $prof = $real }
                [void]$script:Accounts.Add(@{ Name = [string]$a.Name; Browser = [string]$a.Browser; Profile = $prof
                                              Url = [string]$a.Url; Rejoin = [bool]$a.Rejoin; Delay = [int]($a.Delay -as [int])
                                              BossRush = $(if ($null -ne $a.BossRush) { [bool]$a.BossRush } else { $true })
                                              NewAccount = $(if ($null -ne $a.NewAccount) { [bool]$a.NewAccount } else { $false })
                                              Pixelmas = Test-PixelmasEnabled $a
                                              Raid = Get-RaidIndex $a.Raid; Food = Get-FoodHours $a.Food; FoodType = Get-FoodType $a.FoodType
                                              Fps = Get-FpsCap $a.Fps; Mute = [bool]$a.Mute })
            }
        }
    } catch {
        # Keep the damaged file: the next save would otherwise replace every account with an empty list.
        $keep = Join-Path $PSScriptRoot ('config.damaged-{0:yyyyMMdd-HHmmss}.json' -f (Get-Date))
        try { Copy-Item -LiteralPath $script:ConfigPath -Destination $keep -Force } catch { }
        $script:ConfigProblem = "config.json could not be read, so some accounts or settings may be missing. The old file was kept as $(Split-Path $keep -Leaf). ($($_.Exception.Message))"
    }
}

# Written to a second file and swapped in, so a crash or power cut never leaves half a config.json.
function Save-Config {
    if ($Snapshot) { return }
    $o = @{ LowPriority = [bool]$script:chkPrio.Checked; Rejoin = [bool]$script:chkRejoin.Checked
            DelaySec = [int]$script:numDelay.Value; MaxTries = [int]$script:numMax.Value
            LowRamGb = $script:Cfg.LowRamGb; RefreshSec = $script:Cfg.RefreshSec; RefreshTries = $script:Cfg.RefreshTries; CloseBrowser = [bool]$script:chkClose.Checked; MinTray = [bool]$script:chkTray.Checked; AutoLaunch = [bool]$script:chkAuto.Checked
            BossRush = [bool]$script:chkBoss.Checked; AutoFeed = [bool]$script:chkFood.Checked; Pixelmas = [bool]$script:chkPixelmas.Checked; BossNext = $script:BossNext; BossSteps = @($script:BossSteps)
            FpsOriginal = $script:FpsOriginal; VolumeOriginal = $script:VolumeOriginal
            Accounts = @($script:Accounts) }
    $tmp = "$($script:ConfigPath).tmp"
    try {
        $o | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding UTF8
        if (Test-Path -LiteralPath $script:ConfigPath) { [IO.File]::Replace($tmp, $script:ConfigPath, [NullString]::Value) } else { [IO.File]::Move($tmp, $script:ConfigPath) }
        $script:SaveFailed = $false
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        # Update-Tick keeps trying, so say it once.
        if (-not $script:SaveFailed) { $script:SaveFailed = $true; Write-Log "Could not save config.json, trying again: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------- helpers
function Write-Log($msg) {
    if ($TileOnly) { Write-Host $msg; return }
    $box = $script:txtLog
    $color = if ($msg -match 'error|failed|[Cc]ould not|unconfirmed|unverified|interrupted|disconnected|not found|giving up|no stable|no profile|lock is OFF|holds the lock') { $script:C.Red }
             elseif ($msg -match 'is running \(PID|Start Rush clicked|raid HUD detected|raid started|lock acquired|Update installed|Added account|clicked Play and closed menu|: ate \d') { $script:C.Green }
             elseif ($msg -match 'Warning|waiting for|resting|nothing eaten|: no .+ left to eat|paused|no client|no Play button|no Pixelmas button|no Roblox|Rejoining|refreshed|installer|disappeared|Update available|left its browser') { $script:C.Amber }
             elseif ($msg -match 'Launching|Queued|Tiled|Closed|Stopped|checking first window|Downloading update') { RGB '#7db8e8' }
             else { $script:C.Fg }
    $box.SelectionStart = $box.TextLength
    $box.SelectionColor = $script:C.Muted
    $box.AppendText((Get-Date -Format 'HH:mm:ss') + '  ')
    $box.SelectionColor = $color
    $box.AppendText("$msg`n")
    if ($box.TextLength -gt 20000) {   # drop the oldest half without losing the colours
        $box.ReadOnly = $false; $box.Select(0, $box.Text.IndexOf("`n", 10000) + 1); $box.SelectedText = ''; $box.ReadOnly = $true
        $box.SelectionStart = $box.TextLength
    }
    $box.ScrollToCaret()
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
    Set-ClientFpsCap $acct
    Set-ClientMute $acct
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
    $msg = 'Roblox is already running and holds the lock, so extra clients cannot start. Close all Roblox windows (the Multi-instance button at the top offers to do it), then launch again.'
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
    $workW = $m[2] - $m[0]; $workH = $m[3] - $m[1]
    $cols = [int][math]::Ceiling([math]::Sqrt($n)); $rows = [int][math]::Ceiling($n / $cols)
    $cw = [int]($workW / $cols); $ch = [int]($workH / $rows)
    # Give 3+ tiled windows (outside the 4-window layout) a comfortable minimum size so game menus never clip or squish.
    if ($n -ge 3) {
        $cw = [math]::Min($workW, [math]::Max($cw, 944))
        $ch = [math]::Min($workH, [math]::Max($ch, 620))
    }
    # Place the first window to measure Roblox's minimum enforced size, then keep all tiles inside the work area.
    [Tiler]::Place($wins[0].MainWindowHandle, $m[0], $m[1], $cw, $ch, $true)
    $sz = [Tiler]::GetSize($wins[0].MainWindowHandle)
    $aw = [math]::Max($cw, [int]$sz[0]); $ah = [math]::Max($ch, [int]$sz[1])
    $stepX = if ($cols -gt 1) { [int][math]::Floor([math]::Max(0, $workW - $aw) / ($cols - 1)) } else { 0 }
    $stepY = if ($rows -gt 1) { [int][math]::Floor([math]::Max(0, $workH - $ah) / ($rows - 1)) } else { 0 }
    $overlap = ($aw -gt [int]($workW / $cols)) -or ($ah -gt [int]($workH / $rows))
    for ($i = 1; $i -lt $n; $i++) {
        $x = [math]::Max($m[0], [math]::Min($m[0] + ($i % $cols) * $stepX, $m[2] - $aw))
        $y = [math]::Max($m[1], [math]::Min($m[1] + [int][math]::Floor($i / $cols) * $stepY, $m[3] - $ah))
        [Tiler]::Place($wins[$i].MainWindowHandle, $x, $y, $cw, $ch, $overlap)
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
    $on = [bool]$script:Mutex
    $script:tglLock.Tag = $on
    $script:tglLock.AccessibleName = "Multi-instance $(if ($on) { 'active' } else { 'off' })"
    $script:tglLock.Invalidate()
    $tip = if ($on) { 'Extra Roblox clients can start. Click to turn off.' } else { 'Only one Roblox client can run. Click to turn on.' }
    $script:Tips.SetToolTip($script:tglLock, $tip)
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
if (-not ('DarkTitle' -as [type])) {
    Add-Type -Namespace '' -Name DarkTitle -MemberDefinition '[System.Runtime.InteropServices.DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr hwnd, int attr, ref int value, int size);'
}
if (-not ('DarkChromeForm' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class DarkChromeForm : Form {
    [DllImport("user32.dll")] static extern bool ReleaseCapture();
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, int wp, int lp);
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    public DarkChromeForm() {
        FormBorderStyle = FormBorderStyle.None;
        DoubleBuffered = true;
    }
    protected override CreateParams CreateParams {
        get {
            var cp = base.CreateParams;
            cp.Style |= 0x20000 | 0x80000; // WS_MINIMIZEBOX | WS_SYSMENU (taskbar click minimize)
            return cp;
        }
    }
    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        try { int round = 2; DwmSetWindowAttribute(Handle, 33, ref round, 4); } catch {}
    }
    public void DragMove() {
        ReleaseCapture();
        SendMessage(Handle, 0xA1, 2, 0);
    }
    public void ToggleMaximize() {
        if (WindowState == FormWindowState.Maximized) {
            WindowState = FormWindowState.Normal;
        } else {
            var wa = Screen.FromHandle(Handle).WorkingArea;
            MaximizedBounds = new Rectangle(wa.X - Screen.FromHandle(Handle).Bounds.X, wa.Y - Screen.FromHandle(Handle).Bounds.Y, wa.Width, wa.Height);
            WindowState = FormWindowState.Maximized;
        }
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x84 && WindowState == FormWindowState.Normal) { // WM_NCHITTEST
            base.WndProc(ref m);
            if ((int)m.Result == 1) {
                var p = PointToClient(new Point((short)(m.LParam.ToInt64() & 0xFFFF), (short)((m.LParam.ToInt64() >> 16) & 0xFFFF)));
                const int b = 6;
                bool l = p.X < b, r = p.X >= ClientSize.Width - b, t = p.Y < b, bt = p.Y >= ClientSize.Height - b;
                if (t && l) m.Result = (IntPtr)13;
                else if (t && r) m.Result = (IntPtr)14;
                else if (bt && l) m.Result = (IntPtr)16;
                else if (bt && r) m.Result = (IntPtr)17;
                else if (l) m.Result = (IntPtr)10;
                else if (r) m.Result = (IntPtr)11;
                else if (t) m.Result = (IntPtr)12;
                else if (bt) m.Result = (IntPtr)15;
            }
            return;
        }
        base.WndProc(ref m);
    }
}
'@
}
# Compiled, because list rows are redrawn constantly while scrolling and PowerShell drawing handlers are too slow for that.
if (-not ('Skin' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public static class Skin {
    public static void Attach(ListView lv, Font headFont, Color headBack, Color headText, Color selected) {
        SolidBrush head = new SolidBrush(headBack), sel = new SolidBrush(selected);
        SolidBrush hov = new SolidBrush(Color.FromArgb(24, 24, 24)), selHov = new SolidBrush(Color.FromArgb(48, 48, 48));
        Pen headLine = new Pen(Color.FromArgb(34, 34, 34));
        int hoverIdx = -1;
        Action<int> redrawRow = delegate(int idx) {
            if (idx >= 0 && idx < lv.Items.Count) {
                try { lv.Invalidate(lv.GetItemRect(idx, ItemBoundsPortion.Entire)); } catch { }
            }
        };
        lv.MouseMove += delegate(object s, MouseEventArgs e) {
            ListViewItem hit = lv.GetItemAt(e.X, e.Y);
            int idx = hit != null ? hit.Index : -1;
            if (idx != hoverIdx) {
                int prev = hoverIdx; hoverIdx = idx;
                redrawRow(prev); redrawRow(hoverIdx);
            }
        };
        lv.MouseLeave += delegate {
            if (hoverIdx >= 0) { int prev = hoverIdx; hoverIdx = -1; redrawRow(prev); }
        };
        lv.DrawColumnHeader += delegate(object s, DrawListViewColumnHeaderEventArgs e) {
            e.Graphics.FillRectangle(head, e.Bounds);
            e.Graphics.DrawLine(headLine, e.Bounds.Left, e.Bounds.Bottom - 1, e.Bounds.Right, e.Bounds.Bottom - 1);
            Rectangle r = new Rectangle(e.Bounds.X + 9, e.Bounds.Y, e.Bounds.Width - 9, e.Bounds.Height);
            TextRenderer.DrawText(e.Graphics, e.Header.Text, headFont, r, headText, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        };
        lv.DrawItem += delegate { };
        lv.DrawSubItem += delegate(object s, DrawListViewSubItemEventArgs e) {
            int w = e.Header.Width;   // the first column's Bounds is the whole row
            Rectangle cell = new Rectangle(e.Bounds.X, e.Bounds.Y, w, e.Bounds.Height);
            bool isHov = (e.ItemIndex == hoverIdx);
            if (e.Item.Selected) e.Graphics.FillRectangle(isHov ? selHov : sel, cell);
            else if (isHov) e.Graphics.FillRectangle(hov, cell);
            else using (SolidBrush back = new SolidBrush(e.Item.BackColor)) e.Graphics.FillRectangle(back, cell);
            Rectangle r = new Rectangle(cell.X + 9, cell.Y, w - 11, cell.Height);
            TextRenderer.DrawText(e.Graphics, e.SubItem.Text, e.SubItem.Font, r, e.SubItem.ForeColor,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        };
    }

    // Draws a symbol from the Figma file: SVG path data on a 24x24 grid using only M, L, C and Z.
    public static void Icon(Graphics g, string data, bool filled, Color color, float x, float y, float size) {
        string[] t = data.Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
        float k = size / 24f;
        int i = 0;
        PointF at = new PointF(), start = new PointF();
        Func<PointF> next = delegate {
            PointF p = new PointF(x + k * float.Parse(t[i], CultureInfo.InvariantCulture), y + k * float.Parse(t[i + 1], CultureInfo.InvariantCulture));
            i += 2; return p;
        };
        using (GraphicsPath path = new GraphicsPath()) {
            while (i < t.Length) {
                string c = t[i++];
                if (c == "M") { at = next(); start = at; path.StartFigure(); }
                else if (c == "L") { PointF p = next(); path.AddLine(at, p); at = p; }
                else if (c == "C") { PointF a = next(), b = next(), p = next(); path.AddBezier(at, a, b, p); at = p; }
                else if (c == "Z") { path.CloseFigure(); at = start; }
            }
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using (Pen pen = new Pen(color, 1.8f * k)) {
                pen.LineJoin = LineJoin.Round; pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round;
                if (filled) using (SolidBrush brush = new SolidBrush(color)) g.FillPath(brush, path);
                g.DrawPath(pen, path);
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MEMORYSTATUSEX { public uint length, load; public ulong totalPhys, availPhys, totalPage, availPage, totalVirtual, availVirtual, availExtended; }
    [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX s);
    public static double FreeGb() {
        MEMORYSTATUSEX s = new MEMORYSTATUSEX(); s.length = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        return GlobalMemoryStatusEx(ref s) ? Math.Round(s.availPhys / 1073741824.0, 1) : 0;
    }
}

public class HoverWheelFilter : IMessageFilter {
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point pt);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    public bool PreFilterMessage(ref Message m) {
        if (m.Msg != 0x020A) return false; // WM_MOUSEWHEEL
        IntPtr hwnd = WindowFromPoint(Cursor.Position);
        if (hwnd == IntPtr.Zero || hwnd == m.HWnd) return false;
        Control c = Control.FromHandle(hwnd);
        if (c == null) return false;
        if (c is ListView || c is RichTextBox || c is ScrollableControl) {
            SendMessage(hwnd, m.Msg, m.WParam, m.LParam);
            return true;
        }
        return false;
    }
}

public static class UiAnimator {
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);
    static readonly System.Collections.Generic.List<Func<bool>> jobs = new System.Collections.Generic.List<Func<bool>>();
    static Timer timer;
    static bool hiRes;
    public static void Init() {
        if (!hiRes) { try { timeBeginPeriod(1); hiRes = true; } catch { } }
    }
    public static void Shutdown() {
        if (timer != null) { timer.Stop(); timer.Dispose(); timer = null; }
        jobs.Clear();
        if (hiRes) { try { timeEndPeriod(1); hiRes = false; } catch { } }
    }
    public static void Add(Func<bool> step) {
        Init();
        if (!jobs.Contains(step)) jobs.Add(step);
        if (timer == null) {
            timer = new Timer();
            timer.Interval = 16; // 60 FPS (with 1ms multimedia timer resolution)
            timer.Tick += delegate {
                for (int i = jobs.Count - 1; i >= 0; i--) {
                    bool keep = false;
                    try { keep = jobs[i](); } catch { keep = false; }
                    if (!keep) jobs.RemoveAt(i);
                }
                if (jobs.Count == 0 && timer != null) timer.Stop();
            };
        }
        if (!timer.Enabled) timer.Start();
    }
}

public class SmoothToggle : CheckBox {
    float pos, hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothToggle() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
        Cursor = Cursors.Hand;
        AutoSize = false;
        step = Animate;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tPos = Checked ? 1f : 0f;
        float tHov = hover ? 1f : 0f;
        float tPrs = down ? 1f : 0f;
        pos    += (tPos - pos)    * 0.28f;
        hoverT += (tHov - hoverT) * 0.28f;
        pressT += (tPrs - pressT) * 0.35f;
        bool done = Math.Abs(tPos - pos) < 0.008f && Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tPrs - pressT) < 0.008f;
        if (done) { pos = tPos; hoverT = tHov; pressT = tPrs; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else { pos = Checked ? 1f : 0f; Invalidate(); } }
    protected override void OnCheckedChanged(EventArgs e) { base.OnCheckedChanged(e); Kick(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Kick(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { down = true; Kick(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Kick(); base.OnMouseUp(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb(
            (int)(a.R + (b.R - a.R) * t),
            (int)(a.G + (b.G - a.G) * t),
            (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : BackColor);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        int y = (Height - 18) / 2;
        Color offCol = Lerp(Color.FromArgb(46, 46, 46), Color.FromArgb(64, 64, 64), hoverT);
        Color onCol  = Lerp(Color.FromArgb(255, 255, 255), Color.FromArgb(230, 230, 230), hoverT);
        Color track  = Lerp(offCol, onCol, pos);
        using (GraphicsPath p = new GraphicsPath()) {
            p.AddArc(0, y, 18, 18, 90, 180);
            p.AddArc(16, y, 18, 18, 270, 180);
            p.CloseFigure();
            using (SolidBrush br = new SolidBrush(track)) g.FillPath(br, p);
        }
        float knobW = 14f + 2.5f * pressT;
        float x = 2f + pos * (16f - (knobW - 14f));
        Color knobCol = Lerp(Lerp(Color.FromArgb(220, 220, 220), Color.White, hoverT), Color.Black, pos);
        using (GraphicsPath kp = new GraphicsPath()) {
            kp.AddArc(x, y + 2, 14, 14, 90, 180);
            kp.AddArc(x + knobW - 14f, y + 2, 14, 14, 270, 180);
            kp.CloseFigure();
            using (SolidBrush kb = new SolidBrush(knobCol)) g.FillPath(kb, kp);
        }
        Rectangle r = new Rectangle(42, 0, Width - 42, Height);
        Color textCol = Lerp(ForeColor, Color.White, hoverT);
        TextRenderer.DrawText(g, Text, Font, r, textCol, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        if (Focused && ShowFocusCues) ControlPaint.DrawFocusRectangle(g, r);
    }
}

public class SmoothIconButton : Button {
    public string IconData;
    public bool IconFilled;
    public bool KeepTintOnHover;
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothIconButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        step = Animate;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tHov = (hover && Enabled) ? 1f : 0f;
        float tPrs = (down && Enabled) ? 1f : 0f;
        hoverT += (tHov - hoverT) * 0.28f;
        pressT += (tPrs - pressT) * 0.36f;
        bool done = Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tPrs - pressT) < 0.008f;
        if (done) { hoverT = tHov; pressT = tPrs; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Kick(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { down = true; Kick(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Kick(); base.OnMouseUp(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    static void FillRound(Graphics g, Color c, float x, float y, float w, float h, float r) {
        using (var p = new GraphicsPath())
        using (var b = new SolidBrush(c)) {
            float d = r * 2f;
            p.AddArc(x, y, d, d, 180, 90); p.AddArc(x + w - d, y, d, d, 270, 90);
            p.AddArc(x + w - d, y + h - d, d, d, 0, 90); p.AddArc(x, y + h - d, d, d, 90, 90);
            p.CloseFigure();
            g.FillPath(b, p);
        }
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = Parent != null ? Parent.BackColor : BackColor;
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        if (hoverT > 0.01f) {
            Color pill = Lerp(bg, Lerp(Color.FromArgb(34, 34, 34), Color.FromArgb(50, 50, 50), pressT), hoverT);
            FillRound(g, pill, 1, 1, Width - 3, Height - 3, 7);
        }
        Color fg = Enabled ? ForeColor : Color.FromArgb(80, 80, 80);
        if (Enabled && hoverT > 0.01f) {
            Color target = KeepTintOnHover ? ControlPaint.Light(ForeColor, 0.35f) : Color.White;
            fg = Lerp(ForeColor, target, hoverT);
        }
        float size = 18f * (1f - 0.11f * pressT);
        if (!string.IsNullOrEmpty(IconData)) {
            Skin.Icon(g, IconData, IconFilled, fg, (Width - size) / 2f, (Height - size) / 2f, size);
        }
        if (Focused && AccessibleDescription == "keyboard") {
            using (var br = new SolidBrush(Color.FromArgb(142, 142, 142))) g.FillRectangle(br, Width / 2 - 7, Height - 2, 14, 2);
        }
    }
}

public class SmoothTextButton : Button {
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothTextButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        step = Animate;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tHov = (hover && Enabled) ? 1f : 0f;
        float tPrs = (down && Enabled) ? 1f : 0f;
        hoverT += (tHov - hoverT) * 0.28f;
        pressT += (tPrs - pressT) * 0.36f;
        bool done = Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tPrs - pressT) < 0.008f;
        if (done) { hoverT = tHov; pressT = tPrs; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Kick(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { down = true; Kick(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Kick(); base.OnMouseUp(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : BackColor);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color baseFill = BackColor;
        Color hovFill = baseFill.GetBrightness() > 0.8f ? Color.FromArgb(220, 220, 220) : ControlPaint.Light(baseFill, 0.22f);
        Color prsFill = baseFill.GetBrightness() > 0.8f ? Color.FromArgb(195, 195, 195) : ControlPaint.Dark(baseFill, 0.14f);
        Color fill = Lerp(Lerp(baseFill, hovFill, hoverT), prsFill, pressT);
        Color fg = Enabled ? ForeColor : Color.FromArgb(100, 100, 100);
        float inset = pressT * 0.8f;
        using (var p = new GraphicsPath())
        using (var br = new SolidBrush(fill)) {
            float x = inset, y = inset, w = Width - 1 - inset * 2, h = Height - 1 - inset * 2, d = 14f;
            p.AddArc(x, y, d, d, 180, 90); p.AddArc(x + w - d, y, d, d, 270, 90);
            p.AddArc(x + w - d, y + h - d, d, d, 0, 90); p.AddArc(x, y + h - d, d, d, 90, 90);
            p.CloseFigure();
            g.FillPath(br, p);
        }
        TextRenderer.DrawText(g, Text, Font, ClientRectangle, fg,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
    }
}

public class SmoothInputBox : Panel {
    float focusT, hoverT;
    bool hover;
    readonly Func<bool> step;
    Control inner;
    public SmoothInputBox() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
        Cursor = Cursors.IBeam;
        step = Animate;
    }
    public void Bind(Control child) {
        inner = child;
        Controls.Add(child);
        child.Enter += delegate { Kick(); };
        child.Leave += delegate { Kick(); };
        child.MouseEnter += delegate { hover = true; Kick(); };
        child.MouseLeave += delegate { if (!ClientRectangle.Contains(PointToClient(Cursor.Position))) { hover = false; Kick(); } };
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tFoc = ContainsFocus ? 1f : 0f;
        float tHov = hover ? 1f : 0f;
        focusT += (tFoc - focusT) * 0.30f;
        hoverT += (tHov - hoverT) * 0.28f;
        bool done = Math.Abs(tFoc - focusT) < 0.008f && Math.Abs(tHov - hoverT) < 0.008f;
        if (done) { focusT = tFoc; hoverT = tHov; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { if (!ClientRectangle.Contains(PointToClient(Cursor.Position))) { hover = false; Kick(); } base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (inner != null) inner.Focus(); base.OnMouseDown(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : BackColor);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color edge = Lerp(Lerp(Color.FromArgb(36, 36, 36), Color.FromArgb(72, 72, 72), hoverT), Color.White, focusT);
        using (var fillPath = new GraphicsPath())
        using (var edgePath = new GraphicsPath())
        using (var bgBrush = new SolidBrush(Color.Black))
        using (var edgePen = new Pen(edge, 1.25f)) {
            float d = 14f;
            fillPath.AddArc(1, 1, d, d, 180, 90); fillPath.AddArc(Width - 2 - d, 1, d, d, 270, 90);
            fillPath.AddArc(Width - 2 - d, Height - 2 - d, d, d, 0, 90); fillPath.AddArc(1, Height - 2 - d, d, d, 90, 90);
            fillPath.CloseFigure();
            g.FillPath(bgBrush, fillPath);
            edgePath.AddArc(0.6f, 0.6f, d, d, 180, 90); edgePath.AddArc(Width - 1.6f - d, 0.6f, d, d, 270, 90);
            edgePath.AddArc(Width - 1.6f - d, Height - 1.6f - d, d, d, 0, 90); edgePath.AddArc(0.6f, Height - 1.6f - d, d, d, 90, 90);
            edgePath.CloseFigure();
            g.DrawPath(edgePen, edgePath);
        }
    }
}
'@
}

# Symbols (the same paths as the icon/... components in Figma). Name = @(path, filled)
$script:Icons = @{
    'add'            = @('M 12 5 L 12 19 M 5 12 L 19 12', $false)
    'edit'           = @('M 4 20 L 5 15.5 L 15.5 5 C 16.5 4 18 4 19 5 C 20 6 20 7.5 19 8.5 L 8.5 19 L 4 20 Z M 13.5 7 L 17 10.5', $false)
    'duplicate'      = @('M 9 9 L 20 9 L 20 20 L 9 20 Z M 15 9 L 15 4 L 4 4 L 4 15 L 9 15', $false)
    'remove'         = @('M 4 7 L 20 7 M 9 7 L 9 4 L 15 4 L 15 7 M 6 7 L 7 20 L 17 20 L 18 7 M 10 11 L 10 16 M 14 11 L 14 16', $false)
    'stop'           = @('M 7 7 L 17 7 L 17 17 L 7 17 Z', $true)
    'launch'         = @('M 8 5 L 19 12 L 8 19 Z', $true)
    'launch-all'     = @('M 3 6 L 12 12 L 3 18 Z M 12 6 L 21 12 L 12 18 Z', $true)
    'close-selected' = @('M 3 5 L 21 5 L 21 19 L 3 19 Z M 9 9 L 15 15 M 15 9 L 9 15', $false)
    'close-all'      = @('M 8 8 L 21 8 L 21 20 L 8 20 Z M 8 16 L 3 16 L 3 4 L 16 4 L 16 8 M 11.5 11 L 17.5 17 M 17.5 11 L 11.5 17', $false)
    'tile'           = @('M 4 4 L 10 4 L 10 10 L 4 10 Z M 14 4 L 20 4 L 20 10 L 14 10 Z M 4 14 L 10 14 L 10 20 L 4 20 Z M 14 14 L 20 14 L 20 20 L 14 20 Z', $false)
    'record'         = @('M 12 6 C 15.3 6 18 8.7 18 12 C 18 15.3 15.3 18 12 18 C 8.7 18 6 15.3 6 12 C 6 8.7 8.7 6 12 6 Z', $true)
    'replay'         = @('M 19 12 C 19 15.9 15.9 19 12 19 C 8.1 19 5 15.9 5 12 C 5 8.1 8.1 5 12 5 C 14.4 5 16.5 6.2 17.8 8 M 18.5 3.5 L 18 8.3 L 13.3 7.8', $false)
    'clear'          = @('M 4 15 L 13 6 L 20 13 L 13 20 L 9 20 Z M 8.5 10.5 L 15.5 17.5 M 13 20 L 21 20', $false)
    'save'           = @('M 5 12.5 L 10 17.5 L 19 7', $false)
    'cancel'         = @('M 6 6 L 18 18 M 18 6 L 6 18', $false)
}
$script:Tips = New-Object System.Windows.Forms.ToolTip
$script:Tips.InitialDelay = 200; $script:Tips.ReshowDelay = 50

# A symbol with subtle rounded hover/press feedback. Its Text is the tooltip and accessible name.
function Enable-DoubleBuffer($c) {
    $c.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($c, $true, $null)
}

function New-IconButton($icon, $text) {
    $ic = $script:Icons[$icon]
    $b = New-Object SmoothIconButton
    $b.Tag = $icon; $b.Text = $text; $b.AccessibleName = $text
    $b.IconData = $ic[0]; $b.IconFilled = [bool]$ic[1]
    $b.KeepTintOnHover = ($icon -in 'remove', 'close-all', 'launch-all')
    $b.ForeColor = [System.Drawing.Color]::FromArgb(195, 195, 195)
    $b.Size = New-Object System.Drawing.Size(34, 32); $b.Margin = New-Object System.Windows.Forms.Padding(4, 0, 0, 0)
    $script:Tips.SetToolTip($b, $text)
    $b.Add_TextChanged({ param($s, $e) $script:Tips.SetToolTip($s, $s.Text); $s.AccessibleName = $s.Text; $s.Invalidate() })
    $b.Add_Enter({ param($s, $e) $s.AccessibleDescription = if ([Tiler]::KeyDown(0x09)) { 'keyboard' } else { '' }; $s.Invalidate() })
    $b.Add_Leave({ param($s, $e) $s.AccessibleDescription = ''; $s.Invalidate() })
    $b
}

# Redraw on mouse over/press, and remember whether focus arrived from the keyboard (only then is it marked).
function Add-HoverRedraw($b) {
    $b.Add_MouseEnter({ param($s, $e) $s.Invalidate() })
    $b.Add_MouseLeave({ param($s, $e) $s.Invalidate() })
    $b.Add_MouseDown({ param($s, $e) $s.Invalidate() })
    $b.Add_MouseUp({ param($s, $e) $s.Invalidate() })
    $b.Add_Enter({ param($s, $e) $s.AccessibleDescription = if ([Tiler]::KeyDown(0x09)) { 'keyboard' } else { '' }; $s.Invalidate() })
    $b.Add_Leave({ param($s, $e) $s.AccessibleDescription = ''; $s.Invalidate() })
}
function Test-Hover($c) { $c.ClientRectangle.Contains($c.PointToClient([System.Windows.Forms.Cursor]::Position)) }
function Write-FocusLine($g, $c) {
    if (-not $c.Focused -or $c.AccessibleDescription -ne 'keyboard') { return }
    $brush = New-Object System.Drawing.SolidBrush $script:C.Muted
    $g.FillRectangle($brush, [int]($c.Width / 2) - 7, $c.Height - 2, 14, 2); $brush.Dispose()
}

$script:MenuClosedAt = @{}
function Show-DarkMenu($anchor, $labels, $current) {
    $key = $anchor.GetHashCode()
    if ($script:MenuClosedAt.ContainsKey($key) -and ((Get-Date) - $script:MenuClosedAt[$key]).TotalMilliseconds -lt 220) { return }
    $arr = [string[]]@($labels | ForEach-Object { [string]$_ })
    if (-not $arr.Length) { return }
    $minW = [math]::Max($anchor.Width + 24, 130)
    foreach ($lbl in $arr) {
        $tw = [System.Windows.Forms.TextRenderer]::MeasureText($lbl, $script:FontBold).Width + 44
        if ($tw -gt $minW) { $minW = $tw }
    }
    $script:ActiveDropAnchor = $anchor
    $onPick = [Action[int]]{ param($idx) Set-Choice $script:ActiveDropAnchor $idx }
    $onClose = [Action]{ $script:MenuClosedAt[$script:ActiveDropAnchor.GetHashCode()] = Get-Date; $script:ActiveDropAnchor.Invalidate() }
    [DarkDropdownPopup]::ShowFor($anchor, $arr, [int]$current, $minW, $script:Font, $script:FontBold, $onPick, $onClose)
}

# Text with a small arrow and subtle hover pill. Its Tag says what it chooses: a number (Num) or an entry of a list (Combo).
function New-ChoiceButton($data) {
    $b = New-Object System.Windows.Forms.Button
    $b.Tag = $data; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.Cursor = 'Hand'; $b.AutoSize = $false
    $b.Font = $script:FontBold; $b.Margin = New-Object System.Windows.Forms.Padding(4, 2, 0, 0)
    Enable-DoubleBuffer $b
    Add-HoverRedraw $b
    $b.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $g.Clear($s.Parent.BackColor)
        $hov = Test-Hover $s
        if ($hov) { Write-RoundRect $g ([System.Drawing.Color]::FromArgb(30, 30, 30)) 0 0 ($s.Width - 1) ($s.Height - 1) 6 }
        $color = if ($hov) { [System.Drawing.Color]::White } else { $script:C.Fg }
        $r = New-Object System.Drawing.Rectangle(6, 0, ($s.Width - 22), $s.Height)
        [System.Windows.Forms.TextRenderer]::DrawText($g, $s.Text, $s.Font, $r, $color,
            [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, SingleLine, NoPrefix')
        $g.SmoothingMode = 'AntiAlias'
        $pen = New-Object System.Drawing.Pen($(if ($hov) { [System.Drawing.Color]::White } else { $script:C.Muted }), 1.5)
        $x = $s.Width - 14; $y = [int]($s.Height / 2) - 2
        $g.DrawLines($pen, [System.Drawing.Point[]]@((New-Object System.Drawing.Point($x, $y)), (New-Object System.Drawing.Point(($x + 4), ($y + 4))), (New-Object System.Drawing.Point(($x + 8), $y))))
        $pen.Dispose()
        Write-FocusLine $g $s
    })
    $b
}

# Multi-instance: a green dot and "Active", or a hollow ring and "Off". Click to switch. Its Tag is $true when on.
function New-LockButton {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = 'Multi-instance'; $b.Tag = $false; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.Cursor = 'Hand'; $b.AutoSize = $false
    $b.Size = New-Object System.Drawing.Size(220, 28); $b.Margin = New-Object System.Windows.Forms.Padding(0)
    Add-HoverRedraw $b
    $b.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $g.Clear($s.Parent.BackColor)
        $g.SmoothingMode = 'AntiAlias'
        $y = [int]($s.Height / 2) - 5
        if ($s.Tag) {
            $dot = New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml('#10b981'))
            $g.FillEllipse($dot, 4, $y, 9, 9); $dot.Dispose()
        } else {
            $ring = New-Object System.Drawing.Pen($script:C.Muted, 1.4)
            $g.DrawEllipse($ring, 4, $y, 9, 9); $ring.Dispose()
        }
        $flags = [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, SingleLine, NoPadding'
        $name = if ($s.Tag -or (Test-Hover $s)) { [System.Drawing.Color]::White } else { $script:C.Muted }
        $w = [System.Windows.Forms.TextRenderer]::MeasureText($g, $s.Text, $script:FontBold, $s.Size, $flags).Width
        [System.Windows.Forms.TextRenderer]::DrawText($g, $s.Text, $script:FontBold, (New-Object System.Drawing.Rectangle(24, 0, ($w + 2), $s.Height)), $name, $flags)
        $state = if ($s.Tag) { 'Active' } else { 'Off' }
        [System.Windows.Forms.TextRenderer]::DrawText($g, $state, $script:Font, (New-Object System.Drawing.Rectangle(($w + 36), 0, 60, $s.Height)), $script:C.Muted, $flags)
        Write-FocusLine $g $s
    })
    $b
}

# One tab above the pages. Its Tag is the page it opens; the green dot says Pixelmas is on.
function New-TabButton($text, $page) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Tag = $page; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.Cursor = 'Hand'; $b.AutoSize = $false
    $b.Size = New-Object System.Drawing.Size(([System.Windows.Forms.TextRenderer]::MeasureText($text, $script:FontBold).Width + 38), 28)
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 4, 0)
    Add-HoverRedraw $b
    $b.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $g.Clear($s.Parent.BackColor)
        $on = $script:Page -eq $s.Tag
        if ($on) { Write-RoundRect $g $script:C.Sel 0 0 ($s.Width - 1) ($s.Height - 1) 7 }
        $color = if ($on -or (Test-Hover $s)) { [System.Drawing.Color]::White } else { $script:C.Muted }
        [System.Windows.Forms.TextRenderer]::DrawText($g, $s.Text, $script:FontBold, $s.ClientRectangle, $color, [System.Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, SingleLine')
        if ($s.Tag -eq 'pixelmas' -and $script:chkPixelmas.Checked) {
            $dot = New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml('#10b981'))
            $g.SmoothingMode = 'AntiAlias'; $g.FillEllipse($dot, ($s.Width - 13), 11, 6, 6); $dot.Dispose()
        }
        Write-FocusLine $g $s
    })
    $b.Add_Click({ param($s, $e) Set-Page $s.Tag })
    $b
}

function New-UpdateButton {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = 'Install new update'; $b.Visible = $false; $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0; $b.Cursor = 'Hand'; $b.AutoSize = $false
    $b.Size = New-Object System.Drawing.Size(142, 22); $b.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)
    Add-HoverRedraw $b
    $b.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $g.Clear($s.Parent.BackColor)
        $g.SmoothingMode = 'AntiAlias'
        $bgHex = if (!$s.Enabled) { '#1f2937' } elseif (Test-Hover $s) { '#059669' } else { '#047857' }
        Write-RoundRect $g ([System.Drawing.ColorTranslator]::FromHtml($bgHex)) 0 0 ($s.Width - 1) ($s.Height - 1) 5
        $flags = [System.Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, SingleLine, NoPadding'
        $fg = if ($s.Enabled) { [System.Drawing.Color]::White } else { $script:C.Muted }
        [System.Windows.Forms.TextRenderer]::DrawText($g, $s.Text, $script:FontBold, (New-Object System.Drawing.Rectangle(0, 0, $s.Width, $s.Height)), $fg, $flags)
        Write-FocusLine $g $s
    })
    $b
}

function New-CaptionButton($kind, $tip) {
    $b = New-Object System.Windows.Forms.Button
    $b.Tag = $kind; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0
    $b.Size = New-Object System.Drawing.Size(44, 34); $b.Margin = New-Object System.Windows.Forms.Padding(0)
    $b.TabStop = $false; $b.AccessibleName = $tip
    Add-HoverRedraw $b
    $b.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $hov = Test-Hover $s
        $bg = if ($hov -and $s.Tag -eq 'close') { [System.Drawing.ColorTranslator]::FromHtml('#c42b1c') }
              elseif ($hov) { [System.Drawing.ColorTranslator]::FromHtml('#262626') }
              else { $s.Parent.BackColor }
        $g.Clear($bg)
        $g.SmoothingMode = 'AntiAlias'
        $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb($(if ($hov) { 255 } else { 200 }), 255, 255, 255)), 1.2
        $cx = [int]($s.Width / 2); $cy = [int]($s.Height / 2)
        switch ($s.Tag) {
            'min'   { $g.DrawLine($pen, $cx - 5, $cy, $cx + 5, $cy) }
            'max'   {
                if ($script:form -and $script:form.WindowState -eq 'Maximized') {
                    $g.DrawRectangle($pen, $cx - 5, $cy - 3, 7, 7)
                    $g.DrawLine($pen, $cx - 3, $cy - 5, $cx + 4, $cy - 5)
                    $g.DrawLine($pen, $cx + 4, $cy - 5, $cx + 4, $cy + 2)
                } else {
                    $g.DrawRectangle($pen, $cx - 5, $cy - 5, 9, 9)
                }
            }
            'close' {
                $g.DrawLine($pen, $cx - 4, $cy - 4, $cx + 4, $cy + 4)
                $g.DrawLine($pen, $cx + 4, $cy - 4, $cx - 4, $cy + 4)
            }
        }
        $pen.Dispose()
    })
    $script:Tips.SetToolTip($b, $tip)
    $b
}

function Update-Choice($b) {
    $d = $b.Tag
    $b.Text = if ($d.Num) { "$([int]$d.Num.Value) $($d.Unit)" } else { [string]$d.Combo.SelectedItem }
    $b.AccessibleName = $b.Text
    $b.Size = New-Object System.Drawing.Size(([System.Windows.Forms.TextRenderer]::MeasureText($b.Text, $b.Font).Width + 26), 26)
    $b.Invalidate()
}

function Set-Choice($b, $index) {
    $d = $b.Tag
    if ($d.Num) { $d.Num.Value = $d.Values[$index] } else { $d.Combo.SelectedIndex = $index }
    Update-Choice $b
}

# A number chosen from a short list; the mouse wheel over it adjusts by one. The (never shown) NumericUpDown holds the value.
function New-NumberChoice($num, $unit, $values) {
    $b = New-ChoiceButton @{ Num = $num; Unit = $unit; Values = $values }
    $b.Add_Click({ param($s, $e)
        $d = $s.Tag
        Show-DarkMenu $s @($d.Values | ForEach-Object { "$_ $($d.Unit)" }) ([array]::IndexOf($d.Values, [int]$d.Num.Value))
    })
    $b.Add_MouseWheel({ param($s, $e)
        $n = $s.Tag.Num
        $n.Value = [math]::Max($n.Minimum, [math]::Min($n.Maximum, $n.Value + [math]::Sign($e.Delta)))
        Update-Choice $s
    })
    Update-Choice $b
    $b
}

# Updates a list in place: only changed cells are touched, so scrolling and selection are not disturbed.
function Sync-ListRows($lv, $rows) {
    $rows = @($rows)
    $want = @($rows | ForEach-Object { $_.Key }) -join "`n"
    $have = @($lv.Items | ForEach-Object { $_.Name }) -join "`n"
    if ($want -cne $have) {
        $selected = @($lv.SelectedItems | ForEach-Object { $_.Name })
        $top = if ($lv.TopItem) { $lv.TopItem.Index } else { 0 }
        $lv.BeginUpdate(); $lv.Items.Clear()
        foreach ($row in $rows) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$row.Cells[0])
            $it.Name = $row.Key; $it.Tag = $row.Tag; $it.UseItemStyleForSubItems = $false
            $it.Font = $script:FontBold; $it.ForeColor = $script:C.Fg
            $it.BackColor = if ($row.New) { $script:C.New } else { $script:C.Panel }
            for ($i = 1; $i -lt $row.Cells.Count; $i++) {
                $color = if ($i -eq $row.Cells.Count - 1) { $row.Color } else { $script:C.Muted }
                [void]$it.SubItems.Add([string]$row.Cells[$i], $color, $script:C.Panel, $script:Font)
            }
            [void]$lv.Items.Add($it)
            if ($selected -contains $row.Key) { $it.Selected = $true }
        }
        $lv.EndUpdate()
        if ($top -gt 0 -and $lv.Items.Count) { $lv.TopItem = $lv.Items[[math]::Min($top, $lv.Items.Count - 1)] }
        return
    }
    for ($r = 0; $r -lt $rows.Count; $r++) {
        $it = $lv.Items[$r]; $row = $rows[$r]; $it.Tag = $row.Tag
        $back = if ($row.New) { $script:C.New } else { $script:C.Panel }
        if ($it.BackColor.ToArgb() -ne $back.ToArgb()) { $it.BackColor = $back }
        for ($i = 0; $i -lt $row.Cells.Count; $i++) {
            $sub = $it.SubItems[$i]
            if ($sub.Text -cne [string]$row.Cells[$i]) { $sub.Text = [string]$row.Cells[$i] }
        }
        $last = $it.SubItems[$row.Cells.Count - 1]
        if ($last.ForeColor.ToArgb() -ne $row.Color.ToArgb()) { $last.ForeColor = $row.Color }
    }
}

# The slim scroll bar from the Figma file (component "Scrollbar"). Windows' own bar is pushed just out of view and this one drives the list.
if (-not ('SlimScroll' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class SlimScroll : Control {
    [StructLayout(LayoutKind.Sequential)] struct SCROLLINFO { public int cbSize, fMask, nMin, nMax, nPage, nPos, nTrackPos; }
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [DllImport("user32.dll")] static extern bool GetScrollInfo(IntPtr h, int bar, ref SCROLLINFO si);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, ref POINT p);
    readonly Control target;
    readonly Timer watch = new Timer();
    int range, page, pos, grab;
    bool hover, drag;
    public SlimScroll(Control target) {
        this.target = target;
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint, true);
        SetStyle(ControlStyles.Selectable, false);
        Visible = false;
        watch.Interval = 30; watch.Tick += delegate { Read(); }; watch.Start();
    }
    void Read() {
        if (!target.IsHandleCreated) return;
        SCROLLINFO si = new SCROLLINFO(); si.cbSize = Marshal.SizeOf(typeof(SCROLLINFO)); si.fMask = 0x17;
        int r = 0, p = 0, at = 0;
        if (GetScrollInfo(target.Handle, 1, ref si)) { r = si.nMax - si.nMin + 1; p = si.nPage; at = si.nPos; }
        if (r == range && p == page && at == pos) return;
        range = r; page = p; pos = at;
        Visible = page > 0 && range > page;
        Invalidate();
    }
    Rectangle Thumb() {
        if (range <= page || page <= 0) return Rectangle.Empty;
        int h = Math.Min(Height, Math.Max(24, (int)((long)Height * page / range)));
        int y = (int)((long)(Height - h) * Math.Min(pos, range - page) / (range - page));
        return new Rectangle(0, y, Width, h);
    }
    public void ScrollTo(int to) {
        Read();
        to = Math.Max(0, Math.Min(range - page, to));
        ListView list = target as ListView;
        if (list != null) {
            if (list.Items.Count > 0) SendMessage(list.Handle, 0x1014, IntPtr.Zero, (IntPtr)((to - pos) * list.GetItemRect(0).Height));   // LVM_SCROLL
        } else {
            POINT pt = new POINT(); pt.Y = to;
            SendMessage(target.Handle, 0x04DE, IntPtr.Zero, ref pt);   // EM_SETSCROLLPOS
        }
        Read();
    }
    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.Clear(BackColor);
        Rectangle t = Thumb();
        if (t.IsEmpty) return;
        int w = hover || drag ? 6 : 4;
        Color color = drag ? Color.FromArgb(189, 189, 189) : hover ? Color.FromArgb(110, 110, 110) : Color.FromArgb(58, 58, 58);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        float x = (Width - w) / 2f, y = t.Y + 1, h = t.Height - 2;
        using (GraphicsPath path = new GraphicsPath())
        using (SolidBrush brush = new SolidBrush(color)) {
            path.AddArc(x, y, w, w, 180, 180); path.AddArc(x, y + h - w, w, w, 0, 180); path.CloseFigure();
            e.Graphics.FillPath(brush, path);
        }
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) {
        if (e.Button != MouseButtons.Left) return;
        Rectangle t = Thumb();
        if (e.Y >= t.Top && e.Y < t.Bottom) { drag = true; grab = e.Y - t.Top; Invalidate(); }
        else ScrollTo(pos + (e.Y < t.Top ? -page : page));
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        if (!drag) return;
        int free = Height - Thumb().Height;
        if (free > 0) ScrollTo((int)Math.Round((double)(e.Y - grab) * (range - page) / free));
    }
    protected override void OnMouseUp(MouseEventArgs e) { drag = false; Invalidate(); }
    protected override void OnMouseWheel(MouseEventArgs e) {
        if (target.IsHandleCreated) SendMessage(target.Handle, 0x020A, (IntPtr)((e.Delta & 0xFFFF) << 16), IntPtr.Zero);
        base.OnMouseWheel(e);
    }
    protected override void Dispose(bool disposing) { if (disposing) watch.Dispose(); base.Dispose(disposing); }
}
'@
}

# Puts a list or the log in a holder with the slim bar over its right edge. $top leaves the column header free.
function New-SlimScroll($target, $top) {
    $holder = New-Object System.Windows.Forms.Panel
    $holder.Dock = 'Fill'
    $bar = New-Object SlimScroll($target)
    $bar.BackColor = $script:C.Panel
    $target.Dock = 'None'
    $holder.Controls.Add($bar); $holder.Controls.Add($target)
    $holder.Tag = @{ Target = $target; Bar = $bar; Top = $top }
    $holder.Add_Resize({ param($s, $e)
        $d = $s.Tag; $w = $s.ClientSize.Width; $h = $s.ClientSize.Height
        if ($w -lt 40) { return }
        $d.Target.SetBounds(0, 0, ($w + [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth), $h)   # Windows' bar ends up outside
        if ($d.Target -is [System.Windows.Forms.RichTextBox]) { $d.Target.RightMargin = $w - 14 }
        $d.Bar.SetBounds(($w - 12), $d.Top, 12, [math]::Max(0, $h - $d.Top - 2))
    })
    $holder
}

function Set-DarkTitle($form) {
    $form.Add_HandleCreated({ param($s, $e)
        try { $on = 1; [void][DarkTitle]::DwmSetWindowAttribute($s.Handle, 20, [ref]$on, 4); $black = 0; [void][DarkTitle]::DwmSetWindowAttribute($s.Handle, 35, [ref]$black, 4) } catch { }
    })
}

function New-RoundPath([single]$x, [single]$y, [single]$w, [single]$h, [single]$r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = 2 * $r
    $p.AddArc($x, $y, $d, $d, 180, 90); $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    $p
}

function Write-RoundRect($g, $color, $x, $y, $w, $h, $r) {
    $g.SmoothingMode = 'AntiAlias'
    $path = New-RoundPath $x $y $w $h $r
    $brush = New-Object System.Drawing.SolidBrush $color
    $g.FillPath($brush, $path)
    $brush.Dispose(); $path.Dispose()
}

function New-Button($text) {
    $b = New-Object SmoothTextButton
    $b.Text = $text; $b.AutoSize = $true
    $b.BackColor = $script:C.Btn; $b.ForeColor = $script:C.Fg; $b.Font = $script:FontBold
    $b.Padding = New-Object System.Windows.Forms.Padding(5, 0, 5, 0); $b.MinimumSize = New-Object System.Drawing.Size(0, 30)
    $b.Margin = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)
    $b
}

# Smooth animated toggle switch (compiled C# SmoothToggle for zero flicker and 60fps slide).
function New-Toggle($text, $checked) {
    $c = New-Object SmoothToggle
    $c.Text = $text; $c.Font = $script:Font; $c.ForeColor = $script:C.Fg; $c.Checked = $checked
    $c.Size = New-Object System.Drawing.Size(([System.Windows.Forms.TextRenderer]::MeasureText($text, $script:Font).Width + 48), 24)
    $c.Margin = New-Object System.Windows.Forms.Padding(0, 3, 16, 3)
    $c
}

function New-Label($text, $muted) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $true; $l.Font = $script:Font; $l.UseCompatibleTextRendering = $false
    $l.ForeColor = if ($muted) { $script:C.Muted } else { $script:C.Fg }
    $l.Margin = New-Object System.Windows.Forms.Padding(0, 6, 6, 0)
    $l
}

function New-At($control, $x, $y) { $control.Location = New-Object System.Drawing.Point($x, $y); $control }

function New-Flow {
    $f = New-Object System.Windows.Forms.FlowLayoutPanel
    $f.WrapContents = $false; $f.BackColor = $script:C.Panel
    $f
}

# Rounded panel; its Tag holds the border colour.
function New-Card {
    $p = New-Object System.Windows.Forms.Panel
    $p.Dock = 'Fill'; $p.BackColor = $script:C.Bg; $p.Tag = $script:C.Line
    $p.Padding = New-Object System.Windows.Forms.Padding(3, 4, 3, 6)
    $p.Margin = New-Object System.Windows.Forms.Padding(0)
    $p.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($p, $true, $null)
    $p.Add_Resize({ param($s, $e) $s.Invalidate() })
    $p.Add_Paint({ param($s, $e)
        Write-RoundRect $e.Graphics $s.Tag 0 0 ($s.Width - 1) ($s.Height - 1) 10
        Write-RoundRect $e.Graphics $script:C.Panel 1 1 ($s.Width - 3) ($s.Height - 3) 9
    })
    # children paint over the panel colour, so their parent colour must be the card colour, not the page colour
    $p.Add_ControlAdded({ param($s, $e) $e.Control.BackColor = $script:C.Panel })
    $p
}

# Card header: title + note on the left, controls on the right.
function New-CardHead($title, $controls) {
    $h = New-Object System.Windows.Forms.Panel
    $h.Dock = 'Top'; $h.Height = 40; $h.BackColor = $script:C.Panel
    $left = New-Flow; $left.Dock = 'Fill'; $left.Padding = New-Object System.Windows.Forms.Padding(9, 2, 0, 0)
    $t = New-Label $title $false; $t.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 11)
    $note = New-Label '' $true; $note.Margin = New-Object System.Windows.Forms.Padding(4, 9, 0, 0)
    $left.Controls.AddRange(@($t, $note))
    $h.Controls.Add($left)
    if ($controls) {
        $right = New-Flow; $right.Dock = 'Right'; $right.AutoSize = $true; $right.AutoSizeMode = 'GrowAndShrink'
        $right.Padding = New-Object System.Windows.Forms.Padding(0, 3, 9, 0)
        $right.Controls.AddRange(@($controls))
        $h.Controls.Add($right)
    }
    @{ Panel = $h; Note = $note }
}

function New-DarkList($columns) {
    $lv = New-Object System.Windows.Forms.ListView
    $lv.Dock = 'Fill'; $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.HideSelection = $false; $lv.MultiSelect = $true
    $lv.BorderStyle = 'None'; $lv.BackColor = $script:C.Panel; $lv.ForeColor = $script:C.Fg; $lv.Font = $script:Font
    $lv.OwnerDraw = $true; $lv.HeaderStyle = 'Nonclickable'
    $lv.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($lv, $true, $null)
    $rows = New-Object System.Windows.Forms.ImageList; $rows.ImageSize = New-Object System.Drawing.Size(1, 28)   # row height
    $lv.SmallImageList = $rows
    foreach ($c in $columns) { [void]$lv.Columns.Add($c[0], $c[1]) }
    # stretch the last column so the header bar spans the full width
    $lv.Add_Resize({ param($s, $e)
        $n = $s.Columns.Count; if ($n -lt 2) { return }
        $used = 0; for ($i = 0; $i -lt $n - 1; $i++) { $used += $s.Columns[$i].Width }
        $visible = if ($s.Parent -and $s.Parent.Tag -is [hashtable]) { $s.Parent.ClientSize.Width } else { $s.ClientSize.Width }
        $s.Columns[$n - 1].Width = [math]::Max(120, $visible - $used)
    })
    [Skin]::Attach($lv, $script:FontBold, $script:C.Header, $script:C.Muted, $script:C.Sel)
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
    $d.PickProfile.Invalidate()
}

# Native bits for the popup: grey hint text in empty boxes, and re-enabling the dimmed backdrop so it can be clicked.
if (-not ('Popup' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public static class Popup {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, string l);
    [DllImport("user32.dll")] public static extern bool EnableWindow(IntPtr h, bool enable);
}
public class DarkMenuColors : ProfessionalColorTable {
    static readonly Color Back = Color.FromArgb(20, 20, 20), Hot = Color.FromArgb(44, 44, 44), Edge = Color.FromArgb(46, 46, 46);
    public override Color ToolStripDropDownBackground { get { return Back; } }
    public override Color MenuBorder { get { return Edge; } }
    public override Color MenuItemBorder { get { return Hot; } }
    public override Color MenuItemSelected { get { return Hot; } }
    public override Color ImageMarginGradientBegin { get { return Back; } }
    public override Color ImageMarginGradientMiddle { get { return Back; } }
    public override Color ImageMarginGradientEnd { get { return Back; } }
}
'@
}

if (-not ('DarkDropdownPopup' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;

public class DarkDropdownPopup : Form {
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    readonly string[] items;
    readonly string[] lefts;
    readonly string[] tags;
    readonly Font fontReg;
    readonly Font fontBold;
    readonly Font fontTag;
    readonly Action<int> onPick;
    readonly Action onClose;
    readonly int selectedIndex;
    int hoverIndex;
    float scrollY, targetScrollY;
    float hoverY, hoverAlpha;
    bool hoverYInit;
    readonly int pad = 6;
    readonly int rowH = 34;
    readonly int gap = 2;
    bool picked;
    bool closedFired;
    bool closing;
    bool dwmBorder;
    float animT;
    int startY, targetY;
    readonly Timer anim = new Timer();

    static GraphicsPath RoundRect(float x, float y, float w, float h, float r) {
        var p = new GraphicsPath();
        float d = r * 2f;
        p.AddArc(x, y, d, d, 180, 90);
        p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    static readonly Regex TagRx = new Regex(@"^(.*?)\s+\[([^\]]+)\]$", RegexOptions.Compiled);

    public DarkDropdownPopup(string[] items, int selected, int width, Font reg, Font bold, Action<int> onPick, Action onClose) {
        this.items = items;
        this.selectedIndex = selected;
        this.hoverIndex = -1;
        this.fontReg = reg;
        this.fontBold = bold;
        this.fontTag = new Font(reg.FontFamily, 8.25f, FontStyle.Regular);
        this.onPick = onPick;
        this.onClose = onClose;

        lefts = new string[items.Length];
        tags = new string[items.Length];
        for (int i = 0; i < items.Length; i++) {
            var m = TagRx.Match(items[i] ?? "");
            if (m.Success) { lefts[i] = m.Groups[1].Value; tags[i] = m.Groups[2].Value; }
            else { lefts[i] = items[i] ?? ""; tags[i] = null; }
        }

        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        DoubleBuffered = true;
        KeyPreview = true;
        BackColor = Color.FromArgb(10, 10, 10);

        int contentH = pad * 2 + items.Length * rowH + Math.Max(0, items.Length - 1) * gap;
        int h = Math.Min(280, Math.Max(pad * 2 + rowH, contentH));
        ClientSize = new Size(width, h);
        EnsureVisible(selectedIndex);
        scrollY = targetScrollY;

        Opacity = 0;
        anim.Interval = 16; // 60 FPS (uses 1ms system timer precision from UiAnimator)
        anim.Tick += delegate { if (!Animate()) anim.Stop(); };
    }

    bool Animate() {
        if (IsDisposed) return false;
        bool more = false;
        if (closing) {
            animT = Math.Max(0f, animT - 0.18f);
            float ease = animT * animT;
            Opacity = ease;
            Top = startY + (int)Math.Round((targetY - startY) * ease);
            if (animT <= 0f) {
                anim.Stop();
                if (!IsDisposed) Close();
                return false;
            }
            return true;
        }
        if (animT < 1f) {
            animT = Math.Min(1f, animT + 0.14f);
            float ease = 1f - (1f - animT) * (1f - animT) * (1f - animT);
            Opacity = ease;
            Top = startY + (int)Math.Round((targetY - startY) * ease);
            if (animT < 1f) more = true;
        }
        if (Math.Abs(targetScrollY - scrollY) > 0.3f) {
            scrollY += (targetScrollY - scrollY) * 0.30f;
            more = true;
        } else { scrollY = targetScrollY; }
        float tAlpha = (hoverIndex >= 0 && hoverIndex != selectedIndex) ? 1f : 0f;
        if (hoverIndex >= 0 && hoverIndex != selectedIndex) {
            float tY = pad + hoverIndex * (rowH + gap);
            if (!hoverYInit || hoverAlpha < 0.05f) { hoverY = tY; hoverYInit = true; }
            else if (Math.Abs(tY - hoverY) > 0.3f) { hoverY += (tY - hoverY) * 0.34f; more = true; }
            else hoverY = tY;
        }
        if (Math.Abs(tAlpha - hoverAlpha) > 0.015f) {
            hoverAlpha += (tAlpha - hoverAlpha) * 0.28f;
            more = true;
        } else {
            hoverAlpha = tAlpha;
            if (hoverAlpha == 0f) hoverYInit = false;
        }
        Invalidate();
        return more;
    }

    void Kick() { if (IsHandleCreated && !anim.Enabled) anim.Start(); }

    int ContentHeight { get { return pad * 2 + items.Length * rowH + Math.Max(0, items.Length - 1) * gap; } }
    int MaxScroll { get { return Math.Max(0, ContentHeight - ClientSize.Height); } }

    void EnsureVisible(int idx) {
        if (idx < 0 || idx >= items.Length) return;
        int top = pad + idx * (rowH + gap);
        int bot = top + rowH + pad;
        if (top - pad < targetScrollY) targetScrollY = Math.Max(0, top - pad);
        else if (bot > targetScrollY + ClientSize.Height) targetScrollY = Math.Min(MaxScroll, bot - ClientSize.Height);
    }

    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        try {
            int round = 2; // DWMWCP_ROUND (native smooth anti-aliased corners + drop shadow)
            int r1 = DwmSetWindowAttribute(Handle, 33, ref round, 4);
            int border = 0x002c2c2c; // DWMWA_BORDER_COLOR (0x00BBGGRR)
            int r2 = DwmSetWindowAttribute(Handle, 34, ref border, 4);
            dwmBorder = (r1 == 0 && r2 == 0);
        } catch { dwmBorder = false; }
    }

    protected override void OnDeactivate(EventArgs e) {
        base.OnDeactivate(e);
        FinishClose();
    }

    void FinishClose() {
        if (closedFired) return;
        closedFired = true;
        closing = true;
        if (onClose != null) onClose();
        if (!IsDisposed && IsHandleCreated) {
            if (animT <= 0.05f) { Close(); return; }
            Kick();
        }
    }

    void Pick(int idx) {
        if (picked || idx < 0 || idx >= items.Length) return;
        picked = true;
        if (onPick != null) onPick(idx);
        FinishClose();
    }

    int IndexAt(int y) {
        int cy = (int)Math.Round(y + scrollY) - pad;
        if (cy < 0) return -1;
        int stride = rowH + gap;
        int idx = cy / stride;
        if (idx < 0 || idx >= items.Length) return -1;
        if (cy % stride >= rowH) return -1;
        return idx;
    }

    protected override void OnMouseMove(MouseEventArgs e) {
        int idx = IndexAt(e.Y);
        if (idx != hoverIndex) { hoverIndex = idx; Kick(); }
        Cursor = idx >= 0 ? Cursors.Hand : Cursors.Default;
        base.OnMouseMove(e);
    }

    protected override void OnMouseLeave(EventArgs e) {
        if (hoverIndex != -1) { hoverIndex = -1; Kick(); }
        base.OnMouseLeave(e);
    }

    protected override void OnMouseClick(MouseEventArgs e) {
        if (e.Button == MouseButtons.Left) {
            int idx = IndexAt(e.Y);
            if (idx >= 0) Pick(idx);
        }
        base.OnMouseClick(e);
    }

    protected override void OnMouseWheel(MouseEventArgs e) {
        if (MaxScroll > 0) {
            int stepPx = (rowH + gap) * 2;
            targetScrollY = Math.Max(0, Math.Min(MaxScroll, targetScrollY - Math.Sign(e.Delta) * stepPx));
            Kick();
        }
        base.OnMouseWheel(e);
    }

    protected override void OnKeyDown(KeyEventArgs e) {
        if (e.KeyCode == Keys.Escape) { FinishClose(); e.Handled = true; }
        else if (e.KeyCode == Keys.Down) {
            hoverIndex = Math.Min(items.Length - 1, hoverIndex + 1);
            EnsureVisible(hoverIndex); Kick(); e.Handled = true;
        } else if (e.KeyCode == Keys.Up) {
            hoverIndex = Math.Max(0, hoverIndex - 1);
            EnsureVisible(hoverIndex); Kick(); e.Handled = true;
        } else if (e.KeyCode == Keys.Enter || e.KeyCode == Keys.Space) {
            Pick(hoverIndex >= 0 ? hoverIndex : selectedIndex); e.Handled = true;
        }
        base.OnKeyDown(e);
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Color.FromArgb(13, 13, 13));

        bool hasScroll = MaxScroll > 0;
        int rightReserve = hasScroll ? 12 : 0;
        int rx = pad;
        int rw = ClientSize.Width - pad * 2 - rightReserve;

        g.SetClip(new Rectangle(1, pad, ClientSize.Width - 2, ClientSize.Height - pad * 2));
        if (hoverAlpha > 0.02f && hoverYInit) {
            int hy = (int)Math.Round(hoverY - scrollY);
            int a = (int)Math.Round(255 * hoverAlpha);
            using (var p = RoundRect(rx, hy, rw, rowH, 6))
            using (var br = new SolidBrush(Color.FromArgb(a, 24, 24, 24))) g.FillPath(br, p);
        }
        for (int i = 0; i < items.Length; i++) {
            int y = (int)Math.Round(pad + i * (rowH + gap) - scrollY);
            if (y + rowH < 0 || y > ClientSize.Height) continue;

            bool isSel = (i == selectedIndex);
            bool isHov = (i == hoverIndex);

            if (isSel) {
                using (var p = RoundRect(rx, y, rw, rowH, 6))
                using (var br = new SolidBrush(Color.FromArgb(34, 34, 34))) g.FillPath(br, p);
            }

            int rightEnd = rx + rw - 10;
            if (tags[i] != null) {
                Size ts = TextRenderer.MeasureText(g, tags[i], fontTag, new Size(200, rowH), TextFormatFlags.NoPadding);
                int bw = ts.Width + 14;
                int bh = 20;
                int bx = rightEnd - bw;
                int by = y + (rowH - bh) / 2;
                Color badgeBg = isSel ? Color.FromArgb(51, 51, 51) : (isHov ? Color.FromArgb(36, 36, 36) : Color.FromArgb(24, 24, 24));
                Color badgeFg = isSel ? Color.White : (isHov ? Color.FromArgb(204, 204, 204) : Color.FromArgb(142, 142, 142));
                using (var bp = RoundRect(bx, by, bw, bh, 5))
                using (var bbr = new SolidBrush(badgeBg)) g.FillPath(bbr, bp);
                TextRenderer.DrawText(g, tags[i], fontTag, new Rectangle(bx, by, bw, bh), badgeFg,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                rightEnd = bx - 8;
            }

            Color fg = isSel ? Color.White : (isHov ? Color.White : Color.FromArgb(208, 208, 208));
            Font fnt = isSel ? fontBold : fontReg;
            Rectangle tr = new Rectangle(rx + 10, y, Math.Max(20, rightEnd - (rx + 10)), rowH);
            TextRenderer.DrawText(g, lefts[i], fnt, tr, fg,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        }
        g.ResetClip();

        if (hasScroll) {
            int trackH = ClientSize.Height - pad * 2;
            int thumbH = Math.Max(24, (int)((long)trackH * ClientSize.Height / ContentHeight));
            int thumbY = pad + (int)((long)(trackH - thumbH) * scrollY / MaxScroll);
            using (var tp = RoundRect(ClientSize.Width - 9, thumbY, 4, thumbH, 2))
            using (var tbr = new SolidBrush(Color.FromArgb(72, 72, 72))) g.FillPath(tbr, tp);
        }

        if (!dwmBorder) {
            using (var pen = new Pen(Color.FromArgb(44, 44, 44), 1f))
                g.DrawRectangle(pen, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
        }
    }

    protected override void Dispose(bool disposing) {
        if (disposing) { anim.Dispose(); fontTag.Dispose(); }
        base.Dispose(disposing);
    }

    public static void ShowFor(Control anchor, string[] items, int selected, int width, Font reg, Font bold, Action<int> onPick, Action onClose) {
        var pop = new DarkDropdownPopup(items, selected, width, reg, bold, onPick, onClose);
        Point screenPt = anchor.PointToScreen(new Point(0, anchor.Height + 3));
        Rectangle wa = Screen.FromControl(anchor).WorkingArea;
        int x = Math.Max(wa.Left + 4, Math.Min(screenPt.X, wa.Right - pop.Width - 4));
        int y = screenPt.Y;
        bool flipped = false;
        if (y + pop.Height > wa.Bottom - 4) { y = anchor.PointToScreen(new Point(0, 0)).Y - pop.Height - 3; flipped = true; }
        pop.targetY = Math.Max(wa.Top + 4, y);
        pop.startY = pop.targetY + (flipped ? 8 : -8);
        pop.Location = new Point(x, pop.startY);
        pop.Show(anchor.FindForm());
        pop.Activate();
        pop.Kick();
    }
}
'@
}

# A double-buffered rounded input box with smooth 60 FPS border transition (no white flash on focus).
function New-InputBox($control, $y) {
    $box = New-Object SmoothInputBox
    $box.Location = New-Object System.Drawing.Point(25, $y); $box.Size = New-Object System.Drawing.Size(430, 38)
    $box.BackColor = $script:C.Panel
    $control.Font = $script:Font; $control.ForeColor = $script:C.Fg; $control.BackColor = $script:C.Bg
    $control.Location = New-Object System.Drawing.Point(12, 10); $control.Width = 406
    $box.Bind($control)
    $box
}

# Drop-down drawn like the design. The (never shown) ComboBox passed in still holds the items and the selection.
function New-Picker($combo, $y) {
    $b = New-Object System.Windows.Forms.Button
    $b.Tag = $combo; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.Cursor = 'Hand'
    $b.Location = New-Object System.Drawing.Point(25, $y); $b.Size = New-Object System.Drawing.Size(430, 38)
    Enable-DoubleBuffer $b
    Add-HoverRedraw $b
    $b.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $g.Clear($script:C.Panel)
        $hov = Test-Hover $s
        $edge = if ($s.Focused) { $script:C.Accent } elseif ($hov) { [System.Drawing.Color]::FromArgb(72, 72, 72) } else { $script:C.Line }
        $fill = if ($hov) { [System.Drawing.Color]::FromArgb(18, 18, 18) } else { $script:C.Bg }
        Write-RoundRect $g $edge 0 0 ($s.Width - 1) ($s.Height - 1) 8
        Write-RoundRect $g $fill 1 1 ($s.Width - 3) ($s.Height - 3) 7
        $r = New-Object System.Drawing.Rectangle(12, 0, ($s.Width - 48), $s.Height)
        $text = [string]$s.Tag.SelectedItem; $color = $script:C.Fg
        if (-not $text) { $text = 'Pick a profile'; $color = $script:C.Muted }
        if ($text -match '^(.*?)\s+\[([^\]]+)\]$') {
            $leftTxt = $Matches[1]; $tagTxt = $Matches[2]
            $tagFont = New-Object System.Drawing.Font('Segoe UI Semibold', 8.25)
            $ts = [System.Windows.Forms.TextRenderer]::MeasureText($g, $tagTxt, $tagFont, (New-Object System.Drawing.Size(200, $s.Height)), [System.Windows.Forms.TextFormatFlags]'NoPadding')
            $bw = $ts.Width + 14; $bh = 20
            $bx = $s.Width - 36 - $bw; $by = [int](($s.Height - $bh) / 2)
            Write-RoundRect $g ([System.Drawing.Color]::FromArgb(26, 26, 26)) $bx $by $bw $bh 5
            [System.Windows.Forms.TextRenderer]::DrawText($g, $tagTxt, $tagFont, (New-Object System.Drawing.Rectangle($bx, $by, $bw, $bh)), ([System.Drawing.Color]::FromArgb(165, 165, 165)),
                [System.Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, SingleLine, NoPrefix')
            $tagFont.Dispose()
            $lr = New-Object System.Drawing.Rectangle(12, 0, [math]::Max(20, $bx - 20), $s.Height)
            [System.Windows.Forms.TextRenderer]::DrawText($g, $leftTxt, $script:Font, $lr, $color,
                [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, EndEllipsis, SingleLine, NoPrefix')
        } else {
            [System.Windows.Forms.TextRenderer]::DrawText($g, $text, $script:Font, $r, $color,
                [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, EndEllipsis, SingleLine, NoPrefix')
        }
        $g.SmoothingMode = 'AntiAlias'
        $pen = New-Object System.Drawing.Pen($(if ($hov) { [System.Drawing.Color]::White } else { $script:C.Muted }), 1.6)
        $x = $s.Width - 25
        $g.DrawLines($pen, [System.Drawing.Point[]]@((New-Object System.Drawing.Point($x, 17)), (New-Object System.Drawing.Point(($x + 4), 21)), (New-Object System.Drawing.Point(($x + 8), 17))))
        $pen.Dispose()
    })
    $b.Add_Click({ param($s, $e)
        $key = $s.GetHashCode()
        if ($script:MenuClosedAt.ContainsKey($key) -and ((Get-Date) - $script:MenuClosedAt[$key]).TotalMilliseconds -lt 220) { return }
        $arr = [string[]]@($s.Tag.Items | ForEach-Object { [string]$_ })
        if (-not $arr.Length) { return }
        $script:ActivePickerBtn = $s
        $onPick = [Action[int]]{ param($idx) $script:ActivePickerBtn.Tag.SelectedIndex = $idx; $script:ActivePickerBtn.Invalidate() }
        $onClose = [Action]{ $script:MenuClosedAt[$script:ActivePickerBtn.GetHashCode()] = Get-Date; $script:ActivePickerBtn.Invalidate() }
        [DarkDropdownPopup]::ShowFor($s, $arr, [int]$s.Tag.SelectedIndex, $s.Width, $script:Font, $script:FontBold, $onPick, $onClose)
    })
    $b
}

function Show-AccountDialog($acct) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = if ($script:Accounts -contains $acct) { 'Edit account' } else { 'Add account' }
    $f.FormBorderStyle = 'None'; $f.StartPosition = 'Manual'; $f.ShowInTaskbar = $false; $f.KeyPreview = $true
    $f.ClientSize = New-Object System.Drawing.Size(480, 849); $f.BackColor = $script:C.Panel; $f.ForeColor = $script:C.Fg; $f.Font = $script:Font
    Enable-DoubleBuffer $f
    $script:dlgDwmBorder = $false
    $f.Add_HandleCreated({ param($s, $e)
        try {
            $round = 2; $r1 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 33, [ref]$round, 4)
            $bcol = 0x002c2c2c; $r2 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 34, [ref]$bcol, 4)
            $script:dlgDwmBorder = ($r1 -eq 0 -and $r2 -eq 0)
        } catch { $script:dlgDwmBorder = $false }
    })
    $f.Add_Paint({ param($s, $e)
        if (-not $script:dlgDwmBorder) {
            $pen = New-Object System.Drawing.Pen $script:C.Line
            $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
            $pen.Dispose()
        }
    })

    function Add-Text($text, $y, $font, $muted, $x = 22) {
        $l = New-At (New-Label $text $muted) $x ($y - 3); $l.Font = $font; $f.Controls.Add($l)
    }
    $hintFont = New-Object System.Drawing.Font('Segoe UI Semibold', 8.5)
    Add-Text $f.Text 18 (New-Object System.Drawing.Font('Segoe UI Semibold', 13)) $false
    foreach ($t in @(@('Account name', 66), @('Browser', 141), @('Browser profile', 216), @('Game to join', 311), @('Start delay (seconds)', 406), @('After Boss Rush (solo, Abyss)', 501), @('Auto Feed (food, hours to fill up to)', 576))) {
        Add-Text $t[0] $t[1] $script:FontBold $false
    }
    Add-Text 'Pick the profile signed in to this Roblox account.' 278 $hintFont $true
    Add-Text 'A place ID, or a game / private-server link.' 373 $hintFont $true
    Add-Text 'Extra wait in "Launch all".' 468 $hintFont $true
    Add-Text 'Max FPS' 406 $script:FontBold $false 242
    Add-Text 'Used from its next launch.' 468 $hintFont $true 242

    $txtName = New-Object System.Windows.Forms.TextBox; $txtName.BorderStyle = 'None'
    $txtGame = New-Object System.Windows.Forms.TextBox; $txtGame.BorderStyle = 'None'
    $txtDelay = New-Object System.Windows.Forms.TextBox; $txtDelay.BorderStyle = 'None'; $txtDelay.MaxLength = 4; $txtDelay.Text = '0'
    $txtDelay.Add_KeyPress({ param($s, $e) if (-not [char]::IsDigit($e.KeyChar) -and -not [char]::IsControl($e.KeyChar)) { $e.Handled = $true } })
    $cmbBrowser = New-Object System.Windows.Forms.ComboBox; $cmbBrowser.DropDownStyle = 'DropDownList'
    [void]$cmbBrowser.Items.AddRange(@('Chrome', 'Edge', 'Brave'))
    $cmbProfile = New-Object System.Windows.Forms.ComboBox; $cmbProfile.DropDownStyle = 'DropDownList'
    $raid = New-Object System.Windows.Forms.ComboBox; $raid.DropDownStyle = 'DropDownList'
    $raid.Items.AddRange($script:RaidChoices)
    $raid.SelectedIndex = Get-RaidIndex $acct.Raid
    $food = New-Object System.Windows.Forms.ComboBox; $food.DropDownStyle = 'DropDownList'
    $food.Items.AddRange($script:FoodChoices)
    $food.SelectedIndex = (Get-FoodType $acct.FoodType) - 1
    $hours = New-Object System.Windows.Forms.ComboBox; $hours.DropDownStyle = 'DropDownList'
    $hours.Items.AddRange(@('Off', '1 hour', '2 hours', '3 hours', '4 hours', '5 hours'))
    $hours.SelectedIndex = Get-FoodHours $acct.Food
    $pickFood = New-Picker $food 594; $pickFood.Width = 270
    $pickHours = New-Picker $hours 594; $pickHours.Left = 305; $pickHours.Width = 150
    $fps = New-Object System.Windows.Forms.ComboBox; $fps.DropDownStyle = 'DropDownList'
    $fps.Items.AddRange(@($script:FpsChoices | ForEach-Object { if ($_) { "$_ FPS" } else { 'Roblox setting' } }))
    $fps.SelectedIndex = [array]::IndexOf($script:FpsChoices, (Get-FpsCap $acct.Fps))
    $boxDelay = New-InputBox $txtDelay 424; $boxDelay.Width = 210; $txtDelay.Width = 186
    $pickFps = New-Picker $fps 424; $pickFps.Left = 245; $pickFps.Width = 210
    $pickProfile = New-Picker $cmbProfile 234
    $chk = New-At (New-Toggle 'Auto-rejoin when the client closes or disconnects' $false) 25 651
    $chkRush = New-At (New-Toggle 'Include in Auto Boss Rush (1h)' $true) 25 683
    $chkNewAcc = New-At (New-Toggle 'New account (anti-AFK every 15m)' $false) 25 715
    $chkMute = New-At (New-Toggle 'Mute the game (from its next launch)' ([bool]$acct.Mute)) 25 747

    $x = New-Object System.Windows.Forms.Button
    $x.FlatStyle = 'Flat'; $x.FlatAppearance.BorderSize = 0; $x.Cursor = 'Hand'; $x.AccessibleName = 'Close'; $x.DialogResult = 'Cancel'
    $x.Location = New-Object System.Drawing.Point(434, 15); $x.Size = New-Object System.Drawing.Size(30, 30)
    Enable-DoubleBuffer $x
    Add-HoverRedraw $x
    $x.Add_Paint({ param($s, $e)
        $e.Graphics.Clear($script:C.Panel); $e.Graphics.SmoothingMode = 'AntiAlias'
        $hov = Test-Hover $s
        if ($hov) { Write-RoundRect $e.Graphics ([System.Drawing.Color]::FromArgb(36, 36, 36)) 1 1 ($s.Width - 3) ($s.Height - 3) 6 }
        $pen = New-Object System.Drawing.Pen($(if ($hov) { [System.Drawing.Color]::White } else { $script:C.Muted }), 1.5)
        $e.Graphics.DrawLine($pen, 11, 11, 19, 19); $e.Graphics.DrawLine($pen, 19, 11, 11, 19); $pen.Dispose()
    })
    # added in tab order
    $f.Controls.AddRange(@((New-InputBox $txtName 84), (New-Picker $cmbBrowser 159), $pickProfile, (New-InputBox $txtGame 329),
        $boxDelay, $pickFps, (New-Picker $raid 519), $pickFood, $pickHours, $chk, $chkRush, $chkNewAcc, $chkMute))

    $txtName.Add_HandleCreated({ param($s, $e) [void][Popup]::SendMessage($s.Handle, 0x1501, [IntPtr]1, 'e.g. Alt 4') })
    $txtGame.Add_HandleCreated({ param($s, $e) [void][Popup]::SendMessage($s.Handle, 0x1501, [IntPtr]1, 'Place ID or roblox.com link') })

    # handlers must NOT use GetNewClosure(): that gives them a private $script: scope and the result would be lost
    $script:dlgResult = $null
    $script:dlg = @{ Form = $f; PickProfile = $pickProfile; Name = $txtName; Browser = $cmbBrowser; Profile = $cmbProfile; ProfileList = @(); Game = $txtGame; Rejoin = $chk; BossRush = $chkRush; NewAccount = $chkNewAcc; Delay = $txtDelay; Raid = $raid; Food = $hours; FoodType = $food; Fps = $fps; Mute = $chkMute; Editing = $acct }
    if ($acct) {
        $txtName.Text = $acct.Name; $cmbBrowser.SelectedItem = $acct.Browser; $txtGame.Text = $acct.Url; $chk.Checked = $acct.Rejoin
        $chkRush.Checked = Test-BossRushEnabled $acct
        $chkNewAcc.Checked = Test-NewAccount $acct
        $txtDelay.Text = [string][math]::Min(3600, [math]::Max(0, [int]$acct.Delay))
        Update-ProfileList $acct.Profile
    } else {
        $cmbBrowser.SelectedIndex = 0; $chk.Checked = $true; $chkRush.Checked = $true; $chkNewAcc.Checked = $false
        Update-ProfileList $null
    }
    $cmbBrowser.Add_SelectedIndexChanged({ Update-ProfileList $null })

    $cancel = New-Button 'Dismiss'
    $cancel.AutoSize = $false; $cancel.Size = New-Object System.Drawing.Size(104, 36)
    $cancel.Location = New-Object System.Drawing.Point(235, 795); $cancel.DialogResult = 'Cancel'
    $cancel.BackColor = [System.Drawing.ColorTranslator]::FromHtml('#222222'); $cancel.ForeColor = [System.Drawing.ColorTranslator]::FromHtml('#d8d8d8')

    $ok = New-Button 'Save'
    $ok.AutoSize = $false; $ok.Size = New-Object System.Drawing.Size(106, 36)
    $ok.Location = New-Object System.Drawing.Point(349, 795)
    $ok.BackColor = [System.Drawing.Color]::White; $ok.ForeColor = [System.Drawing.Color]::Black
    $f.Controls.AddRange(@($cancel, $ok, $x)); $f.CancelButton = $cancel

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
        $script:dlgResult = @{ Name = $name; Browser = [string]$d.Browser.SelectedItem; Profile = $profile; Url = $url; Rejoin = [bool]$d.Rejoin.Checked; BossRush = [bool]$d.BossRush.Checked; NewAccount = [bool]$d.NewAccount.Checked; Delay = [math]::Min(3600, [int]($d.Delay.Text -replace '\D', '')); Raid = $d.Raid.SelectedIndex; Food = $d.Food.SelectedIndex; FoodType = $d.FoodType.SelectedIndex + 1; Fps = $script:FpsChoices[$d.Fps.SelectedIndex]; Mute = [bool]$d.Mute.Checked }
        $d.Form.DialogResult = 'OK'
    })

    $f.AcceptButton = $ok

    # dim the main window behind the popup; clicking the dimmed area closes it
    $shade = New-Object System.Windows.Forms.Form
    $shade.FormBorderStyle = 'None'; $shade.StartPosition = 'Manual'; $shade.ShowInTaskbar = $false
    $shade.BackColor = $script:C.Backdrop; $shade.Opacity = 0
    $shade.Bounds = $script:form.RectangleToScreen($script:form.ClientRectangle)
    $shade.Add_Click({ $script:dlg.Form.DialogResult = 'Cancel' })
    $script:dlg.Shade = $shade
    $area = [System.Windows.Forms.Screen]::FromControl($script:form).WorkingArea
    $left = $shade.Left + [int](($shade.Width - $f.Width) / 2); $top = $shade.Top + [int](($shade.Height - $f.Height) / 2)
    $targetLeft = [math]::Max($area.Left, [math]::Min($left, $area.Right - $f.Width))
    $targetTop  = [math]::Max($area.Top,  [math]::Min($top,  $area.Bottom - $f.Height))
    $f.Opacity = 0
    $f.Location = New-Object System.Drawing.Point($targetLeft, ($targetTop + 14))

    $script:dlgAnim = @{ T = 0.0; StartY = ($targetTop + 14); TargetY = $targetTop; Form = $f; Shade = $shade; Closing = $false; Done = $false; Result = [System.Windows.Forms.DialogResult]::Cancel }
    $dlgTimer = New-Object System.Windows.Forms.Timer; $dlgTimer.Interval = 16
    $script:dlgAnim.Timer = $dlgTimer
    $dlgTimer.Add_Tick({
        $a = $script:dlgAnim
        if (-not $a -or $a.Form.IsDisposed) { if ($a -and $a.Timer) { $a.Timer.Stop() }; return }
        if ($a.Closing) {
            $a.T = [math]::Max(0.0, $a.T - 0.16)
            $ease = $a.T * $a.T
            $a.Form.Opacity = $ease
            $a.Shade.Opacity = 0.68 * $ease
            $a.Form.Top = $a.StartY + [int][math]::Round(($a.TargetY - $a.StartY) * $ease)
            if ($a.T -le 0.0) {
                $a.Timer.Stop()
                $a.Done = $true
                $a.Form.DialogResult = $a.Result
                $a.Form.Close()
            }
        } else {
            $a.T = [math]::Min(1.0, $a.T + 0.13)
            $ease = 1.0 - [math]::Pow(1.0 - $a.T, 3)
            $a.Form.Opacity = $ease
            $a.Shade.Opacity = 0.68 * $ease
            $a.Form.Top = $a.StartY + [int][math]::Round(($a.TargetY - $a.StartY) * $ease)
            if ($a.T -ge 1.0) { $a.Timer.Stop() }
        }
    })
    $f.Add_FormClosing({ param($s, $e)
        $a = $script:dlgAnim
        if ($a -and -not $a.Done -and $s.IsHandleCreated) {
            $e.Cancel = $true
            if (-not $a.Closing) {
                $a.Result = $s.DialogResult
                $a.Closing = $true
                $a.Timer.Start()
            }
        }
    })
    $f.Add_Shown({
        [void][Popup]::EnableWindow($script:dlg.Shade.Handle, $true)
        $script:dlg.Name.Focus()
        $script:dlgAnim.Timer.Start()
    })
    try {
        $shade.Show($script:form)
        if ($f.ShowDialog($shade) -eq 'OK') { return $script:dlgResult }
        return $null
    } finally {
        $dlgTimer.Stop(); $dlgTimer.Dispose()
        $shade.Close(); $shade.Dispose(); $f.Dispose(); $script:form.Activate()
    }
}

# ---------------------------------------------------------------- Boss Rush UI status
function Wait-Ui($ms) {   # sleeps while keeping the window responsive
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms -and -not $script:Boss.Abort) { Start-Sleep -Milliseconds 50; [System.Windows.Forms.Application]::DoEvents() }
}

function Set-BossUi {
    if ($script:Boss.Running) { $script:lblBoss.Text = 'Running Boss Rush / raid / food checks...'; $script:lblBoss.ForeColor = $script:C.Amber; $script:lblBoss.Visible = $true; return }
    if ($script:chkBoss.Checked) {
        $enabledCount = @($script:Accounts | Where-Object { Test-BossRushEnabled $_ }).Count
        if ($script:Accounts.Count -gt 0 -and $enabledCount -eq 0) {
            $script:lblBoss.Text = 'No accounts selected for Boss Rush.'; $script:lblBoss.ForeColor = $script:C.Amber; $script:lblBoss.Visible = $true
        } else {
            $script:lblBoss.Text = ''; $script:lblBoss.Visible = $false
        }
    } else {
        $script:lblBoss.Text = ''; $script:lblBoss.Visible = $false
    }
}

# ---------------------------------------------------------------- periodic update
function Update-Tick {
    $script:TickCount++
    if ($script:SaveFailed) { Save-Config }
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
            $script:LastActivity[$pend.Name] = ([datetime]::UtcNow).Ticks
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

    Update-FpsCap
    Update-Mute

    $script:FreeGb = [Skin]::FreeGb()
    $mb = [int](($procs | Measure-Object WorkingSet64 -Sum).Sum / 1MB)
    $script:statClients.Value.Text = "$($procs.Count) / $($script:Accounts.Count)"
    $script:statRam.Value.Text = '{0:N0} MB' -f $mb
    $script:statFree.Value.Text = "$($script:FreeGb) GB"
    $script:statFree.Value.ForeColor = if ($script:FreeGb -gt 0 -and $script:FreeGb -lt $script:Cfg.LowRamGb) { $script:C.Amber } else { $script:C.Fg }
    $script:noteAccts.Text = "$($script:Accounts.Count) saved"
    $script:noteClients.Text = "$($procs.Count) active"

    # clients list
    Sync-ListRows $script:lvClients @(foreach ($p in ($procs | Sort-Object { Get-StartTime $_ })) {
        $start = Get-StartTime $p
        $up = if ($start) { $ts = $now - $start; '{0}:{1:00}:{2:00}' -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds } else { '?' }
        $acctName = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $p.Id } | Select-Object -First 1).Key
        $prio = try { [string]$p.PriorityClass } catch { '?' }
        $lg = $script:Logs[$p.Id]
        if ($lg -and $lg.Reason) { $state = "Disconnected: $($lg.Reason)"; $stCol = $script:C.Red } else { $state = 'Running'; $stCol = $script:C.Green }
        @{ Key = "$($p.Id)"; Tag = @{ Pid = $p.Id }; Color = $stCol
           Cells = @("$($p.Id)", $(if ($acctName) { $acctName } else { '-' }), $up, ('{0} MB' -f [int]($p.WorkingSet64 / 1MB)), $prio, $p.MainWindowTitle, $state) }
    })

    Update-AccountList

    Set-BossUi
    Update-BossTimers
    if ($script:Page -eq 'pixelmas') { Update-PixelmasPage }
    Update-BossSchedule $procs
    Update-AfkSchedule $procs
    Update-AutoUpdate $PSScriptRoot
}

function Update-AccountList {
    $now = Get-Date
    $saved = if ($script:Saved -and $now -lt $script:Saved.Until) { $script:Saved.Name } else { $null }
    $script:lblSaved.Text = if ($saved) { "$saved saved" } else { '' }
    $script:noteAccts.Text = "$($script:Accounts.Count) saved"
    Sync-ListRows $script:lvAccts @(foreach ($a in $script:Accounts) {
        $n = $a.Name
        if ($script:Bindings.ContainsKey($n)) { $status = "Running (PID $($script:Bindings[$n].Pid))"; $col = $script:C.Green }
        elseif ($script:Due.ContainsKey($n)) { $s = [int][math]::Max(0, ($script:Due[$n] - $now).TotalSeconds); $status = "Launching in ${s}s"; $col = $script:C.Amber }
        elseif (@($script:Queue | Where-Object { $_.Name -eq $n }).Count) { $status = 'Queued'; $col = $script:C.Amber }
        elseif (@($script:Pending | Where-Object { $_.Name -eq $n }).Count) {
            $status = if ($script:InstallerBusy) { 'Installer active' } elseif ($script:Pending[0].StableSince) { 'Checking first window...' } else { 'Waiting for client...' }
            $col = $script:C.Amber
        }
        else { $status = 'Stopped'; $col = $script:C.Muted }
        @{ Key = $n; Tag = $null; Color = $col; New = ($n -eq $saved)
           Cells = @($n, "$($a.Browser) / $($a.Profile)", $(if ($a.Rejoin) { 'Yes' } else { 'No' }),
                     $(if (Test-BossRushEnabled $a) { $script:RaidChoices[(Get-RaidIndex $a.Raid)] } else { 'Off' }),
                     $(if (Get-FoodHours $a.Food) { "$($script:FoodChoices[(Get-FoodType $a.FoodType) - 1]) $($a.Food)h" } else { 'Off' }), $status) }
    })
}

function Get-SelectedAccounts { @($script:lvAccts.SelectedItems | ForEach-Object { Find-Account $_.Text } | Where-Object { $_ }) }

function Set-SelectedMute([bool]$mute) {
    $changed = @(Get-SelectedAccounts | Where-Object { [bool]$_.Mute -ne $mute })
    if (-not $changed.Count) { return }
    foreach ($a in $changed) { $a.Mute = $mute }
    Save-Config
    Update-AccountList
    Write-Log "$(if ($mute) { 'Muted' } else { 'Unmuted' }) from the next launch: $(@($changed | ForEach-Object { $_.Name }) -join ', ')."
}

# Highlights the account that was just added or edited for a few seconds.
function Set-Saved($name) {
    $script:Saved = @{ Name = $name; Until = (Get-Date).AddSeconds(8) }
    Update-AccountList
}

function Set-Page($page) {
    $script:Page = $page
    if ($page -eq 'pixelmas') { Update-PixelmasPage }
    foreach ($k in $script:Pages.Keys) { $script:Pages[$k].Visible = $k -eq $page }
    foreach ($b in $script:Tabs) { $b.Invalidate() }
}

# The Pixelmas tab: one switch per account, with what its last check found.
function Update-PixelmasPage {
    $names = @($script:Accounts | ForEach-Object { $_.Name }) -join "`n"
    if ($script:PixelmasNames -cne $names) {
        $script:PixelmasNames = $names
        $list = $script:pixelmasList
        $list.SuspendLayout()
        foreach ($c in @($list.Controls)) { $list.Controls.Remove($c); $c.Dispose() }
        $list.RowStyles.Clear(); $list.RowCount = 0
        foreach ($a in $script:Accounts) {
            $t = New-Toggle $a.Name (Test-PixelmasEnabled $a); $t.Tag = $a.Name; $t.Margin = New-Object System.Windows.Forms.Padding(0, 5, 30, 5)
            $t.Add_CheckedChanged({ param($s, $e)
                $acct = Find-Account $s.Tag
                if (!$acct) { return }
                $acct.Pixelmas = $s.Checked
                Save-Config; Update-PixelmasPage
            })
            $l = New-Label '' $true; $l.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)
            $row = $list.RowCount++
            $list.Controls.Add($t, 0, $row); $list.Controls.Add($l, 1, $row)
        }
        $list.ResumeLayout()
    }
    $utc = [datetime]::UtcNow
    for ($i = 0; $i -lt $script:Accounts.Count; $i++) {
        $a = $script:Accounts[$i]; $state = $script:PixelmasState[$a.Name]
        $color = $script:C.Muted
        $text = if (!(Test-PixelmasEnabled $a)) { 'Skipped' }
                elseif (!$script:Bindings.ContainsKey($a.Name)) { 'Game not running' }
                elseif (!$script:chkPixelmas.Checked) { 'Ready' }
                elseif (!$state) { $color = $script:C.Amber; 'Waiting for its turn' }
                else {
                    $color = if ($state.Code -in 50, 51) { $script:C.Green } else { $script:C.Amber }
                    $min = [int][math]::Ceiling(($state.Next - $utc).TotalMinutes)
                    $state.Text.Substring(0, 1).ToUpper() + $state.Text.Substring(1) + $(if ($min -gt 0) { ". Next check in $min min" } else { '. Checking again soon' })
                }
        $l = $script:pixelmasList.GetControlFromPosition(1, $i)
        if ($l.Text -cne $text) { $l.Text = $text }
        if ($l.ForeColor.ToArgb() -ne $color.ToArgb()) { $l.ForeColor = $color }
    }
    $script:lblPixelmasNone.Visible = !$script:Accounts.Count
}

# Next Boss Rush check per account, from the saved deadlines.
function Update-BossTimers {
    $utc = [datetime]::UtcNow
    $lines = @(foreach ($a in $script:Accounts) {
        $ticks = $script:BossNext["account/$($a.Name)"]
        $when = if (!(Test-BossRushEnabled $a)) { 'off' }
                elseif ($ticks -gt $utc.Ticks) { 'next in {0} min' -f [int][math]::Ceiling([timespan]::FromTicks($ticks - $utc.Ticks).TotalMinutes) }
                elseif ($script:chkBoss.Checked) { 'due' } else { '-' }
        if ($script:chkFood.Checked -and (Get-FoodHours $a.Food)) {
            $ticks = $script:BossNext["food/account/$($a.Name)"]
            $when += if ($ticks -gt $utc.Ticks) { ',  food in {0} min' -f [int][math]::Ceiling([timespan]::FromTicks($ticks - $utc.Ticks).TotalMinutes) } else { ',  food due' }
        }
        "$($a.Name):  $when"
    })
    $fit = [math]::Max(5, [int][math]::Floor(($script:lblTimers.ClientSize.Height - $script:lblTimers.Padding.Vertical) / $script:lblTimers.Font.Height))
    if ($lines.Count -gt $fit) { $lines = @($lines[0..($fit - 2)]) + "+ $($lines.Count - $fit + 1) more (see the log)" }
    $script:lblTimers.Text = $lines -join "`n"
}

# ---------------------------------------------------------------- build the window
function Build-Form {
    $form = New-Object DarkChromeForm
    $script:form = $form
    $form.Text = 'Multi Roblox Manager'; $form.StartPosition = 'CenterScreen'; $form.ClientSize = New-Object System.Drawing.Size(1100, 848)
    $form.MinimumSize = New-Object System.Drawing.Size(1060, 734); $form.BackColor = $script:C.Bg; $form.ForeColor = $script:C.Fg; $form.Font = $script:Font
    $script:AppIcon = New-AppIcon; $form.Icon = $script:AppIcon

    function New-Grid($columns, $rows) {
        $g = New-Object System.Windows.Forms.TableLayoutPanel
        $g.Dock = 'Fill'; $g.BackColor = $script:C.Bg; $g.Margin = New-Object System.Windows.Forms.Padding(0)
        $g.ColumnCount = $columns.Count; $g.RowCount = $rows.Count
        foreach ($c in $columns) { [void]$g.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle($c[0], $c[1]))) }
        foreach ($r in $rows) { [void]$g.RowStyles.Add((New-Object System.Windows.Forms.RowStyle($r[0], $r[1]))) }
        $g
    }
    $gap = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
    # The strip on top stays; the tabs swap the page below it.
    $tl = New-Grid @(, @('Percent', 100)) @(@('Absolute', 38), @('Percent', 100))
    $main = New-Grid @(, @('Percent', 100)) @(@('Percent', 53), @('Percent', 47), @('Absolute', 196))
    $pagePixelmas = New-Card; $pagePixelmas.Visible = $false
    $script:Page = 'main'; $script:Pages = @{ main = $main; pixelmas = $pagePixelmas }
    $pageHost = New-Object System.Windows.Forms.Panel; $pageHost.Dock = 'Fill'; $pageHost.BackColor = $script:C.Bg; $pageHost.Margin = New-Object System.Windows.Forms.Padding(0)
    $pageHost.Controls.AddRange(@($main, $pagePixelmas)); $tl.Controls.Add($pageHost, 0, 1)
    $tl.Padding = New-Object System.Windows.Forms.Padding(14, 6, 14, 14)
    $form.Controls.Add($tl)

    # Custom dark titlebar so "Install new update" sits directly to the left of the minimize icon.
    $titleBar = New-Object System.Windows.Forms.Panel
    $titleBar.Dock = 'Top'; $titleBar.Height = 34; $titleBar.BackColor = [System.Drawing.Color]::Black
    $titleLeft = New-Object System.Windows.Forms.Panel
    $titleLeft.Dock = 'Fill'; $titleLeft.BackColor = [System.Drawing.Color]::Black
    $titleIcon = New-Object System.Windows.Forms.PictureBox
    $titleIcon.Image = $script:AppIcon.ToBitmap(); $titleIcon.SizeMode = 'Zoom'
    $titleIcon.Size = New-Object System.Drawing.Size(18, 18); $titleIcon.Location = New-Object System.Drawing.Point(12, 8)
    $titleLbl = New-Object System.Windows.Forms.Label
    $titleLbl.Text = 'Multi Roblox Manager'; $titleLbl.AutoSize = $true; $titleLbl.ForeColor = [System.Drawing.Color]::FromArgb(220, 220, 220)
    $titleLbl.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9); $titleLbl.Location = New-Object System.Drawing.Point(38, 9)
    $dragHandler = { param($s, $e) if ($e.Button -eq 'Left') { if ($e.Clicks -eq 2) { $script:form.ToggleMaximize() } else { $script:form.DragMove() } } }
    $titleLeft.Add_MouseDown($dragHandler); $titleIcon.Add_MouseDown($dragHandler); $titleLbl.Add_MouseDown($dragHandler)
    $titleLeft.Controls.AddRange(@($titleIcon, $titleLbl))

    $titleRight = New-Flow; $titleRight.Dock = 'Right'; $titleRight.AutoSize = $true; $titleRight.AutoSizeMode = 'GrowAndShrink'
    $titleRight.BackColor = [System.Drawing.Color]::Black
    $script:btnInstallUpdate = New-UpdateButton
    $script:btnInstallUpdate.Add_Click({ Invoke-ManualUpdate $PSScriptRoot })
    $btnMin = New-CaptionButton 'min' 'Minimize'
    $script:btnMax = New-CaptionButton 'max' 'Maximize'
    $btnCls = New-CaptionButton 'close' 'Close'
    $btnMin.Add_Click({ $script:form.WindowState = 'Minimized' })
    $script:btnMax.Add_Click({ $script:form.ToggleMaximize(); if ($script:btnMax) { $script:btnMax.Invalidate() } })
    $btnCls.Add_Click({ $script:form.Close() })
    $form.Add_Resize({ if ($script:btnMax) { $script:btnMax.Invalidate() } })
    $titleRight.Controls.AddRange(@($script:btnInstallUpdate, $btnMin, $script:btnMax, $btnCls))
    $titleBar.Controls.Add($titleLeft); $titleBar.Controls.Add($titleRight)
    $form.Controls.Add($titleBar)

    # status strip: directly on the manager background (no card box)
    $strip = New-Object System.Windows.Forms.Panel
    $strip.Dock = 'Fill'; $strip.BackColor = $script:C.Bg; $strip.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $left = New-Flow; $left.Dock = 'Fill'; $left.BackColor = $script:C.Bg; $left.Padding = New-Object System.Windows.Forms.Padding(2, 2, 0, 0)
    $script:tglLock = New-LockButton
    $script:tglLock.Add_Click({ Toggle-Lock })
    $left.Controls.Add($script:tglLock)
    $script:Tabs = @((New-TabButton 'Main' 'main'), (New-TabButton 'Pixelmas' 'pixelmas'))
    $left.Controls.AddRange($script:Tabs)
    $right = New-Flow; $right.Dock = 'Right'; $right.AutoSize = $true; $right.AutoSizeMode = 'GrowAndShrink'
    $right.BackColor = $script:C.Bg; $right.Padding = New-Object System.Windows.Forms.Padding(0, 6, 4, 0)
    function New-Stat($title) {
        $t = New-Label $title $true; $t.Margin = New-Object System.Windows.Forms.Padding(18, 0, 4, 0)
        $v = New-Label '' $false; $v.Font = $script:FontBold; $v.Margin = New-Object System.Windows.Forms.Padding(0)
        $right.Controls.AddRange(@($t, $v))
        @{ Value = $v }
    }
    $script:statClients = New-Stat 'Clients:'; $script:statRam = New-Stat 'Roblox RAM:'; $script:statFree = New-Stat 'Free RAM:'
    $strip.Controls.Add($left); $strip.Controls.Add($right)
    $tl.Controls.Add($strip, 0, 0)

    # accounts
    $pa = New-Card; $pa.Margin = $gap
    $script:lvAccts = New-DarkList @(@('Account', 180), @('Browser / profile', 190), @('Auto-rejoin', 130), @('Boss Rush', 160), @('Auto Feed', 200), @('Status', 200))
    $bAdd = New-IconButton 'add' 'Add account'; $bEdit = New-IconButton 'edit' 'Edit account'; $bDup = New-IconButton 'duplicate' 'Duplicate account'
    $bDel = New-IconButton 'remove' 'Remove account'; $bDel.ForeColor = $script:C.Red
    $bStop = New-IconButton 'stop' 'Stop'; $bLaunch = New-IconButton 'launch' 'Launch'
    $bLaunchAll = New-IconButton 'launch-all' 'Launch all'; $bLaunchAll.ForeColor = [System.Drawing.ColorTranslator]::FromHtml('#34d399')
    $headA = New-CardHead 'Accounts' @($bAdd, $bEdit, $bDup, $bDel, $bStop, $bLaunch, $bLaunchAll)
    $script:noteAccts = $headA.Note
    $script:lblSaved = New-Label '' $false; $script:lblSaved.Font = $script:FontBold; $script:lblSaved.ForeColor = $script:C.Green
    $script:lblSaved.Margin = New-Object System.Windows.Forms.Padding(4, 9, 0, 0); $script:lblSaved.UseMnemonic = $false
    $script:noteAccts.Parent.Controls.Add($script:lblSaved)
    $opt = New-Flow; $opt.Dock = 'Bottom'; $opt.Height = 36; $opt.Padding = New-Object System.Windows.Forms.Padding(9, 4, 0, 0)
    $script:chkRejoin = New-Toggle 'Rejoin after' ([bool]$script:Cfg.Rejoin); $script:chkRejoin.Margin = New-Object System.Windows.Forms.Padding(0, 3, 4, 0)
    function New-Num($min, $max, $value, $width) {
        $n = New-Object System.Windows.Forms.NumericUpDown; $n.Minimum = $min; $n.Maximum = $max; $n.Width = $width
        $n.Value = [math]::Max($min, [math]::Min($max, $value))   # a hand-edited config.json can be out of range
        $n
    }
    $script:numDelay = New-Num 3 600 ([int]$script:Cfg.DelaySec) 56
    $script:numMax = New-Num 1 50 ([int]$script:Cfg.MaxTries) 50
    $boxDelay = New-Object SmoothInputBox
    $boxDelay.Size = New-Object System.Drawing.Size(52, 26); $boxDelay.Margin = New-Object System.Windows.Forms.Padding(4, 2, 4, 0)
    $boxDelay.BackColor = $script:C.Panel
    $script:txtDelayOpt = New-Object System.Windows.Forms.TextBox
    $script:txtDelayOpt.BorderStyle = 'None'; $script:txtDelayOpt.MaxLength = 3; $script:txtDelayOpt.TextAlign = 'Center'
    $script:txtDelayOpt.Font = $script:FontBold; $script:txtDelayOpt.ForeColor = $script:C.Fg; $script:txtDelayOpt.BackColor = $script:C.Bg
    $script:txtDelayOpt.Location = New-Object System.Drawing.Point(6, 5); $script:txtDelayOpt.Width = 40
    $script:txtDelayOpt.Text = [string][int]$script:numDelay.Value
    $script:txtDelayOpt.Add_KeyPress({ param($s, $e)
        if ($e.KeyChar -eq [char]13) { $e.Handled = $true; $script:lvAccts.Focus(); return }
        if (-not [char]::IsDigit($e.KeyChar) -and -not [char]::IsControl($e.KeyChar)) { $e.Handled = $true }
    })
    $script:txtDelayOpt.Add_TextChanged({ param($s, $e)
        $v = 0
        if ([int]::TryParse($s.Text, [ref]$v) -and $v -ge 3 -and $v -le 600 -and $script:numDelay.Value -ne $v) { $script:numDelay.Value = $v }
    })
    $script:txtDelayOpt.Add_Leave({ param($s, $e)
        $v = 0
        if (-not [int]::TryParse($s.Text, [ref]$v)) { $v = [int]$script:numDelay.Value }
        $v = [math]::Max(3, [math]::Min(600, $v))
        $s.Text = [string]$v
        if ($script:numDelay.Value -ne $v) { $script:numDelay.Value = $v }
    })
    $boxDelay.Bind($script:txtDelayOpt)
    $script:Tips.SetToolTip($script:txtDelayOpt, 'Seconds to wait before rejoining (3-600)')
    $lblSec = New-Label 's' $true; $lblSec.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)
    $pickMax = New-NumberChoice $script:numMax 'tries' @(1, 2, 3, 5, 10, 20, 50)
    $pickMax.Margin = New-Object System.Windows.Forms.Padding(6, 2, 30, 0)
    $script:chkClose = New-Toggle 'Close browser' ([bool]$script:Cfg.CloseBrowser); $script:chkClose.Margin = New-Object System.Windows.Forms.Padding(0, 3, 28, 0)
    $script:chkAuto = New-Toggle 'Launch on start' ([bool]$script:Cfg.AutoLaunch); $script:chkAuto.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 0)
    $opt.Controls.AddRange(@($script:chkRejoin, $boxDelay, $lblSec, $pickMax, $script:chkClose, $script:chkAuto))
    $pa.Controls.Add((New-SlimScroll $script:lvAccts 26)); $pa.Controls.Add($opt); $pa.Controls.Add($headA.Panel)
    $main.Controls.Add($pa, 0, 0)

    # running clients
    $pc = New-Card; $pc.Margin = $gap
    $script:lvClients = New-DarkList @(@('PID', 80), @('Account', 160), @('Uptime', 90), @('RAM', 95), @('Priority', 115), @('Window', 190), @('Status', 300))
    $bClose = New-IconButton 'close-selected' 'Close selected client'; $bCloseAll = New-IconButton 'close-all' 'Close all clients'; $bCloseAll.ForeColor = $script:C.Red
    $script:cmbScreen = New-Object System.Windows.Forms.ComboBox; $script:cmbScreen.DropDownStyle = 'DropDownList'
    Update-Screens
    $pickScreen = New-ChoiceButton @{ Combo = $script:cmbScreen }
    $pickScreen.Margin = New-Object System.Windows.Forms.Padding(14, 3, 10, 0)
    Update-Choice $pickScreen
    $pickScreen.Add_Click({ param($s, $e)
        Update-Screens; Update-Choice $s
        Show-DarkMenu $s @($s.Tag.Combo.Items) $s.Tag.Combo.SelectedIndex
    })
    $bTile = New-IconButton 'tile' 'Tile windows'
    $headC = New-CardHead 'Clients' @($bClose, $bCloseAll, $pickScreen, $bTile)
    $script:noteClients = $headC.Note
    $pc.Controls.Add((New-SlimScroll $script:lvClients 26)); $pc.Controls.Add($headC.Panel)
    $main.Controls.Add($pc, 0, 1)

    # bottom row: Boss Rush, app settings, log
    $bottom = New-Grid @(@('Absolute', 350), @('Absolute', 200), @('Percent', 100)) @(, @('Percent', 100))
    $boss = New-Card; $boss.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
    $script:chkBoss = New-Toggle 'Auto 1h' ([bool]$script:Cfg.BossRush); $script:chkBoss.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)
    $script:chkFood = New-Toggle 'Feed' ([bool]$script:Cfg.AutoFeed); $script:chkFood.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $headB = New-CardHead 'Boss Rush' @($script:chkBoss, $script:chkFood)
    $script:lblBoss = New-Object System.Windows.Forms.Label
    $script:lblBoss.Dock = 'Top'; $script:lblBoss.Height = 22; $script:lblBoss.Padding = New-Object System.Windows.Forms.Padding(9, 0, 9, 0)
    $script:lblBoss.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 8.5); $script:lblBoss.ForeColor = $script:C.Muted; $script:lblBoss.UseCompatibleTextRendering = $false; $script:lblBoss.Visible = $false
    $script:lblTimers = New-Object System.Windows.Forms.Label
    $script:lblTimers.Dock = 'Fill'; $script:lblTimers.Padding = New-Object System.Windows.Forms.Padding(9, 4, 9, 0); $script:lblTimers.UseMnemonic = $false
    $script:lblTimers.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 10.5); $script:lblTimers.UseCompatibleTextRendering = $false
    $boss.Controls.Add($script:lblTimers); $boss.Controls.Add($script:lblBoss); $boss.Controls.Add($headB.Panel)
    $bottom.Controls.Add($boss, 0, 0)

    $appCard = New-Card; $appCard.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
    $headS = New-CardHead 'Settings' $null
    $opts = New-Flow; $opts.Dock = 'Fill'; $opts.FlowDirection = 'TopDown'; $opts.Padding = New-Object System.Windows.Forms.Padding(9, 2, 0, 0)
    $script:chkPrio = New-Toggle 'Low priority' ([bool]$script:Cfg.LowPriority)
    $script:chkTray = New-Toggle 'Tray' ([bool]$script:Cfg.MinTray)
    $script:chkWin = New-Toggle 'Autostart' (Get-Autostart)
    $opts.Controls.AddRange(@($script:chkPrio, $script:chkTray, $script:chkWin))
    $appCard.Controls.Add($opts); $appCard.Controls.Add($headS.Panel)
    $bottom.Controls.Add($appCard, 1, 0)

    $logCard = New-Card
    $headL = New-CardHead 'Log' $null
    $script:txtLog = New-Object System.Windows.Forms.RichTextBox
    $script:txtLog.ReadOnly = $true; $script:txtLog.ScrollBars = 'Vertical'; $script:txtLog.Dock = 'Fill'; $script:txtLog.DetectUrls = $false
    $script:txtLog.BackColor = $script:C.Panel; $script:txtLog.ForeColor = $script:C.Muted; $script:txtLog.Font = $script:FontMono; $script:txtLog.BorderStyle = 'None'
    $logPad = New-Object System.Windows.Forms.Panel; $logPad.Dock = 'Fill'; $logPad.Padding = New-Object System.Windows.Forms.Padding(9, 0, 3, 0)
    $logPad.Controls.Add((New-SlimScroll $script:txtLog 0))
    $logCard.Controls.Add($logPad); $logCard.Controls.Add($headL.Panel)
    $script:txtLog.BackColor = $script:C.Panel
    $bottom.Controls.Add($logCard, 2, 0)
    $main.Controls.Add($bottom, 0, 2)

    # Pixelmas tab
    $script:chkPixelmas = New-Toggle 'Auto raid' ([bool]$script:Cfg.Pixelmas); $script:chkPixelmas.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $headP = New-CardHead 'Pixelmas' @($script:chkPixelmas)
    $headP.Note.Text = 'limited event'
    $about = New-Object System.Windows.Forms.Label
    $about.Dock = 'Top'; $about.Height = 62; $about.Padding = New-Object System.Windows.Forms.Padding(9, 4, 9, 0); $about.Font = $script:Font; $about.ForeColor = $script:C.Muted; $about.UseCompatibleTextRendering = $false
    $about.Text = "Opens Pixelmas > Raid, pages to Blizzard and presses Play Solo on every account you leave on.`nLeaves any other raid first. A game that is not in a raid has to be on the wave screen. Boss Rush still goes first when it is due."
    $script:pixelmasList = New-Object System.Windows.Forms.TableLayoutPanel
    $script:pixelmasList.Dock = 'Fill'; $script:pixelmasList.ColumnCount = 2; $script:pixelmasList.AutoScroll = $true; $script:pixelmasList.Padding = New-Object System.Windows.Forms.Padding(12, 4, 9, 4)
    foreach ($i in 1, 2) { [void]$script:pixelmasList.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize'))) }
    $script:lblPixelmasNone = New-Label 'Add an account on the Main tab first.' $true
    $script:lblPixelmasNone.AutoSize = $false; $script:lblPixelmasNone.Dock = 'Top'; $script:lblPixelmasNone.Height = 26; $script:lblPixelmasNone.Padding = New-Object System.Windows.Forms.Padding(9, 0, 0, 0)
    $pagePixelmas.Controls.Add($script:pixelmasList); $pagePixelmas.Controls.Add($script:lblPixelmasNone); $pagePixelmas.Controls.Add($about); $pagePixelmas.Controls.Add($headP.Panel)

    $hints = @(
        @($script:chkRejoin, 'Auto-rejoin when a client closes or disconnects'), @($script:numDelay, 'Seconds to wait before rejoining'),
        @($script:numMax, 'Rejoin tries in a row'), @($script:chkClose, 'Close the browser window once the game opens'),
        @($script:chkAuto, 'Launch all accounts when the manager starts'), @($script:chkPrio, 'Run Roblox clients at lower priority'),
        @($script:chkTray, 'Minimize to the tray'), @($script:chkWin, 'Start with Windows'), @($script:chkBoss, 'Auto Boss Rush every hour'),
        @($script:chkFood, 'Auto Feed: keep each account on its own food. Turning it on checks everyone now'),
        @($script:chkPixelmas, 'Pixelmas event: solo the Krampus raid on Blizzard. Turning it on checks everyone now'))
    foreach ($h in $hints) { $script:Tips.SetToolTip($h[0], $h[1]) }

    # ---- actions
    $bClose.Add_Click({
        foreach ($it in @($script:lvClients.SelectedItems)) {
            $id = $it.Tag.Pid
            foreach ($k in @($script:Bindings.Keys)) { if ($script:Bindings[$k].Pid -eq $id) { $script:Bindings.Remove($k); $script:Due.Remove($k) } }   # user closed it: no auto-rejoin
            try { Stop-Process -Id $id -Force -ErrorAction Stop; Write-Log "Closed client PID $id." } catch { Write-Log "Could not close PID ${id}: $($_.Exception.Message)" }
        }
    })
    $bCloseAll.Add_Click({
        $n = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue).Count
        if ($n -or $script:Queue.Count -or $script:Pending.Count -or $script:Due.Count) {
            $msg = if ($n) { "$(if ($n -eq 1) { 'Close the 1 open Roblox client?' } else { "Close all $n Roblox clients?" })`n`nWaiting launches and rejoins are cancelled too." }
            else { 'No Roblox client is open. Cancel all waiting launches and rejoins?' }
            $ans = [System.Windows.Forms.MessageBox]::Show($msg, 'Multi Roblox', 'YesNo', 'Question', 'Button2')
            if ($ans -ne 'Yes') { return }
        }
        $script:Bindings.Clear(); $script:Due.Clear(); $script:Pending.Clear(); $script:Queue.Clear()
        Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Write-Log 'Closed all Roblox clients.'
    })
    $bAdd.Add_Click({
        $r = Show-AccountDialog $null
        if ($r) { [void]$script:Accounts.Add($r); Save-Config; Set-Saved $r.Name; Write-Log "Added account '$($r.Name)'." }
    })
    $edit = {
        $it = $script:lvAccts.SelectedItems | Select-Object -First 1
        if (-not $it) { return }
        $a = Find-Account $it.Text
        $r = Show-AccountDialog $a
        if ($r) {
            $old = $a.Name
            # A changed food is checked soon instead of waiting out the old timer.
            if ($a.Food -ne $r.Food -or $a.FoodType -ne $r.FoodType) { $script:BossNext.Remove("food/account/$old") }
            if ($a.Fps -ne $r.Fps -and $script:Bindings.ContainsKey($old)) { Write-Log "'$($r.Name)': the new Max FPS applies the next time it launches." }
            if ([bool]$a.Mute -ne $r.Mute -and $script:Bindings.ContainsKey($old)) { Write-Log "'$($r.Name)': the new mute setting applies the next time it launches." }
            foreach ($k in 'Name', 'Browser', 'Profile', 'Url', 'Rejoin', 'Delay', 'BossRush', 'NewAccount', 'Raid', 'Food', 'FoodType', 'Fps', 'Mute') { $a[$k] = $r[$k] }
            if ($old -ne $r.Name) {
                foreach ($tbl in $script:Bindings, $script:Due, $script:Tries, $script:LastActivity, $script:AfkRetryAt, $script:PixelmasState) { if ($tbl.ContainsKey($old)) { $tbl[$r.Name] = $tbl[$old]; $tbl.Remove($old) } }
                foreach ($kind in 'account/', 'raid/account/', 'food/account/') {   # Boss Rush, raid and food timers
                    if ($script:BossNext.ContainsKey("$kind$old")) { $script:BossNext["$kind$($r.Name)"] = $script:BossNext["$kind$old"]; $script:BossNext.Remove("$kind$old") }
                }
                foreach ($p in $script:Pending) { if ($p.Name -eq $old) { $p.Name = $r.Name } }
                foreach ($q in $script:Queue) { if ($q.Name -eq $old) { $q.Name = $r.Name } }
            }
            Save-Config
            Set-Saved $r.Name
        }
    }
    $bEdit.Add_Click($edit)
    $script:lvAccts.Add_DoubleClick($edit)
    $bDel.Add_Click({
        $names = @($script:lvAccts.SelectedItems | ForEach-Object { $_.Text })   # taken now: the list can refresh while the question is open
        if (-not $names.Count) { return }
        $msg = if ($names.Count -eq 1) { "Remove account '$($names[0])'?`n`nIts settings are deleted, and its game is closed if it is running." }
        else { "Remove these $($names.Count) accounts?`n`n$($names -join ', ')`n`nTheir settings are deleted, and their games are closed if they are running." }
        $ans = [System.Windows.Forms.MessageBox]::Show($msg, 'Multi Roblox', 'YesNo', 'Question', 'Button2')
        if ($ans -ne 'Yes') { return }
        foreach ($n in $names) {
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
        $copy = @{}; foreach ($k in 'Name', 'Browser', 'Profile', 'Url', 'Rejoin', 'Delay', 'BossRush', 'NewAccount', 'Raid', 'Food', 'FoodType', 'Fps', 'Mute') { $copy[$k] = $a[$k] }
        $base = "$($a.Name) copy"; $n = $base; $i = 2
        while (Find-Account $n) { $n = "$base $i"; $i++ }
        $copy.Name = $n
        $r = Show-AccountDialog $copy
        if ($r) { $r.Pixelmas = Test-PixelmasEnabled $a; [void]$script:Accounts.Add($r); Save-Config; Set-Saved $r.Name; Write-Log "Added account '$($r.Name)' (copy of '$($a.Name)')." }
    })
    $bTile.Add_Click({ try { [void](Invoke-Tile) } catch { Write-Log $_.Exception.Message } })

    # Right-click context menus for Accounts & Clients lists. Script-wide, because the handlers run after this function has ended.
    $script:acctMenu = $acctMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $acctMenu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
    $acctMenu.ShowImageMargin = $false; $acctMenu.Font = $script:Font; $acctMenu.Padding = New-Object System.Windows.Forms.Padding(2, 4, 2, 4)
    foreach ($entry in @(@('Launch', $bLaunch), @('Stop', $bStop), @('Edit account', $bEdit), @('Duplicate', $bDup), @('Remove', $bDel))) {
        $mi = $acctMenu.Items.Add($entry[0]); $mi.ForeColor = if ($entry[0] -eq 'Remove') { $script:C.Red } else { $script:C.Fg }
        $mi.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4); $mi.Tag = $entry[1]
        $mi.Add_Click({ param($s, $e) $s.Tag.PerformClick() })
    }
    # Works on every selected account. Its text and Tag (mute or unmute) are set when the menu opens.
    $script:muteItem = $mi = New-Object System.Windows.Forms.ToolStripMenuItem
    $mi.ForeColor = $script:C.Fg; $mi.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $mi.Add_Click({ param($s, $e) Set-SelectedMute ([bool]$s.Tag) })
    $acctMenu.Items.Insert(4, $mi)
    $script:lvAccts.Add_MouseUp({ param($s, $e)
        if ($e.Button -ne 'Right' -or $s.SelectedItems.Count -eq 0) { return }
        $loud = @(Get-SelectedAccounts | Where-Object { -not $_.Mute }).Count
        $script:muteItem.Tag = $loud -gt 0; $script:muteItem.Text = if ($loud) { 'Mute' } else { 'Unmute' }
        $script:acctMenu.Show($s, $e.Location)
    })

    $script:clientMenu = $clientMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $clientMenu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
    $clientMenu.ShowImageMargin = $false; $clientMenu.Font = $script:Font; $clientMenu.Padding = New-Object System.Windows.Forms.Padding(2, 4, 2, 4)
    $miCloseClient = $clientMenu.Items.Add('Close client'); $miCloseClient.ForeColor = $script:C.Red
    $miCloseClient.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4); $miCloseClient.Tag = $bClose
    $miCloseClient.Add_Click({ param($s, $e) $s.Tag.PerformClick() })
    $script:lvClients.Add_MouseUp({ param($s, $e)
        if ($e.Button -eq 'Right' -and $s.SelectedItems.Count -gt 0) { $script:clientMenu.Show($s, $e.Location) }
    })

    # Enable hover-to-scroll on lists and log without needing to click first
    if (-not $script:HoverWheelInstalled) {
        [System.Windows.Forms.Application]::AddMessageFilter((New-Object HoverWheelFilter))
        $script:HoverWheelInstalled = $true
    }

    # ---- tray icon
    $script:notify = New-Object System.Windows.Forms.NotifyIcon
    $script:notify.Icon = $script:AppIcon; $script:notify.Text = 'Multi Roblox Manager'; $script:notify.Visible = $true
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miShow = $menu.Items.Add('Show'); $miExit = $menu.Items.Add('Exit')
    $script:notify.ContextMenuStrip = $menu
    $script:OpenState = 'Normal'   # normal or maximized, to come back the same way
    $script:ShowMain = { $script:form.Show(); if ($script:form.WindowState -eq 'Minimized') { $script:form.WindowState = $script:OpenState }; $script:form.Activate() }
    $miShow.Add_Click($script:ShowMain); $script:notify.Add_DoubleClick($script:ShowMain)
    $miExit.Add_Click({ $script:form.Close() })
    $form.Add_Resize({
        if ($script:form.WindowState -ne 'Minimized') { $script:OpenState = $script:form.WindowState }
        elseif ($script:chkTray.Checked) { $script:form.Hide() }
    })

    $script:chkBoss.Add_CheckedChanged({
        $script:BossLayout = $null
        if (!$script:chkBoss.Checked) { $script:Boss.Abort = $true }
        Save-Config
        Set-BossUi
    })
    $script:chkFood.Add_CheckedChanged({
        $script:BossLayout = $null
        if ($script:chkFood.Checked) { Reset-FeedTimers } else { $script:Boss.Abort = $true }
        Save-Config
        Set-BossUi
    })
    $script:chkPixelmas.Add_CheckedChanged({
        $script:BossLayout = $null
        if ($script:chkPixelmas.Checked) { Reset-PixelmasTimers } else { $script:Boss.Abort = $true }
        Save-Config
        Set-Page $script:Page
        Set-BossUi
    })
    foreach ($c in $script:chkPrio, $script:chkRejoin, $script:chkTray, $script:chkAuto, $script:chkClose) { $c.Add_CheckedChanged({ Save-Config; Set-BossUi }) }
    foreach ($c in $script:numDelay, $script:numMax) { $c.Add_ValueChanged({ Save-Config; Set-BossUi }) }
    $script:chkWin.Add_CheckedChanged({
        try { Set-Autostart $script:chkWin.Checked; Write-Log $(if ($script:chkWin.Checked) { 'Will start with Windows (minimized).' } else { 'Will no longer start with Windows.' }) }
        catch { Write-Log "Could not change the startup setting: $($_.Exception.Message)" }
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    # InTick: a Boss Rush run waits with DoEvents inside a tick; skip the ticks that fire meanwhile
    $timer.Add_Tick({
        if ($script:ShowSignal -and $script:ShowSignal.WaitOne(0)) { & $script:ShowMain }   # the manager was opened a second time
        if ($script:InTick) { return }
        $script:InTick = $true
        try { Update-Tick } catch { Write-Log "Update error: $($_.Exception.Message)" } finally { $script:InTick = $false }
    })
    $script:timer = $timer

    $form.Add_FormClosing({ param($s, $e)
        # Windows shutting down must not wait for an answer.
        if (-not $Snapshot -and -not $script:UpdatingRestart -and $e.CloseReason -ne 'WindowsShutDown' -and ($script:Bindings.Count -gt 0 -or $script:Due.Count -gt 0)) {
            $ans = [System.Windows.Forms.MessageBox]::Show("Accounts are running. Closing the manager turns off the multi-instance lock and auto-rejoin (the Roblox clients themselves keep running).`n`nClose anyway?",
                'Multi Roblox', 'YesNo', 'Question')
            if ($ans -ne 'Yes') { $e.Cancel = $true; return }
        }
        Stop-UpdateJob
        [UiAnimator]::Shutdown()
        $script:Boss.Abort = $true
        $script:timer.Stop(); if (-not $Snapshot) { Restore-FpsCap; Restore-Volume }; Save-Config; Disable-Lock
        $script:notify.Visible = $false; $script:notify.Dispose()
    })
    $form.Add_Shown({
        if (Enable-Lock) { Write-Log 'Multi-instance lock acquired. Add accounts below, or launch Roblox yourself.' }
        else { Write-Log 'Roblox is already running, so the lock is OFF. Click Multi-instance to close it and turn the lock on.' }
        if ($script:ConfigProblem) { Write-Log $script:ConfigProblem }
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
    if (-not $Snapshot) {
        # Two managers would overwrite each other's config.json, so a second one shows the first and exits.
        # An update starts the new manager just before the old one closes, so wait a moment for it.
        $first = $false; $asked = $false; $wait = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $script:ShowSignal = New-Object System.Threading.EventWaitHandle($false, 'AutoReset', 'Local\MultiRobloxManager-Show', [ref]$first)
            if ($first) { break }
            if (-not $asked) { $asked = $script:ShowSignal.Set() }
            $script:ShowSignal.Dispose()
            if ($wait.Elapsed.TotalSeconds -ge 5) { return }
            Start-Sleep -Milliseconds 250
        }
    }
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
