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
param([string]$Snapshot,    # dev/test only: saves a screenshot of the window to this path and exits
      [string]$SnapshotDir, # dev/test only: saves screenshots of all views to this directory and exits
      [switch]$Minimized,   # used by "Start with Windows"
      [switch]$TileOnly,
      [switch]$Preview)     # dev/test only: opens alongside another running manager without saving config, locking, rejoining, or running macros

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, PresentationCore, PresentationFramework, WindowsBase
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ConfigPath = Join-Path $PSScriptRoot 'config.json'
$script:ConfigLinkProblem = $null
$cfgLink = Join-Path $PSScriptRoot 'config.path.json'   # optional: {"Path": "..."} makes this copy use another copy's config.json
if (Test-Path -LiteralPath $cfgLink) {
    try {
        $lp = (Get-Content -LiteralPath $cfgLink -Raw -Encoding UTF8 | ConvertFrom-Json).Path
        if ($lp) {
            $script:ConfigPath = if ([IO.Path]::IsPathRooted($lp)) { $lp } else { [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $lp)) }
            if (-not (Test-Path -LiteralPath $script:ConfigPath)) { $script:ConfigLinkProblem = "Warning: config.path.json points to $($script:ConfigPath), which was not found. Check the path: starting with no accounts." }
        } else { throw 'it has no Path' }
    } catch {
        $script:ConfigLinkProblem = "config.path.json could not be used, so this copy has its own config.json. In the path, write \\ or / instead of a single \. ($($_.Exception.Message))"
    }
}
$script:Accounts   = New-Object System.Collections.ArrayList   # hashtables: Name, Browser, Profile, Url, Rejoin
$script:Cfg        = @{ LowPriority = $true; Rejoin = $true; DelaySec = 15; MaxTries = 5; LowRamGb = 3; MinTray = $false; AutoLaunch = $false
                       RefreshSec = 12; RefreshTries = 2; CloseBrowser = $true   # no client after RefreshSec s -> press F5 in the browser window (up to RefreshTries times; 0 = off)
                       BossRush = $false; AutoFeed = $false; Pixelmas = $false; RaidWatch = $false; RaidAlerts = 'best'; ActiveMacro = 'apl'; MacrosPaused = $false }
$script:ActivePage       = 'accounts'
$script:AplSubTab        = 'bossrush'
$script:SidebarCollapsed = $false
$script:SidebarWidthCur  = 228.0
$script:SidebarWidthTgt  = 228.0
$script:LogEntries       = New-Object System.Collections.ArrayList
$script:MacroGames       = @(
    @{ Key = 'apl'; Name = 'Anime Pixel Legend'; PageId = 'macro_apl' }
)
$script:MacroRowControls   = @()
$script:MacroListSignature = ''
$script:NavButtons         = @{}
$script:Pages              = @{}
$script:HeaderActions      = @{}
$script:BossSteps  = New-Object System.Collections.ArrayList   # hashtables: X, Y (0..1 of the client area), Wait (ms to wait after the click)
$script:Boss       = @{ Recording = $false; Running = $false; Abort = $false; LastClick = $null; WasDown = $false; Elemental = $false; ElementalAccount = $null }
$script:ElementalWatchReady = $false
try {
    if (-not ('ElementalWatch' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'ElementalWatch.cs') -ReferencedAssemblies System.Drawing
    }
    $script:ElementalWatchReady = $true
} catch {
    $script:ElementalWatchReady = $false
}
$script:MiscRowControls = @()
$script:MiscListSignature = ''
. (Join-Path $PSScriptRoot 'BossSchedule.ps1')
. (Join-Path $PSScriptRoot 'AutoUpdate.ps1')
. (Join-Path $PSScriptRoot 'FpsCap.ps1')
. (Join-Path $PSScriptRoot 'Mute.ps1')
. (Join-Path $PSScriptRoot 'Frozen.ps1')
. (Join-Path $PSScriptRoot 'RaidView.ps1')
$script:InTick     = $false
$script:Logs      = @{}   # client pid -> @{ Path; Pos; Reason; At; Tries; Killed }  (Roblox log watching = disconnect detection)
$script:Mutex      = $null
$script:Bindings   = @{}   # account name -> @{ Pid; At; Key }
$script:Pending    = New-Object System.Collections.ArrayList   # @{ Name; Time; Hinted } launches waiting for a client
$script:StoppedLaunches = New-Object System.Collections.ArrayList   # Pending entries + HoldUntil: stopped before their game opened, so it may still show up
$script:Strays     = @{}   # pids of games that belong to a stopped or timed-out launch; no account may claim them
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
    Btn = RGB '#15161a'; BtnHot = RGB '#23252b'; Fg = RGB '#c8ccd4'; FgStrong = RGB '#d4d8e0'; Muted = RGB '#8f95a0'
    HeaderText = RGB '#848a94'; Dim = RGB '#737882'
    Accent = RGB '#d4d8e0'; Green = RGB '#86b89c'; Red = RGB '#e0808a'; Amber = RGB '#d3b172'
    Line = RGB '#1d1f24'; New = RGB '#14201a'; Backdrop = RGB '#000000'; GreenLine = RGB '#285c4a'; RedLine = RGB '#6b323c'
}

# Register bundled static Inter TTF fonts privately for BOTH Win32 GDI (TextBox) and GDI+ (System.Drawing.Font).
$script:FontDir = Join-Path $PSScriptRoot 'fonts'
$script:HasBundledInter = $false
$script:PrivateFonts = $null
$script:FontFamMap = @{}
if (Test-Path -LiteralPath $script:FontDir) {
    if (-not ('FontBoot' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FontBoot {
    [DllImport("gdi32.dll", CharSet = CharSet.Unicode)]
    public static extern int AddFontResourceEx(string lpszFilename, uint fl, IntPtr pdv);
    public const uint FR_PRIVATE = 0x10;
}
'@
    }
    $ttfs = @(Get-ChildItem -LiteralPath $script:FontDir -Filter '*.ttf' -ErrorAction SilentlyContinue | Sort-Object Name)
    $added = 0
    $script:PrivateFonts = New-Object System.Drawing.Text.PrivateFontCollection
    foreach ($t in $ttfs) {
        if ([FontBoot]::AddFontResourceEx($t.FullName, [FontBoot]::FR_PRIVATE, [IntPtr]::Zero) -gt 0) { $added++ }
        $script:PrivateFonts.AddFontFile($t.FullName)
    }
    foreach ($fm in $script:PrivateFonts.Families) {
        $script:FontFamMap[$fm.Name] = $fm
    }
    if ($added -gt 0 -and $script:FontFamMap.ContainsKey('Inter') -and $script:FontFamMap.ContainsKey('Inter Medium') -and $script:FontFamMap.ContainsKey('Inter SemiBold')) {
        $script:HasBundledInter = $true
    }
}
if ($script:HasBundledInter) {
    $script:BaseFontName   = 'Inter'
    $script:MediumFontName = 'Inter Medium'
    $script:SemiFontName   = 'Inter SemiBold'
    $script:F = @{
        Reg12  = New-Object System.Drawing.Font($script:FontFamMap['Inter'], 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Med12  = New-Object System.Drawing.Font($script:FontFamMap['Inter Medium'], 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Semi12 = New-Object System.Drawing.Font($script:FontFamMap['Inter SemiBold'], 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Semi14 = New-Object System.Drawing.Font($script:FontFamMap['Inter SemiBold'], 15, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Semi11 = New-Object System.Drawing.Font($script:FontFamMap['Inter SemiBold'], 12, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Reg11  = New-Object System.Drawing.Font($script:FontFamMap['Inter'], 12, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Bold10 = New-Object System.Drawing.Font($script:FontFamMap['Inter'], 11, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    }
} else {
    $script:BaseFontName   = 'Segoe UI'
    $script:MediumFontName = 'Segoe UI'
    $script:SemiFontName   = 'Segoe UI Semibold'
    $script:F = @{
        Reg12  = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Med12  = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Semi12 = New-Object System.Drawing.Font('Segoe UI Semibold', 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Semi14 = New-Object System.Drawing.Font('Segoe UI Semibold', 15, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Semi11 = New-Object System.Drawing.Font('Segoe UI Semibold', 12, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Reg11  = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        Bold10 = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    }
}
$script:F.NameBox = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)   # typing a name with letters Inter lacks
$script:Font     = $script:F.Reg12
$script:FontBold = $script:F.Semi12
$script:FontMono = $script:F.Reg12
$script:IsSnapshot = [bool]($Snapshot -or $SnapshotDir)
$script:IsPreview  = [bool]$Preview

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
    [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
    // Windows' own "Not responding": the window has not answered for 5 seconds. Returns at once, unlike Process.Responding.
    public static bool IsHung(long hwnd) { return IsHungAppWindow(new IntPtr(hwnd)); }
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
            bool hung = IsHungAppWindow(hwnd);   // moving a frozen window waits until it answers, so only leave it the request
            if (IsIconic(hwnd) || IsZoomed(hwnd)) { if (hung) ShowWindowAsync(hwnd, 9); else ShowWindow(hwnd, 9); }   // SW_RESTORE
            uint flags = 0x0010 | 0x0040; // NOACTIVATE | SHOWWINDOW
            if (hung) flags |= 0x4000; // ASYNCWINDOWPOS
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
    $iconFont = if ($script:HasBundledInter) { New-Object System.Drawing.Font($script:FontFamMap['Inter SemiBold'], 14) } else { New-Object System.Drawing.Font('Segoe UI Semibold', 14) }
    $g.DrawString('M', $iconFont, [System.Drawing.Brushes]::Black, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
    $iconFont.Dispose()
    $g.Dispose()
    [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

# ---------------------------------------------------------------- config
function Import-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return }
    try {
        $j = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
        if ($null -eq $j) { throw 'config.json is empty' }
        foreach ($k in 'LowPriority', 'Rejoin', 'DelaySec', 'MaxTries', 'LowRamGb', 'MinTray', 'AutoLaunch', 'RefreshSec', 'RefreshTries', 'CloseBrowser', 'BossRush', 'AutoFeed', 'Pixelmas', 'RaidWatch', 'MacrosPaused') {
            if ($null -eq $j.$k -or ($script:Cfg[$k] -isnot [bool] -and $null -eq ($j.$k -as [double]))) { continue }   # a number that isn't one keeps its default
            $script:Cfg[$k] = $j.$k
        }
        if ($null -ne $j.PSObject.Properties['RaidAlerts'] -and "$($j.RaidAlerts)" -in 'best', 'mythic', 'off') {
            $script:Cfg.RaidAlerts = "$($j.RaidAlerts)"
        }
        if ($null -ne $j.PSObject.Properties['ActiveMacro'] -and $null -ne $j.ActiveMacro) {
            $am = [string]$j.ActiveMacro
            if ($am -eq '' -or $am -eq 'apl') { $script:Cfg.ActiveMacro = $am }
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
                                              ElementalLimit = Get-ElementalLimit $a.ElementalLimit
                                              Fps = Get-FpsCap $a.Fps; Mute = [bool]$a.Mute })
            }
        }
        if (-not $script:IsSnapshot) { Restore-ClientLinks $j.ClientLinks @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue) }
    } catch {
        # Keep the damaged file: the next save would otherwise replace every account with an empty list.
        $keep = Join-Path $PSScriptRoot ('config.damaged-{0:yyyyMMdd-HHmmss}.json' -f (Get-Date))
        try { Copy-Item -LiteralPath $script:ConfigPath -Destination $keep -Force } catch { }
        $script:ConfigProblem = "config.json could not be read, so some accounts or settings may be missing. The old file was kept as $(Split-Path $keep -Leaf). ($($_.Exception.Message))"
    }
}

# Written to a second file and swapped in, so a crash or power cut never leaves half a config.json.
function Save-Config {
    if ($Snapshot -or $SnapshotDir -or $script:IsPreview) { return }
    $o = @{ LowPriority = [bool]$script:chkPrio.Checked; Rejoin = [bool]$script:chkRejoin.Checked
            DelaySec = [int]$script:numDelay.Value; MaxTries = [int]$script:numMax.Value
            LowRamGb = $script:Cfg.LowRamGb; RefreshSec = $script:Cfg.RefreshSec; RefreshTries = $script:Cfg.RefreshTries; CloseBrowser = [bool]$script:chkClose.Checked; MinTray = [bool]$script:chkTray.Checked; AutoLaunch = [bool]$script:chkAuto.Checked
            BossRush = [bool]$script:chkBoss.Checked; AutoFeed = [bool]$script:chkFood.Checked; Pixelmas = [bool]$script:chkPixelmas.Checked; RaidWatch = [bool]$script:chkRaidWatch.Checked; RaidAlerts = [string]$script:Cfg.RaidAlerts; ActiveMacro = [string]$script:Cfg.ActiveMacro; MacrosPaused = [bool]$script:Cfg.MacrosPaused; BossNext = $script:BossNext; BossSteps = @($script:BossSteps)
            FpsOriginal = $script:FpsOriginal; VolumeOriginal = $script:VolumeOriginal; ClientLinks = (Get-ClientLinks)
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
function Get-LogSource($msg) {
    if ($msg -match '^(?:Boss Rush|Auto Feed|Pixelmas|Elemental Rush|Raid|Anti-AFK)\s*\(([^,\)]+)') { return $Matches[1].Trim() }
    if ($msg -match "^'([^']+)'") { return $Matches[1].Trim() }
    if ($msg -match 'account\s+''([^'']+)''') { return $Matches[1].Trim() }
    if ($msg -match '^Active macro:\s*(.+?)\.?$') { return $Matches[1].Trim() }
    if ($msg -match '^Updated|^Update |^Downloading update') { return 'Update' }
    if ($msg -match '^Tiled ') { return 'Windows' }
    return 'System'
}

function Write-Log($msg) {
    if ($TileOnly) { Write-Host $msg; return }
    $color = if ($msg -match 'error|failed|[Cc]ould not|unconfirmed|unverified|interrupted|disconnected|not found|giving up|is frozen|no stable|no profile|lock is OFF|holds the lock') { $script:C.Red }
             elseif ($msg -match 'is running \(PID|Start Rush clicked|raid HUD detected|raid started|lock acquired|Update installed|Added account|clicked Play and closed menu|clicked Try Again|reached limit|: ate \d|Saved account') { $script:C.Green }
             elseif ($msg -match 'Warning|waiting for|resting|nothing eaten|: no .+ left to eat|out of keys|paused|no client|no Play button|no Pixelmas button|no Roblox|Rejoining|refreshed|installer|disappeared|Update available|left its browser|Closed |Stopped ') { $script:C.Amber }
             else { $script:C.Fg }
    $timeStr = Get-Date -Format 'HH:mm:ss'
    $src = Get-LogSource ([string]$msg)
    $entry = @{ Time = $timeStr; Source = $src; Message = [string]$msg; Color = $color }
    $script:LogEntries.Insert(0, $entry)
    $lv = $script:lvLog
    if ($lv -and -not $lv.IsDisposed) {
        $it = New-Object System.Windows.Forms.ListViewItem($timeStr)
        $it.UseItemStyleForSubItems = $false
        $it.Font = $script:F.Reg12; $it.ForeColor = $script:C.Dim; $it.BackColor = $script:C.Bg
        $srcColor = if ($src -eq 'System') { $script:C.Muted } else { $script:C.Fg }
        [void]$it.SubItems.Add($src, $srcColor, $script:C.Bg, $script:F.Semi12)
        [void]$it.SubItems.Add([string]$msg, $color, $script:C.Bg, $script:F.Reg12)
        [void]$lv.Items.Insert(0, $it)
        while ($script:LogEntries.Count -gt 500) {
            $script:LogEntries.RemoveAt($script:LogEntries.Count - 1)
            if ($lv.Items.Count -gt 0) { $lv.Items.RemoveAt($lv.Items.Count - 1) }
        }
        $lv.Invalidate()
    }
    if ($script:lblLogEmpty -and -not $script:lblLogEmpty.IsDisposed) {
        $script:lblLogEmpty.Visible = ($script:LogEntries.Count -eq 0)
    }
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
    foreach ($p in @($script:Pending | Where-Object { $_.Name -eq $name })) { Stop-PendingLaunch $p }
    if ($script:Bindings.ContainsKey($name)) {
        $clientPid = $script:Bindings[$name].Pid
        $script:Bindings.Remove($name)
        try { Stop-Process -Id $clientPid -Force -ErrorAction Stop } catch { }
        Write-Log "Stopped '$name' (PID $clientPid)."
    }
}

# The browser may still open the game of a launch that was stopped, so keep the launch in mind for a minute (see Update-StoppedLaunches).
function Stop-PendingLaunch($pend) {
    [void]$script:Pending.Remove($pend)
    $pend.HoldUntil = (Get-Date).AddSeconds(60)
    [void]$script:StoppedLaunches.Add($pend)
    Write-Log "Stopped launching '$($pend.Name)'. The next launch waits up to 60 s in case its game still opens."
}

# Games that opened since a launch and belong to nobody yet.
function Get-NewPlayers($procs, $pend) {
    $bound = @($script:Bindings.Values | ForEach-Object { $_.Pid })
    $procs | Where-Object { ($bound -notcontains $_.Id) -and -not $script:Strays.ContainsKey($_.Id) -and ((Get-StartTime $_) -gt $pend.Time.AddSeconds(-2)) }
}

# Waits for the late game of a stopped launch, so the next account cannot claim it. Nothing else launches meanwhile.
function Update-StoppedLaunches($procs, $now, $installing) {
    foreach ($k in @($script:Strays.Keys)) { if (-not ($procs.Id -contains $k)) { $script:Strays.Remove($k) } }
    foreach ($pend in @($script:StoppedLaunches)) {
        if ($installing) { $pend.HoldUntil = $now.AddSeconds(60); continue }
        $new = @(Get-NewPlayers $procs $pend)
        $opened = @($new | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero }).Count -gt 0
        if (-not $opened -and $now -lt $pend.HoldUntil) { continue }
        [void]$script:StoppedLaunches.Remove($pend)
        $again = @($script:Queue | Where-Object { $_.Name -eq $pend.Name })
        if ($opened -and $again.Count) {
            # The account was launched again meanwhile, and this is its game: no second one is needed.
            foreach ($q in $again) { $script:Queue.Remove($q) }
            [void]$script:Pending.Add($pend)
            continue
        }
        foreach ($p in $new) {
            $script:Strays[$p.Id] = $true
            Write-Log "The game of the stopped launch of '$($pend.Name)' opened anyway (PID $($p.Id)). It is not linked to any account; close it on the Clients page if you do not need it."
        }
        if ($script:LaunchAfter -lt $now.AddSeconds(2)) { $script:LaunchAfter = $now.AddSeconds(2) }
    }
}

# Schedules the next rejoin of an account. Returns $false once its tries are used up.
function Add-Rejoin($name, $now) {
    $t = [int]$script:Tries[$name]
    if ($t -ge $script:numMax.Value) {
        Write-Log "'$name': reached the max of $($script:numMax.Value) rejoin tries - giving up until you launch it again."
        return $false
    }
    $script:Tries[$name] = $t + 1
    $script:Due[$name] = $now.AddSeconds([double]$script:numDelay.Value)
    Write-Log "Rejoining '$name' in $($script:numDelay.Value)s (try $($t + 1) of $($script:numMax.Value))."
    return $true
}

# Closes every Roblox client and drops all waiting launches and rejoins.
function Invoke-StopAll {
    $procs = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
    $n = $procs.Count
    if ($n -or $script:Queue.Count -or $script:Pending.Count -or $script:Due.Count) {
        $msg = if ($n) { "$(if ($n -eq 1) { 'Close the 1 open Roblox client?' } else { "Close all $n Roblox clients?" })`n`nWaiting launches and rejoins are cancelled too." }
        else { 'No Roblox client is open. Cancel all waiting launches and rejoins?' }
        $ans = [System.Windows.Forms.MessageBox]::Show($msg, 'Multi Roblox', 'YesNo', 'Question', 'Button2')
        if ($ans -ne 'Yes') { return }
    }
    $procs = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
    $script:Due.Clear(); $script:Queue.Clear()
    # A launch whose game is already open is closed below. The game of any other may still show up.
    foreach ($p in @($script:Pending)) { if (@(Get-NewPlayers $procs $p).Count) { $script:Pending.Remove($p) } else { Stop-PendingLaunch $p } }
    $script:Bindings.Clear()
    $procs | Stop-Process -Force -ErrorAction SilentlyContinue
    Write-Log $(if ($procs.Count) { 'Closed all Roblox clients.' } else { 'Cancelled all waiting launches and rejoins.' })
    Update-AccountList
    Update-Telemetry @()
}

# Launching needs the multi-instance lock; without it the 2nd client refuses to start.
function Assert-Lock($interactive) {
    if ($script:Mutex) { return $true }
    if (Enable-Lock) { Write-Log 'Multi-instance lock acquired.'; Update-LockUi; return $true }
    $msg = 'Roblox is already running and holds the lock, so extra clients cannot start. Close all Roblox windows (the Multi-instance button at the bottom left offers to do it), then launch again.'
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
    if ($i) { Write-Log "Queued $i account(s). Checking startup before launching the next account."; Update-AccountList; Update-Telemetry }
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
        [void]$script:cmbScreen.Items.Add(('Screen {0}{1} {2}x{3}' -f $i, $tag, ($m[2] - $m[0]), ($m[3] - $m[1]))); $i++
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
    $script:tglLock.LockOn = $on
    $script:tglLock.AccessibleName = "Multi-instance $(if ($on) { 'active' } else { 'off' })"
    $script:tglLock.Invalidate()
    $tip = if ($on) { 'Extra Roblox clients can start. Click to turn off.' } else { 'Only one Roblox client can run. Click to turn on.' }
    $script:Tips.SetToolTip($script:tglLock, $tip)
}

function Toggle-Lock {
    if ($script:IsPreview) { Write-Log 'Preview mode: multi-instance lock is managed by the main instance.'; return }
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

public class TitleDragPanel : Panel {
    public TitleDragPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.ResizeRedraw, true);
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0084) { // WM_NCHITTEST -> let parent form handle HTCAPTION & top resize only on empty titlebar space
            Point p = PointToClient(new Point((short)(m.LParam.ToInt64() & 0xFFFF), (short)((m.LParam.ToInt64() >> 16) & 0xFFFF)));
            Control ch = GetChildAtPoint(p, GetChildAtPointSkip.Invisible | GetChildAtPointSkip.Disabled | GetChildAtPointSkip.Transparent);
            if (ch == null || ch is TitleDragPanel) {
                m.Result = (IntPtr)(-1); // HTTRANSPARENT
                return;
            }
        }
        base.WndProc(ref m);
    }
}

public class DarkChromeForm : Form {
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct NCCALCSIZE_PARAMS {
        public RECT rgrc0, rgrc1, rgrc2;
        public IntPtr lppos;
    }
    [StructLayout(LayoutKind.Sequential)] struct APPBARDATA {
        public int cbSize;
        public IntPtr hWnd;
        public uint uCallbackMessage;
        public uint uEdge;
        public RECT rc;
        public IntPtr lParam;
    }
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wp, IntPtr lp);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hWnd, int msg, IntPtr wp, IntPtr lp);
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    [DllImport("shell32.dll")] static extern uint SHAppBarMessage(uint dwMessage, ref APPBARDATA pData);

    public int TitleBarHeight = 36;
    bool dwmBorder;
    Size openSize, openClient; // from before it was minimized or maximized
    bool comingBack;

    public DarkChromeForm() {
        FormBorderStyle = FormBorderStyle.Sizable;
        ControlBox = true;
        MinimizeBox = true;
        MaximizeBox = true;
        DoubleBuffered = true;
        BackColor = Color.Black;
        SetStyle(ControlStyles.ResizeRedraw, true);
    }
    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ExStyle |= 0x02000000; // WS_EX_COMPOSITED
            return cp;
        }
    }
    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        try {
            int dark = 1; DwmSetWindowAttribute(Handle, 20, ref dark, 4);
            int round = 2; int r1 = DwmSetWindowAttribute(Handle, 33, ref round, 4);
            int border = 0x00222222; int r2 = DwmSetWindowAttribute(Handle, 34, ref border, 4);
            dwmBorder = (r1 == 0 && r2 == 0);
        } catch { dwmBorder = false; }
    }
    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        if (!dwmBorder && WindowState == FormWindowState.Normal) {
            using (Pen p = new Pen(Color.FromArgb(34, 34, 34), 1f))
                e.Graphics.DrawRectangle(p, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
        }
    }
    public void NativeMinimize() {
        PostMessage(Handle, 0x0112, (IntPtr)0xF020, IntPtr.Zero); // SC_MINIMIZE
    }
    public void ToggleMaximize() {
        PostMessage(Handle, 0x0112, (IntPtr)(IsZoomed(Handle) ? 0xF120 : 0xF030), IntPtr.Zero); // SC_RESTORE / SC_MAXIMIZE
    }
    // When the window comes back, Windows Forms adds a normal title bar to the size from before. This window has none, so it grew each time.
    protected override void SetBoundsCore(int x, int y, int width, int height, BoundsSpecified specified) {
        if (comingBack && new Size(width, height) == SizeFromClientSize(openClient)) { width = openSize.Width; height = openSize.Height; }
        base.SetBoundsCore(x, y, width, height, specified);
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0047) { // WM_WINDOWPOSCHANGED
            comingBack = WindowState != FormWindowState.Normal;
            if (!comingBack) { openSize = Size; openClient = ClientSize; }
            try { base.WndProc(ref m); } finally { comingBack = false; }
            return;
        }
        if (m.Msg == 0x0083 && m.WParam != IntPtr.Zero) { // WM_NCCALCSIZE
            NCCALCSIZE_PARAMS ncp = (NCCALCSIZE_PARAMS)Marshal.PtrToStructure(m.LParam, typeof(NCCALCSIZE_PARAMS));
            int pad = GetSystemMetrics(92); // SM_CXPADDEDBORDER
            int fx = GetSystemMetrics(32) + pad; // SM_CXSIZEFRAME
            int fy = GetSystemMetrics(33) + pad; // SM_CYSIZEFRAME
            ncp.rgrc0.Left += fx;
            ncp.rgrc0.Right -= fx;
            ncp.rgrc0.Bottom -= fy;
            if (IsZoomed(Handle)) {
                ncp.rgrc0.Top += fy;
                APPBARDATA abd = new APPBARDATA();
                abd.cbSize = Marshal.SizeOf(typeof(APPBARDATA));
                if ((SHAppBarMessage(4, ref abd) & 1) != 0) ncp.rgrc0.Bottom -= 1; // ABM_GETSTATE & ABS_AUTOHIDE
            }
            Marshal.StructureToPtr(ncp, m.LParam, false);
            m.Result = IntPtr.Zero;
            return;
        }
        if (m.Msg == 0x0086) { // WM_NCACTIVATE - prevent classic frame flash
            m.Result = (IntPtr)1;
            return;
        }
        if (m.Msg == 0x0014) { // WM_ERASEBKGND - prevent resize flash
            m.Result = (IntPtr)1;
            return;
        }
        if (m.Msg == 0x0084) { // WM_NCHITTEST
            base.WndProc(ref m);
            if ((int)m.Result == 1) { // HTCLIENT
                Point p = PointToClient(new Point((short)(m.LParam.ToInt64() & 0xFFFF), (short)((m.LParam.ToInt64() >> 16) & 0xFFFF)));
                if (!IsZoomed(Handle)) {
                    const int b = 6;
                    bool l = p.X < b, r = p.X >= ClientSize.Width - b, t = p.Y < b, bt = p.Y >= ClientSize.Height - b;
                    if (t && l) { m.Result = (IntPtr)13; return; }
                    if (t && r) { m.Result = (IntPtr)14; return; }
                    if (bt && l) { m.Result = (IntPtr)16; return; }
                    if (bt && r) { m.Result = (IntPtr)17; return; }
                    if (l) { m.Result = (IntPtr)10; return; }
                    if (r) { m.Result = (IntPtr)11; return; }
                    if (t) { m.Result = (IntPtr)12; return; }
                    if (bt) { m.Result = (IntPtr)15; return; }
                }
                if (p.Y < TitleBarHeight) {
                    m.Result = (IntPtr)2; // HTCAPTION (native drag, dblclick max, Aero Snap, system menu)
                    return;
                }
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
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing, PresentationCore, PresentationFramework, WindowsBase -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;
public static class Skin {
    static readonly byte[] DarkBgLut = BuildGammaLut(0.84);
    static System.Windows.Media.FontFamily BundledFontFamily;
    static string BundledFontName;
    static readonly Dictionary<string, System.Windows.Media.Typeface> TypefaceCache = new Dictionary<string, System.Windows.Media.Typeface>();
    static readonly Dictionary<string, int> WidthCache = new Dictionary<string, int>();
    static readonly Dictionary<string, Bitmap> TextBmpCache = new Dictionary<string, Bitmap>();
    static readonly Queue<string> TextBmpOrder = new Queue<string>();
    static ImageAttributes[] AlphaAttrs;
    const int MaxTextBmpCache = 1024;
    const int MaxWidthCache = 2048;

    public static void RegisterFontDir(string dir) {
        if (string.IsNullOrEmpty(dir) || !System.IO.Directory.Exists(dir)) return;
        try {
            string path = dir.TrimEnd('\\', '/') + "\\";
            Uri uri = new Uri(path);
            foreach (System.Windows.Media.FontFamily ff in System.Windows.Media.Fonts.GetFontFamilies(uri)) {
                BundledFontFamily = ff;
                BundledFontName = "Inter";
                if (ff.Source != null && ff.Source.IndexOf("Inter", StringComparison.OrdinalIgnoreCase) >= 0) break;
            }
            TypefaceCache.Clear();
            ClearTextCache();
        } catch { }
    }

    static ImageAttributes GetAlphaAttr(float alpha) {
        if (AlphaAttrs == null) {
            AlphaAttrs = new ImageAttributes[64];
            for (int i = 0; i <= 63; i++) {
                ColorMatrix cm = new ColorMatrix();
                cm.Matrix33 = i / 63f;
                ImageAttributes ia = new ImageAttributes();
                ia.SetColorMatrix(cm, ColorMatrixFlag.Default, ColorAdjustType.Bitmap);
                AlphaAttrs[i] = ia;
            }
        }
        int idx = (int)Math.Round(Math.Max(0f, Math.Min(1f, alpha)) * 63f);
        return AlphaAttrs[idx];
    }

    static byte[] BuildGammaLut(double gamma) {
        byte[] t = new byte[256];
        for (int i = 0; i < 256; i++) {
            int iv = (int)Math.Round(Math.Pow(i / 255.0, gamma) * 255.0);
            t[i] = (byte)(iv < 0 ? 0 : (iv > 255 ? 255 : iv));
        }
        return t;
    }

    static void ResolveFont(Font font, out string fam, out double px, out int weight) {
        if (font == null) {
            fam = BundledFontName ?? "Segoe UI";
            px = 13.0;
            weight = 400;
            return;
        }
        px = font.Unit == GraphicsUnit.Point ? (double)font.Size * 96.0 / 72.0 : (double)font.Size;
        string rawName = (!string.IsNullOrEmpty(font.Name) ? font.Name : "Segoe UI").Trim();
        if (rawName.Equals("Microsoft Sans Serif", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(font.OriginalFontName)) {
            rawName = font.OriginalFontName.Trim();
        }
        if (rawName.EndsWith(" Semibold", StringComparison.OrdinalIgnoreCase)) {
            fam = rawName.Substring(0, rawName.Length - " Semibold".Length).Trim();
            weight = font.Bold ? 700 : 600;
        } else if (rawName.EndsWith(" Medium", StringComparison.OrdinalIgnoreCase)) {
            fam = rawName.Substring(0, rawName.Length - " Medium".Length).Trim();
            weight = font.Bold ? 700 : 500;
        } else {
            fam = rawName;
            weight = font.Bold ? 700 : 400;
        }
    }

    static System.Windows.Media.Typeface GetTypeface(string fam, int weight) {
        string key = fam + "|" + weight.ToString(CultureInfo.InvariantCulture);
        System.Windows.Media.Typeface tf;
        if (!TypefaceCache.TryGetValue(key, out tf)) {
            System.Windows.Media.FontFamily wpfFam =
                (BundledFontFamily != null && fam != null && fam.StartsWith("Inter", StringComparison.OrdinalIgnoreCase))
                    ? BundledFontFamily
                    : new System.Windows.Media.FontFamily(fam);
            tf = new System.Windows.Media.Typeface(
                wpfFam,
                System.Windows.FontStyles.Normal,
                System.Windows.FontWeight.FromOpenTypeWeight(weight),
                System.Windows.FontStretches.Normal);
            TypefaceCache[key] = tf;
        }
        return tf;
    }

    static System.Windows.Media.FormattedText LayOut(string text, System.Windows.Media.Typeface tf, double px, System.Windows.Media.Brush brush) {
        System.Windows.Media.FormattedText ft = new System.Windows.Media.FormattedText(
            text,
            CultureInfo.CurrentUICulture,
            System.Windows.FlowDirection.LeftToRight,
            tf,
            px,
            brush,
            new System.Windows.Media.NumberSubstitution(),
            System.Windows.Media.TextFormattingMode.Display,
            1.0);
        ft.MaxLineCount = 1;
        return ft;
    }

    // True when the font has no letters for part of the text, such as Thai, Korean or emoji in an account name.
    // Windows has no substitutes listed for the bundled font, so GDI draws those far too small. WPF picks a fitting font.
    static bool NeedsFallback(string text, string fam, int weight) {
        int first = 0;
        while (first < text.Length && text[first] < 0x7F) first++;
        if (first == text.Length) return false;
        try {
            System.Windows.Media.GlyphTypeface gt;
            if (!GetTypeface(fam, weight).TryGetGlyphTypeface(out gt)) return false;
            for (int i = first; i < text.Length; i++) {
                int code = text[i];
                if (char.IsSurrogatePair(text, i)) { code = char.ConvertToUtf32(text, i); i++; }
                if (!gt.CharacterToGlyphMap.ContainsKey(code)) return true;
            }
        } catch { }
        return false;
    }

    // The substitutes have no medium, and their regular looks thin next to Inter Medium.
    static int FallbackWeight(int weight) { return weight == 500 ? 600 : weight; }

    public static bool NeedsFallback(string text, Font font) {
        if (string.IsNullOrEmpty(text) || font == null) return false;
        string fam; double px; int weight;
        ResolveFont(font, out fam, out px, out weight);
        return NeedsFallback(text, fam, weight);
    }

    static Bitmap RenderDirectWriteBitmap(string text, string fam, double px, int weight, Color color, Color bgColor, int truncW) {
        System.Windows.Media.Typeface tf = GetTypeface(fam, weight);
        bool useClearType = (bgColor.A == 255);
        System.Windows.Media.SolidColorBrush fgBrush = useClearType
            ? new System.Windows.Media.SolidColorBrush(System.Windows.Media.Color.FromRgb(color.R, color.G, color.B))
            : System.Windows.Media.Brushes.White;
        if (useClearType) fgBrush.Freeze();

        System.Windows.Media.FormattedText ft = LayOut(text, tf, px, fgBrush);
        if (truncW > 0) {
            ft.MaxTextWidth = truncW;
            ft.Trimming = System.Windows.TextTrimming.CharacterEllipsis;
        }
        int w = Math.Max(1, (int)Math.Ceiling(ft.WidthIncludingTrailingWhitespace) + 2);
        if (truncW > 0 && w > truncW) w = truncW;
        int h = Math.Max(1, (int)Math.Ceiling(ft.Height));

        System.Windows.Media.DrawingVisual dv = new System.Windows.Media.DrawingVisual();
        System.Windows.Media.TextOptions.SetTextFormattingMode(dv, System.Windows.Media.TextFormattingMode.Display);
        System.Windows.Media.TextOptions.SetTextHintingMode(dv, System.Windows.Media.TextHintingMode.Fixed);
        if (useClearType) {
            System.Windows.Media.RenderOptions.SetClearTypeHint(dv, System.Windows.Media.ClearTypeHint.Enabled);
            System.Windows.Media.TextOptions.SetTextRenderingMode(dv, System.Windows.Media.TextRenderingMode.ClearType);
            System.Windows.Media.SolidColorBrush bgBrush = new System.Windows.Media.SolidColorBrush(
                System.Windows.Media.Color.FromRgb(bgColor.R, bgColor.G, bgColor.B));
            bgBrush.Freeze();
            using (System.Windows.Media.DrawingContext dc = dv.RenderOpen()) {
                dc.DrawRectangle(bgBrush, null, new System.Windows.Rect(0.0, 0.0, w, h));
                dc.DrawText(ft, new System.Windows.Point(0.0, 0.0));
            }
        } else {
            System.Windows.Media.TextOptions.SetTextRenderingMode(dv, System.Windows.Media.TextRenderingMode.Grayscale);
            using (System.Windows.Media.DrawingContext dc = dv.RenderOpen()) {
                dc.DrawText(ft, new System.Windows.Point(0.0, 0.0));
            }
        }

        System.Windows.Media.Imaging.RenderTargetBitmap rtb = new System.Windows.Media.Imaging.RenderTargetBitmap(
            w, h, 96.0, 96.0, System.Windows.Media.PixelFormats.Pbgra32);
        rtb.Render(dv);

        int stride = w * 4;
        byte[] buf = new byte[stride * h];
        rtb.CopyPixels(buf, stride, 0);

        if (!useClearType) {
            int lum = (color.R * 299 + color.G * 587 + color.B * 114) / 1000;
            byte[] lut = lum >= 80 ? DarkBgLut : null;
            int fr = color.R, fgC = color.G, fb = color.B, fa = color.A;
            for (int i = 0; i < buf.Length; i += 4) {
                byte cov = buf[i + 3];
                if (cov == 0) { buf[i] = 0; buf[i + 1] = 0; buf[i + 2] = 0; continue; }
                if (lut != null) cov = lut[cov];
                int a = (cov * fa + 127) / 255;
                buf[i + 3] = (byte)a;
                buf[i + 2] = (byte)((fr * a + 127) / 255);
                buf[i + 1] = (byte)((fgC * a + 127) / 255);
                buf[i + 0] = (byte)((fb * a + 127) / 255);
            }
        }

        Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppPArgb);
        BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, bmp.PixelFormat);
        Marshal.Copy(buf, 0, bd.Scan0, buf.Length);
        bmp.UnlockBits(bd);
        return bmp;
    }

    [DllImport("gdi32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr hdc);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr hdc, IntPtr h);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] struct GdiSize { public int cx; public int cy; }
    [DllImport("gdi32.dll", CharSet = CharSet.Unicode)] static extern bool GetTextExtentPoint32W(IntPtr hdc, string s, int len, out GdiSize sz);

    static Size MeasureGdiExact(string text, Font font) {
        if (string.IsNullOrEmpty(text) || font == null) return Size.Empty;
        IntPtr dc = CreateCompatibleDC(IntPtr.Zero);
        if (dc == IntPtr.Zero) return TextRenderer.MeasureText(text, font, new Size(int.MaxValue, int.MaxValue), TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
        IntPtr hf = IntPtr.Zero;
        IntPtr old = IntPtr.Zero;
        try {
            hf = font.ToHfont();
            old = SelectObject(dc, hf);
            GdiSize sz;
            if (GetTextExtentPoint32W(dc, text, text.Length, out sz)) {
                return new Size(sz.cx, sz.cy);
            }
        } finally {
            if (old != IntPtr.Zero) SelectObject(dc, old);
            if (hf != IntPtr.Zero) DeleteObject(hf);
            DeleteDC(dc);
        }
        return TextRenderer.MeasureText(text, font, new Size(int.MaxValue, int.MaxValue), TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
    }

    static Bitmap RenderGdiClearTypeBitmap(string text, Font font, Color color, Color bgColor, int truncW) {
        TextFormatFlags baseFlags = TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine;
        Size sz = MeasureGdiExact(text, font);
        int w = Math.Max(1, sz.Width + 1);
        if (truncW > 0 && w > truncW) w = truncW;
        int h = Math.Max(1, sz.Height + 2);
        Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppRgb);
        using (Graphics bg = Graphics.FromImage(bmp)) {
            bg.Clear(bgColor);
            TextFormatFlags drawFlags = baseFlags | TextFormatFlags.VerticalCenter;
            if (truncW > 0) drawFlags |= TextFormatFlags.EndEllipsis;
            TextRenderer.DrawText(bg, text, font, new Rectangle(0, 0, w, h), color, bgColor, drawFlags);
        }
        return bmp;
    }

    static Bitmap RenderTrackedClearTypeBitmap(string text, Font font, Color color, Color bgColor, float trackingPx, out int advanceW) {
        TextFormatFlags baseFlags = TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine;
        int n = text.Length;
        string[] chs = new string[n];
        int[] cws = new int[n];
        double[] xs = new double[n];
        double cx = 0.0;
        int maxH = 1;
        for (int i = 0; i < n; i++) {
            string ch = text[i].ToString();
            chs[i] = ch;
            Size sz = MeasureGdiExact(ch, font);
            int cw = sz.Width;
            if (ch == " " && cw < 3) cw = 3;
            cws[i] = cw;
            xs[i] = cx;
            if (sz.Height > maxH) maxH = sz.Height;
            cx += cw + trackingPx;
        }
        advanceW = (int)Math.Round(cx);
        int w = Math.Max(1, (int)Math.Ceiling(cx) + 2);
        int h = Math.Max(1, maxH + 2);
        Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppRgb);
        using (Graphics bg = Graphics.FromImage(bmp)) {
            bg.Clear(bgColor);
            TextFormatFlags drawFlags = baseFlags | TextFormatFlags.VerticalCenter;
            for (int i = 0; i < n; i++) {
                TextRenderer.DrawText(bg, chs[i], font, new Rectangle((int)Math.Round(xs[i]), 0, cws[i] + 4, h), color, Color.Transparent, drawFlags);
            }
        }
        return bmp;
    }

    public static void ClearTextCache() {
        foreach (KeyValuePair<string, Bitmap> kv in TextBmpCache) {
            if (kv.Value != null) {
                try { kv.Value.Dispose(); } catch { }
            }
        }
        TextBmpCache.Clear();
        TextBmpOrder.Clear();
        WidthCache.Clear();
        if (AlphaAttrs != null) {
            for (int i = 0; i < AlphaAttrs.Length; i++) {
                if (AlphaAttrs[i] != null) {
                    try { AlphaAttrs[i].Dispose(); } catch { }
                }
            }
            AlphaAttrs = null;
        }
    }

    static StringFormat MakeFormat(ContentAlignment align, bool ellipsis) {
        StringFormat sf = new StringFormat(StringFormat.GenericTypographic);
        sf.FormatFlags = sf.FormatFlags | StringFormatFlags.NoWrap | StringFormatFlags.MeasureTrailingSpaces;
        sf.HotkeyPrefix = HotkeyPrefix.None;
        sf.Trimming = ellipsis ? StringTrimming.EllipsisCharacter : StringTrimming.None;
        if (align == ContentAlignment.TopCenter || align == ContentAlignment.MiddleCenter || align == ContentAlignment.BottomCenter)
            sf.Alignment = StringAlignment.Center;
        else if (align == ContentAlignment.TopRight || align == ContentAlignment.MiddleRight || align == ContentAlignment.BottomRight)
            sf.Alignment = StringAlignment.Far;
        else
            sf.Alignment = StringAlignment.Near;
        if (align == ContentAlignment.TopLeft || align == ContentAlignment.TopCenter || align == ContentAlignment.TopRight)
            sf.LineAlignment = StringAlignment.Near;
        else if (align == ContentAlignment.BottomLeft || align == ContentAlignment.BottomCenter || align == ContentAlignment.BottomRight)
            sf.LineAlignment = StringAlignment.Far;
        else
            sf.LineAlignment = StringAlignment.Center;
        return sf;
    }

    static void DrawTextFallback(Graphics g, string text, Font font, Rectangle r, Color color, ContentAlignment align, bool ellipsis) {
        TextRenderingHint prev = g.TextRenderingHint;
        int prevContrast = g.TextContrast;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.TextContrast = 0;
        using (StringFormat sf = MakeFormat(align, ellipsis))
        using (SolidBrush br = new SolidBrush(color)) {
            g.DrawString(text, font, br, new RectangleF(r.X, r.Y, r.Width, r.Height), sf);
        }
        g.TextRenderingHint = prev;
        g.TextContrast = prevContrast;
    }

    static int MeasureWidthFallback(Graphics g, string text, Font font) {
        TextRenderingHint prev = g.TextRenderingHint;
        int prevContrast = g.TextContrast;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.TextContrast = 0;
        float w;
        using (StringFormat sf = MakeFormat(ContentAlignment.MiddleLeft, false)) {
            w = g.MeasureString(text, font, new PointF(0f, 0f), sf).Width;
        }
        g.TextRenderingHint = prev;
        g.TextContrast = prevContrast;
        return (int)Math.Ceiling(w);
    }

    static void EvictCacheIfNeeded() {
        if (TextBmpCache.Count >= MaxTextBmpCache) {
            for (int i = 0; i < 256 && TextBmpOrder.Count > 0; i++) {
                string oldKey = TextBmpOrder.Dequeue();
                Bitmap oldBmp;
                if (TextBmpCache.TryGetValue(oldKey, out oldBmp)) {
                    TextBmpCache.Remove(oldKey);
                    if (oldBmp != null) oldBmp.Dispose();
                }
            }
        }
    }

    static Bitmap GetCachedTextBitmap(string text, Font font, Color color, Color bgColor, int truncW) {
        string fam; double px; int weight;
        ResolveFont(font, out fam, out px, out weight);
        string key = string.Concat(text, "\x1f", fam, "|", px.ToString("0.##", CultureInfo.InvariantCulture), "|", weight.ToString(CultureInfo.InvariantCulture), "|", color.ToArgb().ToString(CultureInfo.InvariantCulture), "|", bgColor.ToArgb().ToString(CultureInfo.InvariantCulture), "|", truncW.ToString(CultureInfo.InvariantCulture));
        Bitmap bmp;
        if (!TextBmpCache.TryGetValue(key, out bmp)) {
            EvictCacheIfNeeded();
            bool fallback = NeedsFallback(text, fam, weight);
            bmp = (bgColor.A == 255 && font != null && !fallback)
                ? RenderGdiClearTypeBitmap(text, font, color, bgColor, truncW)
                : RenderDirectWriteBitmap(text, fam, px, fallback ? FallbackWeight(weight) : weight, color, bgColor.A == 255 ? bgColor : Color.Transparent, truncW);
            TextBmpCache[key] = bmp;
            TextBmpOrder.Enqueue(key);
        }
        return bmp;
    }

    static void AlignRect(Rectangle r, int bw, int bh, ContentAlignment align, out int dx, out int dy) {
        dx = r.X;
        if (align == ContentAlignment.TopCenter || align == ContentAlignment.MiddleCenter || align == ContentAlignment.BottomCenter)
            dx = r.X + (r.Width - bw) / 2;
        else if (align == ContentAlignment.TopRight || align == ContentAlignment.MiddleRight || align == ContentAlignment.BottomRight)
            dx = r.Right - bw;
        dy = r.Y + (r.Height - bh) / 2;
        if (align == ContentAlignment.TopLeft || align == ContentAlignment.TopCenter || align == ContentAlignment.TopRight)
            dy = r.Y;
        else if (align == ContentAlignment.BottomLeft || align == ContentAlignment.BottomCenter || align == ContentAlignment.BottomRight)
            dy = r.Bottom - bh;
    }

    public static void DrawText(Graphics g, string text, Font font, Rectangle r, Color color, ContentAlignment align, bool ellipsis) {
        DrawText(g, text, font, r, color, Color.Transparent, align, ellipsis);
    }

    public static void DrawText(Graphics g, string text, Font font, Rectangle r, Color color, Color bgColor, ContentAlignment align, bool ellipsis) {
        if (string.IsNullOrEmpty(text) || r.Width <= 0 || r.Height <= 0) return;
        if (System.Threading.Thread.CurrentThread.GetApartmentState() == System.Threading.ApartmentState.STA) {
            try {
                int natW = MeasureWidth(text, font);
                int truncW = (!UiAnimator.FastSlide && ellipsis && r.Width > 0 && natW > r.Width) ? r.Width : 0;
                Bitmap bmp = GetCachedTextBitmap(text, font, color, bgColor, truncW);
                int dx, dy;
                AlignRect(r, bmp.Width, bmp.Height, align, out dx, out dy);
                Rectangle clip = Rectangle.Intersect(r, new Rectangle(dx, dy, bmp.Width, bmp.Height));
                if (clip.Width > 0 && clip.Height > 0) {
                    g.DrawImage(bmp, clip, new Rectangle(clip.X - dx, clip.Y - dy, clip.Width, clip.Height), GraphicsUnit.Pixel);
                }
                return;
            } catch { }
        }
        DrawTextFallback(g, text, font, r, color, align, ellipsis);
    }

    public static void DrawTextAlpha(Graphics g, string text, Font font, Rectangle r, Color color, float alpha, ContentAlignment align, bool ellipsis) {
        DrawTextAlpha(g, text, font, r, color, Color.Transparent, alpha, align, ellipsis);
    }

    public static void DrawTextAlpha(Graphics g, string text, Font font, Rectangle r, Color color, Color bgColor, float alpha, ContentAlignment align, bool ellipsis) {
        if (string.IsNullOrEmpty(text) || r.Width <= 0 || r.Height <= 0 || alpha <= 0.01f) return;
        if (alpha >= 0.99f) {
            DrawText(g, text, font, r, color, bgColor, align, ellipsis);
            return;
        }
        if (alpha < 0f) alpha = 0f;
        if (System.Threading.Thread.CurrentThread.GetApartmentState() == System.Threading.ApartmentState.STA) {
            try {
                // Reuse the already-cached GDI ClearType bitmap over opaque bgColor (zero Frame-1 WPF stall, exact alpha fade, zero pop).
                Color cacheBg = bgColor.A == 255 ? bgColor : Color.Transparent;
                Bitmap bmp = GetCachedTextBitmap(text, font, color, cacheBg, 0);
                int dx, dy;
                AlignRect(r, bmp.Width, bmp.Height, align, out dx, out dy);
                Rectangle clip = Rectangle.Intersect(r, new Rectangle(dx, dy, bmp.Width, bmp.Height));
                if (clip.Width > 0 && clip.Height > 0) {
                    ImageAttributes ia = GetAlphaAttr(alpha);
                    g.DrawImage(bmp, clip, clip.X - dx, clip.Y - dy, clip.Width, clip.Height, GraphicsUnit.Pixel, ia);
                }
                return;
            } catch { }
        }
        DrawTextFallback(g, text, font, r, Color.FromArgb((int)Math.Round(color.A * alpha), color), align, ellipsis);
    }

    public static int MeasureWidth(Graphics g, string text, Font font) {
        if (string.IsNullOrEmpty(text)) return 0;
        if (System.Threading.Thread.CurrentThread.GetApartmentState() == System.Threading.ApartmentState.STA) {
            try {
                return MeasureWidth(text, font);
            } catch { }
        }
        return MeasureWidthFallback(g, text, font);
    }

    public static int MeasureWidth(string text, Font font) {
        if (string.IsNullOrEmpty(text)) return 0;
        if (font != null) {
            try {
                string fam; double px; int weight;
                ResolveFont(font, out fam, out px, out weight);
                string key = string.Concat(text, "\x1f", fam, "|", px.ToString("0.##", CultureInfo.InvariantCulture), "|", weight.ToString(CultureInfo.InvariantCulture));
                int w;
                if (!WidthCache.TryGetValue(key, out w)) {
                    if (WidthCache.Count >= MaxWidthCache) WidthCache.Clear();
                    w = NeedsFallback(text, fam, weight)
                        ? (int)Math.Ceiling(LayOut(text, GetTypeface(fam, FallbackWeight(weight)), px, System.Windows.Media.Brushes.White).WidthIncludingTrailingWhitespace)
                        : MeasureGdiExact(text, font).Width;
                    WidthCache[key] = w;
                }
                return w;
            } catch { }
        }
        using (Bitmap bmp = new Bitmap(1, 1))
        using (Graphics g = Graphics.FromImage(bmp)) {
            return MeasureWidthFallback(g, text, font);
        }
    }

    public static int DrawTrackedText(Graphics g, string text, Font font, int x, int y, int h, Color color, float trackingPx) {
        return DrawTrackedTextAlpha(g, text, font, x, y, h, color, Color.Transparent, 1f, trackingPx);
    }

    public static int DrawTrackedText(Graphics g, string text, Font font, int x, int y, int h, Color color, Color bgColor, float trackingPx) {
        return DrawTrackedTextAlpha(g, text, font, x, y, h, color, bgColor, 1f, trackingPx);
    }

    public static int DrawTrackedTextAlpha(Graphics g, string text, Font font, int x, int y, int h, Color color, float alpha, float trackingPx) {
        return DrawTrackedTextAlpha(g, text, font, x, y, h, color, Color.Transparent, alpha, trackingPx);
    }

    public static int DrawTrackedTextAlpha(Graphics g, string text, Font font, int x, int y, int h, Color color, Color bgColor, float alpha, float trackingPx) {
        if (string.IsNullOrEmpty(text) || alpha <= 0.01f) return x;
        if (bgColor.A == 255 && System.Threading.Thread.CurrentThread.GetApartmentState() == System.Threading.ApartmentState.STA) {
            try {
                string fam; double px; int weight;
                ResolveFont(font, out fam, out px, out weight);
                string key = string.Concat("TRK\x1f", text, "\x1f", fam, "|", px.ToString("0.##", CultureInfo.InvariantCulture), "|", weight.ToString(CultureInfo.InvariantCulture), "|", color.ToArgb().ToString(CultureInfo.InvariantCulture), "|", bgColor.ToArgb().ToString(CultureInfo.InvariantCulture), "|", trackingPx.ToString("0.##", CultureInfo.InvariantCulture));
                Bitmap bmp;
                if (!TextBmpCache.TryGetValue(key, out bmp)) {
                    EvictCacheIfNeeded();
                    int adv;
                    bmp = RenderTrackedClearTypeBitmap(text, font, color, bgColor, trackingPx, out adv);
                    TextBmpCache[key] = bmp;
                    TextBmpOrder.Enqueue(key);
                }
                int dy = y + (h - bmp.Height) / 2;
                if (alpha >= 0.99f) {
                    g.DrawImage(bmp, x, dy, bmp.Width, bmp.Height);
                } else {
                    ImageAttributes ia = GetAlphaAttr(alpha);
                    g.DrawImage(bmp, new Rectangle(x, dy, bmp.Width, bmp.Height), 0, 0, bmp.Width, bmp.Height, GraphicsUnit.Pixel, ia);
                }
                return x + bmp.Width - 2;
            } catch { }
        }
        float cx = x;
        for (int i = 0; i < text.Length; i++) {
            string ch = text[i].ToString();
            int cw = MeasureWidth(ch, font);
            if (ch == " " && cw < 3) cw = 3;
            DrawTextAlpha(g, ch, font, new Rectangle((int)Math.Round(cx), y, cw + 2, h), color, Color.Transparent, alpha, ContentAlignment.MiddleLeft, false);
            cx += cw + trackingPx;
        }
        return (int)Math.Round(cx);
    }

    public static void AttachProportionalColumns(ListView lv, float[] weights, int[] mins, int fixedLastWidth) {
        if (lv == null || weights == null || mins == null) return;
        Action sync = delegate {
            if (lv.IsDisposed || !lv.Visible) return;
            int n = lv.Columns.Count;
            if (n < 2) return;
            int count = fixedLastWidth > 0 ? n - 1 : n;
            if (weights.Length < count || mins.Length < count) return;
            int visible = (lv.Parent != null && lv.Parent.Tag != null) ? lv.Parent.ClientSize.Width : lv.ClientSize.Width;
            int avail = Math.Max(400, visible - (fixedLastWidth > 0 ? fixedLastWidth : 0) - 2);
            int[] ws = new int[count];
            int used = 0;
            for (int i = 0; i < count - 1; i++) {
                int cw = Math.Max(mins[i], (int)Math.Floor(avail * weights[i]));
                ws[i] = cw;
                used += cw;
            }
            ws[count - 1] = Math.Max(mins[count - 1], avail - used);
            bool changed = false;
            for (int i = 0; i < count; i++) {
                if (lv.Columns[i].Width != ws[i]) { changed = true; break; }
            }
            if (!changed && fixedLastWidth > 0 && lv.Columns[n - 1].Width != fixedLastWidth) changed = true;
            if (!changed) return;
            lv.BeginUpdate();
            for (int i = 0; i < count; i++) {
                if (lv.Columns[i].Width != ws[i]) lv.Columns[i].Width = ws[i];
            }
            if (fixedLastWidth > 0 && lv.Columns[n - 1].Width != fixedLastWidth) {
                lv.Columns[n - 1].Width = fixedLastWidth;
            }
            lv.EndUpdate();
        };
        lv.Resize += delegate { sync(); };
        lv.VisibleChanged += delegate { if (lv.Visible) sync(); };
        UiAnimator.FastSlideEnded += delegate { if (!lv.IsDisposed && lv.Visible) sync(); };
    }

    public static void AttachStretchColumn(ListView lv, int sc) {
        if (lv == null || sc < 0) return;
        Action sync = delegate {
            if (lv.IsDisposed || !lv.Visible) return;
            int n = lv.Columns.Count;
            if (n < 2 || sc >= n) return;
            int used = 0;
            for (int i = 0; i < n; i++) {
                if (i != sc) used += lv.Columns[i].Width;
            }
            int visible = (lv.Parent != null && lv.Parent.Tag != null) ? lv.Parent.ClientSize.Width : lv.ClientSize.Width;
            int targetW = Math.Max(120, visible - used - 2);
            if (lv.Columns[sc].Width == targetW) return;
            lv.Columns[sc].Width = targetW;
            lv.Invalidate();
        };
        lv.Resize += delegate { sync(); };
        lv.VisibleChanged += delegate { if (lv.Visible) sync(); };
        UiAnimator.FastSlideEnded += delegate { if (!lv.IsDisposed && lv.Visible) sync(); };
    }

    public static void Attach(ListView lv, Font headFont, Color headBack, Color headText, Color selected) {
        SolidBrush bgBlack = new SolidBrush(Color.Black);
        SolidBrush sel = new SolidBrush(selected);
        SolidBrush hov = new SolidBrush(Color.FromArgb(13, 13, 13)), selHov = new SolidBrush(Color.FromArgb(36, 36, 36));
        Pen rowLine = new Pen(Color.FromArgb(20, 20, 20));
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
            using (SolidBrush hb = new SolidBrush(headBack)) e.Graphics.FillRectangle(hb, e.Bounds);
        };
        lv.DrawItem += delegate { };
        lv.DrawSubItem += delegate(object s, DrawListViewSubItemEventArgs e) {
            int w = e.Header.Width;
            Rectangle cell = new Rectangle(e.Bounds.X, e.Bounds.Y, w, e.Bounds.Height);
            bool isHov = (e.ItemIndex == hoverIdx);
            Color cellBg = e.Item.Selected ? (isHov ? selHov.Color : sel.Color) : (isHov ? hov.Color : e.Item.BackColor);
            if (e.Item.Selected) e.Graphics.FillRectangle(isHov ? selHov : sel, cell);
            else if (isHov) e.Graphics.FillRectangle(hov, cell);
            else if (e.Item.BackColor.ToArgb() == Color.Black.ToArgb()) { e.Graphics.FillRectangle(bgBlack, cell); cellBg = Color.Black; }
            else using (SolidBrush back = new SolidBrush(e.Item.BackColor)) e.Graphics.FillRectangle(back, cell);
            if (e.ItemIndex < lv.Items.Count - 1)
                e.Graphics.DrawLine(rowLine, cell.Left, cell.Bottom - 1, cell.Right, cell.Bottom - 1);
            int padLeft = e.ColumnIndex == 0 ? 0 : 12;
            Rectangle r = new Rectangle(cell.X + padLeft, cell.Y, Math.Max(10, w - padLeft - 6), cell.Height - 1);
            Skin.DrawText(e.Graphics, e.SubItem.Text, e.SubItem.Font, r, e.SubItem.ForeColor, cellBg, ContentAlignment.MiddleLeft, true);
        };
    }

    static void FillRoundBox(Graphics g, Color c, float x, float y, float w, float h, float r) {
        using (GraphicsPath p = new GraphicsPath())
        using (SolidBrush br = new SolidBrush(c)) {
            float d = r * 2f;
            p.AddArc(x, y, d, d, 180, 90); p.AddArc(x + w - d, y, d, d, 270, 90);
            p.AddArc(x + w - d, y + h - d, d, d, 0, 90); p.AddArc(x, y + h - d, d, d, 90, 90);
            p.CloseFigure();
            g.FillPath(br, p);
        }
    }

    public static int GetActionsColumnLeft(ListView lv) {
        int x = 0;
        for (int i = 0; i < lv.Columns.Count - 1; i++) x += lv.Columns[i].Width;
        return x;
    }

    public static bool IsInActionsColumn(ListView lv, int x) {
        return lv.Columns.Count > 0 && x >= GetActionsColumnLeft(lv);
    }

    static Rectangle GetActionRect(ListView lv, int rowIdx, int btnIdx) {
        Rectangle rowRect = lv.GetItemRect(rowIdx, ItemBoundsPortion.Entire);
        int colLeft = GetActionsColumnLeft(lv);
        int colW = lv.Columns[lv.Columns.Count - 1].Width;
        int colRight = rowRect.Left + colLeft + colW;
        int size = 26;
        int gap = 2;
        int totalW = size * 3 + gap * 2;
        int startX = colRight - totalW;
        int y = rowRect.Top + (rowRect.Height - size) / 2;
        return new Rectangle(startX + btnIdx * (size + gap), y, size, size);
    }

    public static Rectangle GetActionScreenRect(ListView lv, int rowIdx, int btnIdx) {
        if (rowIdx < 0 || rowIdx >= lv.Items.Count) return new Rectangle(Cursor.Position, new Size(26, 26));
        Rectangle r = GetActionRect(lv, rowIdx, btnIdx);
        return new Rectangle(lv.PointToScreen(r.Location), r.Size);
    }

    static readonly string IconPlay = "M 6 4 L 20 12 L 6 20 Z";
    static readonly string IconStop = "M 6.5 5 L 17.5 5 C 18.3 5 19 5.7 19 6.5 L 19 17.5 C 19 18.3 18.3 19 17.5 19 L 6.5 19 C 5.7 19 5 18.3 5 17.5 L 5 6.5 C 5 5.7 5.7 5 6.5 5 Z";
    static readonly string IconEdit = "M 12 20 L 21 20 M 16.5 3.5 C 17.33 2.67 18.67 2.67 19.5 3.5 C 20.33 4.33 20.33 5.67 19.5 6.5 L 7 19 L 3 20 L 4 16 L 16.5 3.5 Z";

    public static void AttachAccounts(ListView lv, Font regFont, Font boldFont, Action<int, string> onRowAction) {
        SolidBrush bgBlack = new SolidBrush(Color.Black);
        SolidBrush sel = new SolidBrush(Color.FromArgb(31, 31, 31));
        SolidBrush hov = new SolidBrush(Color.FromArgb(13, 13, 13)), selHov = new SolidBrush(Color.FromArgb(38, 38, 38));
        Pen rowLine = new Pen(Color.FromArgb(20, 20, 20));
        int hoverIdx = -1;
        int hoverBtn = -1;
        Action<int> redrawRow = delegate(int idx) {
            if (idx >= 0 && idx < lv.Items.Count) {
                try { lv.Invalidate(lv.GetItemRect(idx, ItemBoundsPortion.Entire)); } catch { }
            }
        };
        lv.MouseMove += delegate(object s, MouseEventArgs e) {
            ListViewItem hit = lv.GetItemAt(e.X, e.Y);
            int idx = hit != null ? hit.Index : -1;
            int btn = -1;
            if (idx >= 0 && IsInActionsColumn(lv, e.X)) {
                for (int i = 0; i < 3; i++) {
                    if (GetActionRect(lv, idx, i).Contains(e.X, e.Y)) { btn = i; break; }
                }
            }
            if (idx != hoverIdx || btn != hoverBtn) {
                int prev = hoverIdx; hoverIdx = idx; hoverBtn = btn;
                redrawRow(prev); redrawRow(hoverIdx);
            }
            lv.Cursor = idx >= 0 ? Cursors.Hand : Cursors.Default;
        };
        lv.MouseLeave += delegate {
            if (hoverIdx >= 0 || hoverBtn >= 0) {
                int prev = hoverIdx; hoverIdx = -1; hoverBtn = -1;
                redrawRow(prev);
            }
            lv.Cursor = Cursors.Default;
        };
        lv.MouseUp += delegate(object s, MouseEventArgs e) {
            if (e.Button != MouseButtons.Left || onRowAction == null) return;
            ListViewItem hit = lv.GetItemAt(e.X, e.Y);
            if (hit == null || !IsInActionsColumn(lv, e.X)) return;
            for (int i = 0; i < 3; i++) {
                if (GetActionRect(lv, hit.Index, i).Contains(e.X, e.Y)) {
                    string act = i == 0 ? "toggle" : (i == 1 ? "edit" : "more");
                    onRowAction(hit.Index, act);
                    return;
                }
            }
        };
        lv.DrawColumnHeader += delegate { };
        lv.DrawItem += delegate { };
        lv.DrawSubItem += delegate(object s, DrawListViewSubItemEventArgs e) {
            int w = e.Header.Width;
            Rectangle cell = new Rectangle(e.Bounds.X, e.Bounds.Y, w, e.Bounds.Height);
            bool isHov = (e.ItemIndex == hoverIdx);
            Color cellBg = e.Item.Selected ? (isHov ? selHov.Color : sel.Color) : (isHov ? hov.Color : e.Item.BackColor);
            if (e.Item.Selected) e.Graphics.FillRectangle(isHov ? selHov : sel, cell);
            else if (isHov) e.Graphics.FillRectangle(hov, cell);
            else if (e.Item.BackColor.ToArgb() == Color.Black.ToArgb()) { e.Graphics.FillRectangle(bgBlack, cell); cellBg = Color.Black; }
            else using (SolidBrush back = new SolidBrush(e.Item.BackColor)) e.Graphics.FillRectangle(back, cell);
            if (e.ItemIndex < lv.Items.Count - 1)
                e.Graphics.DrawLine(rowLine, cell.Left, cell.Bottom - 1, cell.Right, cell.Bottom - 1);

            int padLeft = e.ColumnIndex == 0 ? 0 : 12;
            string txt = e.SubItem.Text ?? "";

            if (e.ColumnIndex == 0) {
                Rectangle r0 = new Rectangle(cell.X, cell.Y, Math.Max(10, w - 8), cell.Height - 1);
                Skin.DrawText(e.Graphics, txt, boldFont, r0, Color.FromArgb(200, 204, 212), cellBg, ContentAlignment.MiddleLeft, true);
                return;
            }
            if (e.ColumnIndex == 1) {
                int slash = txt.IndexOf(" / ");
                if (slash >= 0) {
                    string p1 = txt.Substring(0, slash + 2);
                    string p2 = txt.Substring(slash + 2);
                    int w1 = Skin.MeasureWidth(e.Graphics, p1, regFont);
                    int x = cell.X + padLeft;
                    Skin.DrawText(e.Graphics, p1, regFont, new Rectangle(x, cell.Y, w1 + 2, cell.Height - 1), Color.FromArgb(132, 138, 148), cellBg, ContentAlignment.MiddleLeft, false);
                    Skin.DrawText(e.Graphics, p2, regFont, new Rectangle(x + w1, cell.Y, Math.Max(10, w - padLeft - w1 - 6), cell.Height - 1), Color.FromArgb(200, 204, 212), cellBg, ContentAlignment.MiddleLeft, true);
                    return;
                }
            }
            if (e.ColumnIndex == 2) {
                string dotSep = " \u00B7 ";
                int di = txt.IndexOf(dotSep);
                if (di >= 0) {
                    string p1 = txt.Substring(0, di);
                    string p3 = txt.Substring(di + dotSep.Length);
                    int x = cell.X + padLeft;
                    int w1 = Skin.MeasureWidth(e.Graphics, p1, regFont);
                    int w2 = Skin.MeasureWidth(e.Graphics, dotSep, regFont);
                    Skin.DrawText(e.Graphics, p1, regFont, new Rectangle(x, cell.Y, w1 + 2, cell.Height - 1), Color.FromArgb(200, 204, 212), cellBg, ContentAlignment.MiddleLeft, false);
                    Skin.DrawText(e.Graphics, dotSep, regFont, new Rectangle(x + w1, cell.Y, w2 + 2, cell.Height - 1), Color.FromArgb(74, 78, 86), cellBg, ContentAlignment.MiddleLeft, false);
                    Skin.DrawText(e.Graphics, p3, regFont, new Rectangle(x + w1 + w2, cell.Y, Math.Max(10, w - padLeft - w1 - w2 - 6), cell.Height - 1), Color.FromArgb(143, 149, 160), cellBg, ContentAlignment.MiddleLeft, false);
                    return;
                }
            }
            if (e.ColumnIndex == 3) {
                Color c3 = (txt == "\u2014") ? Color.FromArgb(84, 88, 96) : Color.FromArgb(143, 149, 160);
                Rectangle r3 = new Rectangle(cell.X + padLeft, cell.Y, Math.Max(10, w - padLeft - 6), cell.Height - 1);
                Skin.DrawText(e.Graphics, txt, regFont, r3, c3, cellBg, ContentAlignment.MiddleLeft, true);
                return;
            }
            if (e.ColumnIndex == 4) {
                int x = cell.X + padLeft;
                if (txt.StartsWith("Running")) {
                    e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                    using (SolidBrush db = new SolidBrush(Color.FromArgb(134, 184, 156)))
                        e.Graphics.FillEllipse(db, x, cell.Y + (cell.Height - 6f) / 2f, 6f, 6f);
                    Rectangle r4 = new Rectangle(x + 12, cell.Y, Math.Max(10, w - padLeft - 18), cell.Height - 1);
                    Skin.DrawText(e.Graphics, txt, boldFont, r4, Color.FromArgb(134, 184, 156), cellBg, ContentAlignment.MiddleLeft, true);
                    return;
                }
                Color c4 = txt == "Stopped" ? Color.FromArgb(120, 120, 120) : e.SubItem.ForeColor;
                Font f4 = txt == "Stopped" ? regFont : e.SubItem.Font;
                Rectangle r4b = new Rectangle(x, cell.Y, Math.Max(10, w - padLeft - 6), cell.Height - 1);
                Skin.DrawText(e.Graphics, txt, f4, r4b, c4, cellBg, ContentAlignment.MiddleLeft, true);
                return;
            }
            if (e.ColumnIndex == lv.Columns.Count - 1) {
                bool isRunning = (txt == "stop");
                e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                for (int i = 0; i < 3; i++) {
                    Rectangle br = GetActionRect(lv, e.ItemIndex, i);
                    bool bHov = (e.ItemIndex == hoverIdx && hoverBtn == i);
                    if (bHov) {
                        Color pill = (i == 0 && isRunning) ? Color.FromArgb(42, 24, 27) : Color.FromArgb(32, 32, 32);
                        FillRoundBox(e.Graphics, pill, br.X, br.Y, br.Width, br.Height, 6f);
                    }
                    if (i == 0) {
                        if (isRunning) {
                            Color fg = bHov ? Color.FromArgb(240, 155, 163) : Color.FromArgb(224, 128, 138);
                            Icon(e.Graphics, IconStop, true, fg, br.X + 7f, br.Y + 7f, 12f, 1.5f);
                        } else {
                            Color fg = bHov ? Color.FromArgb(110, 231, 183) : Color.FromArgb(52, 211, 153);
                            Icon(e.Graphics, IconPlay, true, fg, br.X + 6f, br.Y + 6f, 14f, 1.2f);
                        }
                    } else if (i == 1) {
                        Color fg = bHov ? Color.White : Color.FromArgb(168, 168, 168);
                        Icon(e.Graphics, IconEdit, false, fg, br.X + 6f, br.Y + 6f, 14f, 1.8f);
                    } else {
                        Color fg = bHov ? Color.White : Color.FromArgb(168, 168, 168);
                        using (SolidBrush dotBr = new SolidBrush(fg)) {
                            float cx = br.X + br.Width / 2f - 1.25f;
                            float cy = br.Y + br.Height / 2f;
                            e.Graphics.FillEllipse(dotBr, cx, cy - 5.6f, 2.5f, 2.5f);
                            e.Graphics.FillEllipse(dotBr, cx, cy - 1.25f, 2.5f, 2.5f);
                            e.Graphics.FillEllipse(dotBr, cx, cy + 3.1f, 2.5f, 2.5f);
                        }
                    }
                }
                return;
            }
        };
    }

    public static void AttachClients(ListView lv, Font regFont, Font boldFont) {
        SolidBrush bgBlack = new SolidBrush(Color.Black);
        SolidBrush sel = new SolidBrush(Color.FromArgb(29, 31, 36));
        SolidBrush hov = new SolidBrush(Color.FromArgb(16, 17, 20)), selHov = new SolidBrush(Color.FromArgb(35, 37, 43));
        Pen rowLine = new Pen(Color.FromArgb(24, 26, 30));
        int hoverIdx = -1;
        Action<int> redrawRow = delegate(int idx) {
            if (idx >= 0 && idx < lv.Items.Count) {
                try { lv.Invalidate(lv.GetItemRect(idx, ItemBoundsPortion.Entire)); } catch { }
            }
        };
        lv.MouseMove += delegate(object s, MouseEventArgs e) {
            ListViewItem hit = lv.GetItemAt(e.X, e.Y);
            int idx = hit != null ? hit.Index : -1;
            if (idx != hoverIdx) { int prev = hoverIdx; hoverIdx = idx; redrawRow(prev); redrawRow(hoverIdx); }
            lv.Cursor = idx >= 0 ? Cursors.Hand : Cursors.Default;
        };
        lv.MouseLeave += delegate { if (hoverIdx >= 0) { int prev = hoverIdx; hoverIdx = -1; redrawRow(prev); } lv.Cursor = Cursors.Default; };
        lv.DrawColumnHeader += delegate { };
        lv.DrawItem += delegate { };
        lv.DrawSubItem += delegate(object s, DrawListViewSubItemEventArgs e) {
            int w = e.Header.Width;
            Rectangle cell = new Rectangle(e.Bounds.X, e.Bounds.Y, w, e.Bounds.Height);
            bool isHov = (e.ItemIndex == hoverIdx);
            Color cellBg = e.Item.Selected ? (isHov ? selHov.Color : sel.Color) : (isHov ? hov.Color : e.Item.BackColor);
            if (e.Item.Selected) e.Graphics.FillRectangle(isHov ? selHov : sel, cell);
            else if (isHov) e.Graphics.FillRectangle(hov, cell);
            else if (e.Item.BackColor.ToArgb() == Color.Black.ToArgb()) { e.Graphics.FillRectangle(bgBlack, cell); cellBg = Color.Black; }
            else using (SolidBrush back = new SolidBrush(e.Item.BackColor)) e.Graphics.FillRectangle(back, cell);
            if (e.ItemIndex < lv.Items.Count - 1)
                e.Graphics.DrawLine(rowLine, cell.Left, cell.Bottom - 1, cell.Right, cell.Bottom - 1);
            int padLeft = e.ColumnIndex == 0 ? 0 : 12;
            Font f = (e.ColumnIndex == 1 || e.ColumnIndex == 6) ? boldFont : regFont;
            Color fg = e.ColumnIndex == 6 ? e.SubItem.ForeColor
                     : (e.ColumnIndex == 0 || e.ColumnIndex == 1 || e.ColumnIndex == 3) ? Color.FromArgb(200, 204, 212)
                     : Color.FromArgb(143, 149, 160);
            Rectangle r = new Rectangle(cell.X + padLeft, cell.Y, Math.Max(10, w - padLeft - 6), cell.Height - 1);
            Skin.DrawText(e.Graphics, e.SubItem.Text, f, r, fg, cellBg, ContentAlignment.MiddleLeft, true);
        };
    }

    public static void AttachLog(ListView lv, Font regFont, Font boldFont) {
        SolidBrush bgBlack = new SolidBrush(Color.Black);
        SolidBrush hov = new SolidBrush(Color.FromArgb(16, 17, 20));
        Pen rowLine = new Pen(Color.FromArgb(24, 26, 30));
        int hoverIdx = -1;
        Action<int> redrawRow = delegate(int idx) {
            if (idx >= 0 && idx < lv.Items.Count) {
                try { lv.Invalidate(lv.GetItemRect(idx, ItemBoundsPortion.Entire)); } catch { }
            }
        };
        lv.MouseMove += delegate(object s, MouseEventArgs e) {
            ListViewItem hit = lv.GetItemAt(e.X, e.Y);
            int idx = hit != null ? hit.Index : -1;
            if (idx != hoverIdx) { int prev = hoverIdx; hoverIdx = idx; redrawRow(prev); redrawRow(hoverIdx); }
        };
        lv.MouseLeave += delegate { if (hoverIdx >= 0) { int prev = hoverIdx; hoverIdx = -1; redrawRow(prev); } };
        lv.DrawColumnHeader += delegate { };
        lv.DrawItem += delegate { };
        lv.DrawSubItem += delegate(object s, DrawListViewSubItemEventArgs e) {
            int w = e.Header.Width;
            Rectangle cell = new Rectangle(e.Bounds.X, e.Bounds.Y, w, e.Bounds.Height);
            Color cellBg = (e.ItemIndex == hoverIdx) ? hov.Color : e.Item.BackColor;
            if (e.ItemIndex == hoverIdx) e.Graphics.FillRectangle(hov, cell);
            else if (e.Item.BackColor.ToArgb() == Color.Black.ToArgb()) { e.Graphics.FillRectangle(bgBlack, cell); cellBg = Color.Black; }
            else using (SolidBrush back = new SolidBrush(e.Item.BackColor)) e.Graphics.FillRectangle(back, cell);
            if (e.ItemIndex < lv.Items.Count - 1)
                e.Graphics.DrawLine(rowLine, cell.Left, cell.Bottom - 1, cell.Right, cell.Bottom - 1);
            int padLeft = e.ColumnIndex == 0 ? 0 : 12;
            Font f = e.ColumnIndex == 1 ? boldFont : regFont;
            Color fg = e.ColumnIndex == 0 ? Color.FromArgb(115, 120, 130)
                     : e.ColumnIndex == 1 ? (e.SubItem.Text == "System" ? Color.FromArgb(143, 149, 160) : Color.FromArgb(200, 204, 212))
                     : e.SubItem.ForeColor;
            Rectangle r = new Rectangle(cell.X + padLeft, cell.Y, Math.Max(10, w - padLeft - 6), cell.Height - 1);
            Skin.DrawText(e.Graphics, e.SubItem.Text, f, r, fg, cellBg, ContentAlignment.MiddleLeft, true);
        };
    }

    public static void DrawGearIcon(Graphics g, Color color, float x, float y, float size, float strokeWidth) {
        float k = size / 24f;
        float cx = x + size / 2f;
        float cy = y + size / 2f;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (Pen pen = new Pen(color, strokeWidth * k)) {
            pen.LineJoin = LineJoin.Round;
            pen.StartCap = LineCap.Round;
            pen.EndCap = LineCap.Round;
            int teeth = 8;
            float rOuter = 9.8f * k;
            float rInner = 7.1f * k;
            PointF[] pts = new PointF[teeth * 4];
            for (int i = 0; i < teeth; i++) {
                double baseDeg = i * (360.0 / teeth);
                double[] degs = new double[] { baseDeg - 13.0, baseDeg - 7.5, baseDeg + 7.5, baseDeg + 13.0 };
                float[] rads = new float[] { rInner, rOuter, rOuter, rInner };
                for (int j = 0; j < 4; j++) {
                    double rad = degs[j] * Math.PI / 180.0;
                    pts[i * 4 + j] = new PointF(cx + (float)Math.Cos(rad) * rads[j], cy + (float)Math.Sin(rad) * rads[j]);
                }
            }
            using (GraphicsPath gp = new GraphicsPath()) {
                gp.AddClosedCurve(pts, 0.22f);
                g.DrawPath(pen, gp);
            }
            float cr = 3.0f * k;
            g.DrawEllipse(pen, cx - cr, cy - cr, cr * 2f, cr * 2f);
        }
    }

    public static void Icon(Graphics g, string data, bool filled, Color color, float x, float y, float size) {
        Icon(g, data, filled, color, x, y, size, 1.8f);
    }

    public static void Icon(Graphics g, string data, bool filled, Color color, float x, float y, float size, float strokeWidth) {
        if (data == "GEAR") { DrawGearIcon(g, color, x, y, size, strokeWidth); return; }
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
            using (Pen pen = new Pen(color, strokeWidth * k)) {
                pen.LineJoin = LineJoin.Round; pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round;
                if (filled) using (SolidBrush brush = new SolidBrush(color)) g.FillPath(brush, path);
                else g.DrawPath(pen, path);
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

public class CrispLabel : Control {
    public ContentAlignment TextAlign = ContentAlignment.MiddleLeft;
    public bool AutoEllipsis { get; set; }
    public bool UseMnemonic { get; set; }
    public bool UseCompatibleTextRendering { get; set; }
    public bool AutoFit;
    public CrispLabel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
        Height = 20;
    }
    public void FitSize() {
        if (!AutoFit || Font == null) return;
        int w = Skin.MeasureWidth(Text, Font) + Padding.Horizontal + 2;
        if (MaximumSize.Width > 0 && w > MaximumSize.Width) w = MaximumSize.Width;
        int h = Math.Max(Height, Font.Height + Padding.Vertical + 4);
        if (MaximumSize.Height > 0 && h > MaximumSize.Height) h = MaximumSize.Height;
        if (Width != w || Height != h) Size = new Size(Math.Max(1, w), Math.Max(1, h));
    }
    protected override void OnTextChanged(EventArgs e) { base.OnTextChanged(e); FitSize(); Invalidate(); }
    protected override void OnFontChanged(EventArgs e) { base.OnFontChanged(e); FitSize(); Invalidate(); }
    protected override void OnPaddingChanged(EventArgs e) { base.OnPaddingChanged(e); FitSize(); Invalidate(); }
    protected override void OnPaint(PaintEventArgs e) {
        Color bg = BackColor == Color.Transparent ? (Parent != null ? Parent.BackColor : Color.Black) : BackColor;
        e.Graphics.Clear(bg);
        Rectangle r = new Rectangle(Padding.Left, Padding.Top, Math.Max(1, Width - Padding.Horizontal), Math.Max(1, Height - Padding.Vertical));
        Skin.DrawText(e.Graphics, Text, Font, r, ForeColor, bg, TextAlign, AutoEllipsis);
    }
}

public class HoverWheelFilter : IMessageFilter {
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point pt);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    public bool PreFilterMessage(ref Message m) {
        if (m.Msg != 0x020A) return false;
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
    [StructLayout(LayoutKind.Sequential)] struct NativeMsg {
        public IntPtr hWnd;
        public uint msg;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public Point pt;
    }
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);
    [DllImport("dwmapi.dll")] static extern int DwmFlush();
    [DllImport("user32.dll")] static extern bool PeekMessage(out NativeMsg lpMsg, IntPtr hWnd, uint min, uint max, uint remove);
    [DllImport("user32.dll")] static extern bool RedrawWindow(IntPtr hWnd, IntPtr lprcUpdate, IntPtr hrgnUpdate, uint flags);

    static readonly System.Collections.Generic.List<Func<bool>> jobs = new System.Collections.Generic.List<Func<bool>>();
    static readonly System.Collections.Generic.List<Func<bool>> vsyncJobs = new System.Collections.Generic.List<Func<bool>>();
    static readonly System.Diagnostics.Stopwatch vsyncClock = System.Diagnostics.Stopwatch.StartNew();
    static Timer timer;
    static Timer vsyncBackupTimer;
    static bool hiRes;
    static bool idleHooked;
    static bool inIdleLoop;
    static long lastVsyncMs;

    public static bool IsVSyncActive { get { return vsyncJobs.Count > 0; } }
    public static bool FastSlide;
    public static event Action FastSlideEnded;

    public static void FireFastSlideEnded() {
        Action cb = FastSlideEnded;
        if (cb != null) {
            try { cb(); } catch { }
        }
    }

    public static void EndFastSlide() {
        if (!FastSlide) return;
        FastSlide = false;
        FireFastSlideEnded();
    }

    public static void FlushPaint(IntPtr hwnd) {
        if (hwnd != IntPtr.Zero) RedrawWindow(hwnd, IntPtr.Zero, IntPtr.Zero, 0x0180); // RDW_UPDATENOW | RDW_ALLCHILDREN
    }

    public static void Init() {
        if (!hiRes) { try { timeBeginPeriod(1); hiRes = true; } catch { } }
    }
    public static void Shutdown() {
        StopVSyncLoop();
        EndFastSlide();
        if (vsyncBackupTimer != null) { vsyncBackupTimer.Dispose(); vsyncBackupTimer = null; }
        vsyncJobs.Clear();
        if (timer != null) { timer.Stop(); timer.Dispose(); timer = null; }
        jobs.Clear();
        if (hiRes) { try { timeEndPeriod(1); hiRes = false; } catch { } }
    }
    public static void Add(Func<bool> step) {
        Init();
        if (!jobs.Contains(step)) jobs.Add(step);
        if (timer == null) {
            timer = new Timer();
            timer.Interval = 7;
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
    public static void AddVSync(Func<bool> step) {
        Init();
        if (!vsyncJobs.Contains(step)) vsyncJobs.Add(step);
        if (!idleHooked) {
            idleHooked = true;
            Application.Idle += OnAppIdle;
        }
        if (vsyncBackupTimer == null) {
            vsyncBackupTimer = new Timer();
            vsyncBackupTimer.Interval = 6;
            vsyncBackupTimer.Tick += delegate {
                if (vsyncJobs.Count == 0) { StopVSyncLoop(); return; }
                if (!inIdleLoop && (vsyncClock.ElapsedMilliseconds - lastVsyncMs) >= 6) {
                    StepVSyncJobs();
                }
            };
        }
        if (!vsyncBackupTimer.Enabled) vsyncBackupTimer.Start();
    }
    static void StopVSyncLoop() {
        if (idleHooked) {
            Application.Idle -= OnAppIdle;
            idleHooked = false;
        }
        if (vsyncBackupTimer != null && vsyncBackupTimer.Enabled) {
            vsyncBackupTimer.Stop();
        }
        EndFastSlide();
    }
    static void StepVSyncJobs() {
        lastVsyncMs = vsyncClock.ElapsedMilliseconds;
        for (int i = vsyncJobs.Count - 1; i >= 0; i--) {
            bool keep = false;
            try { keep = vsyncJobs[i](); } catch { keep = false; }
            if (!keep) vsyncJobs.RemoveAt(i);
        }
        if (vsyncJobs.Count == 0) StopVSyncLoop();
    }
    static void OnAppIdle(object sender, EventArgs e) {
        if (inIdleLoop || vsyncJobs.Count == 0) return;
        inIdleLoop = true;
        try {
            NativeMsg msg;
            while (vsyncJobs.Count > 0 && !PeekMessage(out msg, IntPtr.Zero, 0, 0, 0)) {
                if ((vsyncClock.ElapsedMilliseconds - lastVsyncMs) >= 4) {
                    StepVSyncJobs();
                    if (vsyncJobs.Count == 0) break;
                }
                try {
                    if (DwmFlush() != 0) System.Threading.Thread.Sleep(4);
                } catch {
                    System.Threading.Thread.Sleep(4);
                }
            }
        } finally {
            inIdleLoop = false;
            if (vsyncJobs.Count == 0) StopVSyncLoop();
        }
    }
}

public class SmoothCaptionButton : Button {
    public string Kind; // "min", "max", "close"
    public bool IsMaximized;
    float hoverT;
    bool hover;
    readonly Func<bool> step;
    public SmoothCaptionButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Size = new Size(40, 36);
        Margin = new Padding(0);
        TabStop = false;
        step = Animate;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float t = hover ? 1f : 0f;
        hoverT += (t - hoverT) * 0.30f;
        bool done = Math.Abs(t - hoverT) < 0.008f;
        if (done) hoverT = t;
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Kick(); base.OnMouseLeave(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color baseBg = Parent != null ? Parent.BackColor : Color.Black;
        Color hotBg = Kind == "close" ? Color.FromArgb(196, 43, 28) : Color.FromArgb(38, 38, 38);
        g.Clear(Lerp(baseBg, hotBg, hoverT));
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color fg = Lerp(Color.FromArgb(200, 200, 200), Color.White, hoverT);
        using (Pen pen = new Pen(fg, 1.15f)) {
            int cx = Width / 2, cy = Height / 2;
            if (Kind == "min") g.DrawLine(pen, cx - 4, cy, cx + 4, cy);
            else if (Kind == "max") {
                if (IsMaximized) {
                    g.DrawRectangle(pen, cx - 4, cy - 2, 6, 6);
                    g.DrawLine(pen, cx - 2, cy - 4, cx + 4, cy - 4);
                    g.DrawLine(pen, cx + 4, cy - 4, cx + 4, cy + 2);
                } else {
                    g.DrawRectangle(pen, cx - 4, cy - 4, 8, 8);
                }
            } else {
                g.DrawLine(pen, cx - 4, cy - 4, cx + 4, cy + 4);
                g.DrawLine(pen, cx + 4, cy - 4, cx - 4, cy + 4);
            }
        }
    }
}

public class SmoothToggle : CheckBox {
    public bool Dimmed;
    float pos, hoverT, pressT, dimT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothToggle() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        Cursor = Cursors.Hand;
        AutoSize = false;
        step = Animate;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tPos = Checked ? 1f : 0f;
        float tHov = (hover && Enabled) ? 1f : 0f;
        float tPrs = (down && Enabled) ? 1f : 0f;
        float tDim = (Dimmed || !Enabled) ? 1f : 0f;
        pos    += (tPos - pos)    * 0.28f;
        hoverT += (tHov - hoverT) * 0.28f;
        pressT += (tPrs - pressT) * 0.35f;
        dimT   += (tDim - dimT)   * 0.25f;
        bool done = Math.Abs(tPos - pos) < 0.008f && Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tPrs - pressT) < 0.008f && Math.Abs(tDim - dimT) < 0.008f;
        if (done) { pos = tPos; hoverT = tHov; pressT = tPrs; dimT = tDim; }
        Invalidate();
        return !done;
    }
    public void RefreshDim() { Kick(); }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else { pos = Checked ? 1f : 0f; dimT = (Dimmed || !Enabled) ? 1f : 0f; Invalidate(); } }
    protected override void OnCheckedChanged(EventArgs e) { base.OnCheckedChanged(e); Kick(); }
    protected override void OnEnabledChanged(EventArgs e) { base.OnEnabledChanged(e); Cursor = Enabled ? Cursors.Hand : Cursors.Default; Kick(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Kick(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left && Enabled) { down = true; Kick(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Kick(); base.OnMouseUp(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = Parent != null ? Parent.BackColor : Color.Black;
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        int y = (Height - 18) / 2;
        Color offCol = Lerp(Color.FromArgb(46, 46, 46), Color.FromArgb(64, 64, 64), hoverT);
        Color onCol  = Lerp(Color.FromArgb(255, 255, 255), Color.FromArgb(230, 230, 230), hoverT);
        Color track  = Lerp(Lerp(offCol, onCol, pos), bg, dimT * 0.5f);
        using (GraphicsPath p = new GraphicsPath()) {
            p.AddArc(0, y, 18, 18, 90, 180);
            p.AddArc(16, y, 18, 18, 270, 180);
            p.CloseFigure();
            using (SolidBrush br = new SolidBrush(track)) g.FillPath(br, p);
        }
        float knobW = 12f + 2f * pressT;
        float x = 3f + pos * (16f - (knobW - 12f));
        Color knobCol = Lerp(Lerp(Color.FromArgb(220, 220, 220), Color.White, hoverT), Color.Black, pos);
        knobCol = Lerp(knobCol, track, dimT * 0.35f);
        using (GraphicsPath kp = new GraphicsPath()) {
            kp.AddArc(x, y + 3, 12, 12, 90, 180);
            kp.AddArc(x + knobW - 12f, y + 3, 12, 12, 270, 180);
            kp.CloseFigure();
            using (SolidBrush kb = new SolidBrush(knobCol)) g.FillPath(kb, kp);
        }
        if (!string.IsNullOrEmpty(Text)) {
            Rectangle r = new Rectangle(42, 0, Math.Max(10, Width - 42), Height);
            Color textCol = Lerp(Lerp(ForeColor, Color.White, hoverT), bg, dimT * 0.5f);
            Skin.DrawText(g, Text, Font, r, textCol, bg, ContentAlignment.MiddleLeft, false);
        }
    }
}

public class SmoothIconButton : Button {
    public string IconData;
    public bool IconFilled;
    public bool KeepTintOnHover;
    public float IconSize = 14f;
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothIconButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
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
            Color pill = Lerp(bg, Lerp(Color.FromArgb(32, 32, 32), Color.FromArgb(44, 44, 44), pressT), hoverT);
            FillRound(g, pill, 1, 1, Width - 2, Height - 2, 6f);
        }
        Color fg = Enabled ? ForeColor : Color.FromArgb(80, 80, 80);
        if (Enabled && hoverT > 0.01f) {
            Color target = KeepTintOnHover ? ControlPaint.Light(ForeColor, 0.35f) : Color.White;
            fg = Lerp(ForeColor, target, hoverT);
        }
        float size = IconSize * (1f - 0.10f * pressT);
        if (!string.IsNullOrEmpty(IconData)) {
            Skin.Icon(g, IconData, IconFilled, fg, (Width - size) / 2f, (Height - size) / 2f, size, 1.8f);
        }
    }
}

public class SmoothTextButton : Button {
    public Color BorderColor = Color.Empty;
    public Color HoverBorderColor = Color.Empty;
    public float CornerRadius = 6f;
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothTextButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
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
        bool light = baseFill.GetBrightness() > 0.8f;
        Color hovFill = light ? Color.FromArgb(226, 226, 226) : Color.FromArgb(42, 42, 42);
        Color prsFill = light ? Color.FromArgb(208, 208, 208) : Color.FromArgb(50, 50, 50);
        Color fill = Enabled ? Lerp(Lerp(baseFill, hovFill, hoverT), prsFill, pressT) : Color.FromArgb(30, 30, 30);
        Color fg = Enabled ? ForeColor : Color.FromArgb(90, 90, 90);
        float inset = 0.5f + pressT * 0.6f;
        float x = inset, y = inset, w = Width - 1f - inset * 2f, h = Height - 1f - inset * 2f, d = CornerRadius * 2f;
        using (var p = new GraphicsPath()) {
            p.AddArc(x, y, d, d, 180, 90); p.AddArc(x + w - d, y, d, d, 270, 90);
            p.AddArc(x + w - d, y + h - d, d, d, 0, 90); p.AddArc(x, y + h - d, d, d, 90, 90);
            p.CloseFigure();
            using (var br = new SolidBrush(fill)) g.FillPath(br, p);
            if (!BorderColor.IsEmpty) {
                Color ec = HoverBorderColor.IsEmpty ? BorderColor : Lerp(BorderColor, HoverBorderColor, hoverT);
                using (var pen = new Pen(ec, 1f)) g.DrawPath(pen, p);
            }
        }
        Skin.DrawText(g, Text, Font, ClientRectangle, fg, fill, ContentAlignment.MiddleCenter, false);
    }
}

public class SmoothInputBox : Panel {
    float focusT, hoverT;
    bool hover;
    readonly Func<bool> step;
    Control inner;
    public SmoothInputBox() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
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
        float tFoc = (ContainsFocus && Enabled) ? 1f : 0f;
        float tHov = (hover && Enabled) ? 1f : 0f;
        focusT += (tFoc - focusT) * 0.30f;
        hoverT += (tHov - hoverT) * 0.28f;
        bool done = Math.Abs(tFoc - focusT) < 0.008f && Math.Abs(tHov - hoverT) < 0.008f;
        if (done) { focusT = tFoc; hoverT = tHov; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e) {
        base.OnEnabledChanged(e);
        Cursor = Enabled ? Cursors.IBeam : Cursors.Default;
        if (inner != null) {
            inner.Enabled = Enabled;
            inner.BackColor = Enabled ? Color.FromArgb(9, 10, 12) : Color.FromArgb(7, 7, 9);
            inner.ForeColor = Enabled ? Color.FromArgb(200, 204, 212) : Color.FromArgb(90, 94, 102);
        }
        Invalidate();
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { if (!ClientRectangle.Contains(PointToClient(Cursor.Position))) { hover = false; Kick(); } base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (Enabled && inner != null) inner.Focus(); base.OnMouseDown(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : Color.Black);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color fill = Enabled ? Color.FromArgb(9, 10, 12) : Color.FromArgb(7, 7, 9);
        Color edge = Enabled
            ? Lerp(Lerp(Color.FromArgb(29, 31, 36), Color.FromArgb(62, 66, 76), hoverT), Color.FromArgb(212, 216, 224), focusT)
            : Color.FromArgb(24, 26, 30);
        float d = 12f; // r=6px
        using (var path = new GraphicsPath())
        using (var bgBrush = new SolidBrush(fill))
        using (var edgePen = new Pen(edge, 1f)) {
            path.AddArc(0.5f, 0.5f, d, d, 180, 90); path.AddArc(Width - 1.5f - d, 0.5f, d, d, 270, 90);
            path.AddArc(Width - 1.5f - d, Height - 1.5f - d, d, d, 0, 90); path.AddArc(0.5f, Height - 1.5f - d, d, d, 90, 90);
            path.CloseFigure();
            g.FillPath(bgBrush, path);
            g.DrawPath(edgePen, path);
        }
    }
}

public class SmoothDropdownButton : Button {
    public bool IsInputVariant;
    public bool IsOpen;
    public Font TagFont;
    public string PlaceholderText = "Pick an option";
    float hoverT, pressT, openT;
    bool hover, down;
    readonly Func<bool> step;
    public SmoothDropdownButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        Height = 26;
        step = Animate;
    }
    public void SetOpen(bool open) {
        IsOpen = open;
        Kick();
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tHov = (hover && Enabled) ? 1f : 0f;
        float tPrs = (down && Enabled) ? 1f : 0f;
        float tOpen = IsOpen ? 1f : 0f;
        hoverT += (tHov - hoverT) * 0.28f;
        pressT += (tPrs - pressT) * 0.36f;
        openT  += (tOpen - openT) * 0.28f;
        bool done = Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tPrs - pressT) < 0.008f && Math.Abs(tOpen - openT) < 0.008f;
        if (done) { hoverT = tHov; pressT = tPrs; openT = tOpen; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else { openT = IsOpen ? 1f : 0f; Invalidate(); } }
    public void FitWidth() {
        int padL = IsInputVariant ? 10 : 8;
        int padR = IsInputVariant ? 10 : 8;
        int tw = Skin.MeasureWidth(Text ?? "", Font);
        Width = Math.Max(48, padL + tw + 6 + 14 + padR);
    }
    protected override void OnTextChanged(EventArgs e) { base.OnTextChanged(e); if (!IsInputVariant && Font != null) FitWidth(); Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e) { base.OnEnabledChanged(e); Cursor = Enabled ? Cursors.Hand : Cursors.Default; if (!Enabled) { hover = false; down = false; hoverT = 0f; pressT = 0f; } Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Kick(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left && Enabled) { down = true; Kick(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Kick(); base.OnMouseUp(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    static void RoundPath(GraphicsPath p, float x, float y, float w, float h, float r) {
        float d = r * 2f;
        p.AddArc(x, y, d, d, 180, 90); p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90); p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = Parent != null ? Parent.BackColor : Color.Black;
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        float actT = Math.Max(hoverT, openT);
        Color btnBg = bg;
        if (IsInputVariant) {
            Color fill = Enabled ? Color.FromArgb(10, 10, 10) : Color.FromArgb(7, 7, 7);
            btnBg = fill;
            Color edge = Enabled ? Lerp(Lerp(Color.FromArgb(38, 38, 38), Color.FromArgb(70, 70, 70), hoverT), Color.White, Math.Max(openT, Focused ? 1f : 0f)) : Color.FromArgb(26, 26, 26);
            using (var p = new GraphicsPath()) {
                RoundPath(p, 0.5f, 0.5f, Width - 2f, Height - 2f, 6f);
                using (var br = new SolidBrush(fill)) g.FillPath(br, p);
                using (var pen = new Pen(edge, 1f)) g.DrawPath(pen, p);
            }
        } else if (Enabled && actT > 0.01f) {
            Color fill = Lerp(bg, Color.FromArgb(23, 23, 23), actT);
            btnBg = fill;
            using (var p = new GraphicsPath()) {
                RoundPath(p, 0f, 0f, Width - 1f, Height - 1f, 6f);
                using (var br = new SolidBrush(fill)) g.FillPath(br, p);
            }
        }

        int padL = IsInputVariant ? 10 : 8;
        int padR = IsInputVariant ? 10 : 8;
        int chevBox = 14;
        int chevX = Width - padR - chevBox;
        Color textCol = !Enabled ? Color.FromArgb(88, 92, 100)
                      : (string.IsNullOrEmpty(Text) ? Color.FromArgb(143, 149, 160) : Lerp(Color.FromArgb(200, 204, 212), Color.FromArgb(212, 216, 224), actT));
        string drawTxt = string.IsNullOrEmpty(Text) ? PlaceholderText : Text;
        int tagRight = chevX - 6;

        int bOpen = drawTxt.LastIndexOf(" [");
        if (bOpen > 0 && drawTxt.EndsWith("]")) {
            string leftTxt = drawTxt.Substring(0, bOpen).TrimEnd();
            string tagTxt = drawTxt.Substring(bOpen + 2, drawTxt.Length - bOpen - 3);
            Font tf = TagFont != null ? TagFont : Font;
            int twTag = Skin.MeasureWidth(g, tagTxt, tf);
            int bw = twTag + 12;
            int bh = 18;
            int bx = tagRight - bw;
            int by = (Height - bh) / 2;
            Color tagBg = Color.FromArgb(26, 26, 26);
            using (var bp = new GraphicsPath()) {
                RoundPath(bp, bx, by, bw, bh, 4f);
                using (var bbr = new SolidBrush(tagBg)) g.FillPath(bbr, bp);
            }
            Skin.DrawText(g, tagTxt, tf, new Rectangle(bx, by, bw, bh), Color.FromArgb(165, 165, 165), tagBg, ContentAlignment.MiddleCenter, false);
            Rectangle lr = new Rectangle(padL, 0, Math.Max(16, bx - padL - 6), Height);
            Skin.DrawText(g, leftTxt, Font, lr, textCol, btnBg, ContentAlignment.MiddleLeft, true);
        } else {
            Rectangle tr = new Rectangle(padL, 0, Math.Max(16, chevX - 6 - padL), Height);
            Skin.DrawText(g, drawTxt, Font, tr, textCol, btnBg, ContentAlignment.MiddleLeft, true);
        }

        Color chevCol = !Enabled ? Color.FromArgb(62, 66, 74) : Lerp(Color.FromArgb(132, 138, 148), Color.FromArgb(200, 204, 212), actT);
        var state = g.Save();
        g.TranslateTransform(chevX + chevBox / 2f, Height / 2f);
        g.RotateTransform(180f * openT);
        Skin.Icon(g, "M 6 9 L 12 15 L 18 9", false, chevCol, -chevBox / 2f, -chevBox / 2f, chevBox, 2.0f);
        g.Restore(state);
    }
}

public class HoverRowPanel : Panel {
    public Color BaseColor = Color.Black;
    public Color HoverColor = Color.FromArgb(13, 13, 13);
    public Color BorderBottomColor = Color.FromArgb(20, 20, 20);
    public bool ShowBottomBorder = true;
    public float HoverCornerRadius = 0f;
    float hoverT;
    bool hover;
    readonly Func<bool> step;
    public HoverRowPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = Color.Black;
        step = Animate;
    }
    public void BindHover(Control c) {
        c.MouseEnter += delegate { hover = true; Kick(); };
        c.MouseLeave += delegate { if (!ClientRectangle.Contains(PointToClient(Cursor.Position))) { hover = false; Kick(); } };
    }
    bool Animate() {
        if (IsDisposed) return false;
        float t = hover ? 1f : 0f;
        hoverT += (t - hoverT) * 0.28f;
        bool done = Math.Abs(t - hoverT) < 0.008f;
        if (done) hoverT = t;
        Color cur = Lerp(BaseColor, HoverColor, hoverT);
        BackColor = cur;
        foreach (Control ch in Controls) {
            if (ch is Label || ch is CrispLabel) ch.BackColor = cur;
            ch.Invalidate();
        }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { if (!ClientRectangle.Contains(PointToClient(Cursor.Position))) { hover = false; Kick(); } base.OnMouseLeave(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : BaseColor);
        Color cur = Lerp(BaseColor, HoverColor, hoverT);
        if (HoverCornerRadius > 0.1f && hoverT > 0.01f) {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            float d = HoverCornerRadius * 2f;
            using (var p = new GraphicsPath())
            using (var br = new SolidBrush(cur)) {
                p.AddArc(0, 0, d, d, 180, 90); p.AddArc(Width - d, 0, d, d, 270, 90);
                p.AddArc(Width - d, Height - d - 1, d, d, 0, 90); p.AddArc(0, Height - d - 1, d, d, 90, 90);
                p.CloseFigure();
                g.FillPath(br, p);
            }
        } else {
            using (var br = new SolidBrush(cur)) g.FillRectangle(br, 0, 0, Width, Height);
        }
        if (ShowBottomBorder) {
            using (var pen = new Pen(BorderBottomColor, 1f))
                g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
        }
    }
}

public class DarkListHeader : Control {
    readonly ListView target;
    public bool RightAlignLast;
    public DarkListHeader(ListView target) {
        this.target = target;
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        Dock = DockStyle.Top;
        Height = 33;
        BackColor = Color.Black;
        ForeColor = Color.FromArgb(132, 138, 148);
        target.Resize += delegate { Invalidate(); };
        target.ColumnWidthChanged += delegate { Invalidate(); };
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(BackColor);
        using (Pen p = new Pen(Color.FromArgb(29, 31, 36), 1f))
            g.DrawLine(p, 0, Height - 1, Width, Height - 1);
        int x = 0;
        for (int i = 0; i < target.Columns.Count; i++) {
            ColumnHeader ch = target.Columns[i];
            int cw = ch.Width;
            bool isLast = (i == target.Columns.Count - 1);
            int padLeft = i == 0 ? 0 : 12;
            int rRight = (isLast && RightAlignLast) ? Math.Min(x + cw, Width - 2) : (x + cw);
            int rw = Math.Max(10, rRight - (x + padLeft) - (isLast && RightAlignLast ? 0 : 6));
            Rectangle r = new Rectangle(x + padLeft, 0, rw, Height - 1);
            Skin.DrawText(g, ch.Text, Font, r, ForeColor, BackColor, (isLast && RightAlignLast) ? ContentAlignment.MiddleRight : ContentAlignment.MiddleLeft, !(isLast && RightAlignLast));
            x += cw;
        }
    }
}

public class SidebarNavButton : Control {
    public string LabelText;
    public string IconData;
    public bool IconFilled;
    public bool IsActive;
    public bool Collapsed;
    public float CollapseT;
    public bool IsMacro;
    public bool MacroActive;
    public int BadgeCount;
    public bool GreenBadge;
    public Font BadgeFont;
    float hoverT, pressT, activeT;
    bool hover, down;
    readonly Func<bool> step;
    public SidebarNavButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        Cursor = Cursors.Hand;
        BadgeCount = -1;
        step = Animate;
    }
    public void RefreshState() { Kick(); }
    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        activeT = IsActive ? 1f : 0f;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tHov = hover ? 1f : 0f;
        float tPrs = down ? 1f : 0f;
        float tAct = IsActive ? 1f : 0f;
        hoverT  += (tHov - hoverT)  * 0.34f;
        pressT  += (tPrs - pressT)  * 0.40f;
        activeT += (tAct - activeT) * 0.40f;
        bool done = Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tPrs - pressT) < 0.008f && Math.Abs(tAct - activeT) < 0.008f;
        if (done) { hoverT = tHov; pressT = tPrs; activeT = tAct; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else { activeT = IsActive ? 1f : 0f; Invalidate(); } }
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
        Color bg = Parent != null ? Parent.BackColor : Color.FromArgb(12, 12, 12);
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color hovBg = Lerp(bg, Color.FromArgb(20, 20, 20), hoverT);
        Color targetBg = Lerp(hovBg, Color.FromArgb(26, 26, 26), activeT);
        if (pressT > 0.02f) targetBg = Lerp(targetBg, Color.FromArgb(32, 32, 32), pressT);
        if (activeT > 0.01f || hoverT > 0.01f) FillRound(g, targetBg, 0, 0, Width - 1, Height - 1, 6f);
        if (activeT > 0.05f) {
            using (SolidBrush bar = new SolidBrush(Color.FromArgb((int)(255 * activeT), 212, 216, 224)))
                g.FillRectangle(bar, 0, 6, 2, Math.Max(4, Height - 12));
        }
        Color idleFg = Lerp(Color.FromArgb(143, 149, 160), Color.FromArgb(200, 204, 212), hoverT);
        Color fg = Lerp(idleFg, Color.FromArgb(212, 216, 224), activeT);
        float iconSz = 16f;
        float ct = Math.Max(0f, Math.Min(1f, CollapseT));
        // Expanded x=12, collapsed (w=38) centered x=11: keeps icons rock-solid instead of drifting across label text mid-slide.
        float iconX = 12f - 1f * ct;
        if (!string.IsNullOrEmpty(IconData))
            Skin.Icon(g, IconData, IconFilled, fg, iconX, (Height - iconSz) / 2f, iconSz, 1.8f);
        float textA = Math.Max(0f, Math.Min(1f, 1f - ct * 2.2f));
        int rightReserve = 12;
        if (IsMacro) {
            float d = 8f - 1f * ct;
            float dx = (Width - 20f) + ((Width - 11f) - (Width - 20f)) * ct;
            float dy = ((Height - 8f) / 2f) + (5f - ((Height - 8f) / 2f)) * ct;
            if (MacroActive) using (SolidBrush db = new SolidBrush(Color.FromArgb(16, 185, 129))) g.FillEllipse(db, dx, dy, d, d);
            else using (Pen dp = new Pen(Color.FromArgb(85, 85, 85), 1.1f)) g.DrawEllipse(dp, dx, dy, d, d);
            rightReserve = 28;
        } else if (BadgeCount > 0 && textA > 0.02f && Width > 54) {
            string bs = BadgeCount.ToString();
            Font bf = BadgeFont != null ? BadgeFont : Font;
            Color bCol = GreenBadge ? Color.FromArgb(134, 184, 156) : Lerp(Color.FromArgb(102, 102, 102), Color.FromArgb(168, 168, 168), activeT);
            int bTw = Skin.MeasureWidth(g, bs, bf);
            int bw = Math.Max(18, bTw + 6);
            Rectangle br = new Rectangle(Width - 12 - bw, 0, bw, Height);
            Skin.DrawTextAlpha(g, bs, bf, br, bCol, targetBg, textA, ContentAlignment.MiddleRight, false);
            rightReserve = bw + 18;
        }
        if (textA > 0.02f && Width > 54) {
            Rectangle tr = new Rectangle(38, 0, Math.Max(10, Width - 38 - rightReserve), Height);
            Skin.DrawTextAlpha(g, LabelText ?? "", Font, tr, fg, targetBg, textA, ContentAlignment.MiddleLeft, ct < 0.01f);
        }
    }
}

public class GhostActionButton : Button {
    public string IconData;
    public bool IconFilled;
    public bool IconOnRight;
    public float IconSize = 14f;
    public float IconStroke = 1.8f;
    public bool IsDanger;
    public bool IsPrimary;
    public int DotMode;
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public GhostActionButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        Height = 26;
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
    public void FitWidth() {
        if (string.IsNullOrEmpty(Text) && !string.IsNullOrEmpty(IconData)) {
            Width = 26; return;
        }
        int pad = IsPrimary ? 24 : 20;
        int w = pad;
        if (!string.IsNullOrEmpty(IconData)) w += (int)Math.Ceiling(IconSize) + 6;
        if (DotMode > 0) w += 16;
        if (!string.IsNullOrEmpty(Text)) w += Skin.MeasureWidth(Text, Font);
        Width = Math.Max(32, w);
    }
    protected override void OnTextChanged(EventArgs e) { base.OnTextChanged(e); if (Font != null) FitWidth(); Invalidate(); }
    protected override void OnEnabledChanged(EventArgs e) { base.OnEnabledChanged(e); Cursor = Enabled ? Cursors.Hand : Cursors.Default; if (!Enabled) { hover = false; down = false; hoverT = 0f; pressT = 0f; } Invalidate(); }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; down = false; Kick(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left && Enabled) { down = true; Kick(); } base.OnMouseDown(e); }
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
        Color bg = Parent != null ? Parent.BackColor : Color.FromArgb(9, 9, 9);
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        float inset = pressT * 0.6f;
        Color fg;
        Color btnBg = bg;
        if (IsPrimary) {
            Color fill = Enabled ? Lerp(Lerp(Color.FromArgb(212, 216, 224), Color.FromArgb(196, 201, 211), hoverT), Color.FromArgb(180, 185, 195), pressT) : Color.FromArgb(60, 60, 60);
            btnBg = fill;
            fg = Enabled ? Color.Black : Color.FromArgb(120, 120, 120);
            FillRound(g, fill, inset, inset, Width - 1 - inset * 2, Height - 1 - inset * 2, 6f);
        } else {
            if (Enabled && hoverT > 0.01f) {
                Color hovFill = IsDanger ? Color.FromArgb(36, 21, 23) : Color.FromArgb(21, 22, 26);
                Color prsFill = IsDanger ? Color.FromArgb(48, 26, 29) : Color.FromArgb(35, 37, 43);
                btnBg = Lerp(bg, Lerp(hovFill, prsFill, pressT), hoverT);
                FillRound(g, btnBg, inset, inset, Width - 1 - inset * 2, Height - 1 - inset * 2, 6f);
            }
            if (!Enabled) fg = Color.FromArgb(60, 64, 72);
            else if (IsDanger) fg = Lerp(Color.FromArgb(143, 149, 160), Color.FromArgb(224, 128, 138), hoverT);
            else if (DotMode == 1) fg = Color.FromArgb(200, 204, 212);
            else if (DotMode == 2) fg = Lerp(Color.FromArgb(143, 149, 160), Color.FromArgb(200, 204, 212), hoverT);
            else fg = Lerp(Color.FromArgb(143, 149, 160), Color.FromArgb(200, 204, 212), hoverT);
        }
        if (string.IsNullOrEmpty(Text) && !string.IsNullOrEmpty(IconData)) {
            Skin.Icon(g, IconData, IconFilled, fg, (Width - IconSize) / 2f, (Height - IconSize) / 2f, IconSize, IconStroke);
            if (DotMode == 1) {
                float ds = 5.5f, dx = Width - 8f, dy = Height - 8f;
                using (SolidBrush ring = new SolidBrush(btnBg)) g.FillEllipse(ring, dx - 1.5f, dy - 1.5f, ds + 3f, ds + 3f);
                using (SolidBrush db = new SolidBrush(Color.FromArgb(16, 185, 129))) g.FillEllipse(db, dx, dy, ds, ds);
            }
            return;
        }
        int cx = IsPrimary ? 12 : 10;
        if (DotMode > 0) {
            float dy = (Height - 8f) / 2f;
            if (DotMode == 1) using (SolidBrush db = new SolidBrush(Color.FromArgb(16, 185, 129))) g.FillEllipse(db, cx, dy, 8f, 8f);
            else using (Pen dp = new Pen(Color.FromArgb(102, 102, 102), 1.4f)) g.DrawEllipse(dp, cx, dy, 8f, 8f);
            cx += 16;
        }
        if (!IconOnRight && !string.IsNullOrEmpty(IconData)) {
            Skin.Icon(g, IconData, IconFilled, fg, cx, (Height - IconSize) / 2f, IconSize, IconStroke);
            cx += (int)Math.Ceiling(IconSize) + 6;
        }
        if (!string.IsNullOrEmpty(Text)) {
            int tw = Skin.MeasureWidth(g, Text, Font);
            Rectangle tr = new Rectangle(cx, 0, Math.Max(10, tw + 2), Height);
            Skin.DrawText(g, Text, Font, tr, fg, btnBg, ContentAlignment.MiddleLeft, false);
            cx += tw + 6;
        }
        if (IconOnRight && !string.IsNullOrEmpty(IconData)) {
            Skin.Icon(g, IconData, IconFilled, fg, cx, (Height - IconSize) / 2f, IconSize, IconStroke);
        }
    }
}

public class StateToggleButton : Button {
    public bool IsOn;
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public StateToggleButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        Size = new Size(40, 26);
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
        Color bg = Parent != null ? Parent.BackColor : Color.Black;
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color btnBg = bg;
        if (Enabled && hoverT > 0.01f) {
            Color fill = Lerp(bg, Lerp(Color.FromArgb(24, 24, 24), Color.FromArgb(34, 34, 34), pressT), hoverT);
            btnBg = fill;
            FillRound(g, fill, 0, 0, Width - 1, Height - 1, 6f);
        }
        Color fg = !Enabled ? Color.FromArgb(72, 76, 84) : Lerp(IsOn ? Color.FromArgb(200, 204, 212) : Color.FromArgb(115, 120, 130), Color.FromArgb(212, 216, 224), hoverT);
        Skin.DrawText(g, IsOn ? "On" : "Off", Font, new Rectangle(8, 0, Width - 10, Height), fg, btnBg, ContentAlignment.MiddleLeft, false);
    }
}

public class SubTabButton : Button {
    public bool IsActive;
    public bool ShowDot;
    public bool DotOn;
    float hoverT, activeT, dotT;
    bool hover;
    readonly Func<bool> step;
    public SubTabButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        Height = 38;
        step = Animate;
    }
    public void RefreshState() { Kick(); }
    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        activeT = IsActive ? 1f : 0f;
        dotT = DotOn ? 1f : 0f;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tHov = hover ? 1f : 0f;
        float tAct = IsActive ? 1f : 0f;
        float tDot = DotOn ? 1f : 0f;
        hoverT  += (tHov - hoverT)  * 0.34f;
        activeT += (tAct - activeT) * 0.40f;
        dotT    += (tDot - dotT)    * 0.32f;
        bool done = Math.Abs(tHov - hoverT) < 0.008f && Math.Abs(tAct - activeT) < 0.008f && Math.Abs(tDot - dotT) < 0.008f;
        if (done) { hoverT = tHov; activeT = tAct; dotT = tDot; }
        Invalidate();
        return !done;
    }
    void Kick() { if (IsHandleCreated) UiAnimator.Add(step); else { activeT = IsActive ? 1f : 0f; dotT = DotOn ? 1f : 0f; Invalidate(); } }
    public void FitWidth() {
        int tw = Skin.MeasureWidth(Text ?? "", Font);
        Width = tw + (ShowDot ? 14 : 2);
    }
    protected override void OnMouseEnter(EventArgs e) { hover = true; Kick(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Kick(); base.OnMouseLeave(e); }
    static Color Lerp(Color a, Color b, float t) {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = Parent != null ? Parent.BackColor : Color.Black;
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        int tx = 0;
        if (ShowDot) {
            Color dc = Lerp(Color.FromArgb(68, 68, 68), Color.FromArgb(16, 185, 129), dotT);
            using (SolidBrush db = new SolidBrush(dc)) g.FillEllipse(db, 0, (Height - 6f) / 2f, 6f, 6f);
            tx = 14;
        }
        Color idleFg = Lerp(Color.FromArgb(132, 138, 148), Color.FromArgb(200, 204, 212), hoverT);
        Color fg = Lerp(idleFg, Color.FromArgb(212, 216, 224), activeT);
        Skin.DrawText(g, Text ?? "", Font, new Rectangle(tx, 0, Math.Max(10, Width - tx + 2), Height - 2), fg, bg, ContentAlignment.MiddleLeft, false);
        if (activeT > 0.04f) {
            using (SolidBrush bar = new SolidBrush(Color.FromArgb((int)(255 * activeT), 212, 216, 224)))
                g.FillRectangle(bar, 0, Height - 2, Width, 2);
        }
    }
}

public class MultiLockFooterButton : Button {
    public bool LockOn;
    public bool Collapsed;
    public float CollapseT;
    public Font StatusFont;
    float hoverT, pressT;
    bool hover, down;
    readonly Func<bool> step;
    public MultiLockFooterButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        step = Animate;
    }
    bool Animate() {
        if (IsDisposed) return false;
        float tHov = hover ? 1f : 0f;
        float tPrs = down ? 1f : 0f;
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
        Color bg = Parent != null ? Parent.BackColor : Color.FromArgb(12, 12, 12);
        g.Clear(bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Color btnBg = bg;
        if (hoverT > 0.01f) {
            Color fill = Lerp(bg, Lerp(Color.FromArgb(24, 24, 24), Color.FromArgb(34, 34, 34), pressT), hoverT);
            btnBg = fill;
            FillRound(g, fill, 0, 0, Width - 1, Height - 1, 6f);
        }
        float ct = Math.Max(0f, Math.Min(1f, CollapseT));
        float d = 8f + 2f * ct;
        // Expanded x=10, collapsed (w=32) centered x=11: keeps dot rock-solid instead of colliding with "Multi-instance" mid-slide.
        float dx = 10f + 1f * ct;
        float dy = (Height - d) / 2f;
        if (LockOn) using (SolidBrush br = new SolidBrush(Color.FromArgb(16, 185, 129))) g.FillEllipse(br, dx, dy, d, d);
        else using (Pen pen = new Pen(Color.FromArgb(102, 102, 102), 1.0f + 0.5f * ct)) g.DrawEllipse(pen, dx, dy, d, d);
        float textA = Math.Max(0f, Math.Min(1f, 1f - ct * 2.2f));
        if (textA > 0.02f && Width > 64) {
            Color nameCol = LockOn ? Color.FromArgb(200, 204, 212) : Lerp(Color.FromArgb(143, 149, 160), Color.FromArgb(200, 204, 212), hoverT);
            Skin.DrawTextAlpha(g, "Multi-instance", Font, new Rectangle(26, 0, Math.Max(10, Width - 78), Height), nameCol, btnBg, textA, ContentAlignment.MiddleLeft, false);
            Font sf = StatusFont != null ? StatusFont : Font;
            Skin.DrawTextAlpha(g, LockOn ? "Active" : "Off", sf, new Rectangle(Width - 56, 0, 46, Height), Color.FromArgb(132, 138, 148), btnBg, textA, ContentAlignment.MiddleRight, false);
        }
    }
}

public class TilePreviewPanel : Panel {
    public string[] AccountNames;
    public string[] WindowSpecs;
    public Font NameFont;
    public Font SubFont;
    public TilePreviewPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        AccountNames = new string[0];
        WindowSpecs = new string[0];
    }
    static GraphicsPath MakeRound(float x, float y, float w, float h, float r) {
        var p = new GraphicsPath();
        float d = r * 2f;
        p.AddArc(x, y, d, d, 180, 90); p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90); p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : Color.Black);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        int n = AccountNames != null ? AccountNames.Length : 0;
        int mw = Math.Min(500, Math.Max(180, Width - 2));
        int mh = Math.Min(Height - 4, (int)(mw * 7f / 16f));
        if (mh < 90) mh = Math.Max(50, Height - 4);
        mw = Math.Min(Width - 2, (int)(mh * 16f / 7f));
        using (var op = MakeRound(0.5f, 2.5f, mw - 1f, mh - 1f, 6f)) {
            using (var br = new SolidBrush(Color.FromArgb(5, 5, 5))) g.FillPath(br, op);
            using (var pen = new Pen(Color.FromArgb(34, 34, 34), 1f)) g.DrawPath(pen, op);
        }
        int pad = 8;
        int ix = pad, iy = 2 + pad, iw = mw - pad * 2, ih = mh - pad * 2;
        Font nf = NameFont != null ? NameFont : Font;
        Font sf = SubFont != null ? SubFont : Font;
        if (n <= 0) {
            using (var dp = MakeRound(ix + 0.5f, iy + 0.5f, iw - 1f, ih - 1f, 4f))
            using (var dpen = new Pen(Color.FromArgb(34, 34, 34), 1f)) {
                dpen.DashStyle = DashStyle.Dash;
                dpen.DashPattern = new float[] { 4f, 3f };
                g.DrawPath(dpen, dp);
            }
            Skin.DrawText(g, "Launch clients to preview tile layout", sf, new Rectangle(ix, iy, iw, ih), Color.FromArgb(95, 95, 95), BackColor, ContentAlignment.MiddleCenter, false);
            return;
        }
        int cols = (int)Math.Ceiling(Math.Sqrt(n));   // same grid as Invoke-Tile
        int rows = Math.Max(1, (int)Math.Ceiling((double)n / cols));
        float gap = 6f;
        float cw = (iw - gap * (cols - 1)) / cols;
        float ch = (ih - gap * (rows - 1)) / rows;
        for (int i = 0; i < n; i++) {
            int c = i % cols;
            int r = i / cols;
            float tx = ix + c * (cw + gap);
            float ty = iy + r * (ch + gap);
            Color tileBg = Color.FromArgb(17, 17, 17);
            using (var cp = MakeRound(tx, ty, cw, ch, 4f)) {
                using (var br = new SolidBrush(tileBg)) g.FillPath(br, cp);
                using (var pen = new Pen(Color.FromArgb(48, 48, 48), 1f)) g.DrawPath(pen, cp);
            }
            string spec = (WindowSpecs != null && i < WindowSpecs.Length) ? WindowSpecs[i] : "";
            int cy = (int)ty + (int)(ch / 2f);
            Skin.DrawText(g, AccountNames[i] ?? "", nf, new Rectangle((int)tx + 6, cy - 18, Math.Max(8, (int)cw - 12), 18), Color.FromArgb(200, 204, 212), tileBg, ContentAlignment.MiddleCenter, true);
            if (!string.IsNullOrEmpty(spec)) {
                Skin.DrawText(g, spec, sf, new Rectangle((int)tx + 6, cy, Math.Max(8, (int)cw - 12), 18), Color.FromArgb(132, 138, 148), tileBg, ContentAlignment.MiddleCenter, true);
            }
        }
    }
}

public class NoHScrollListView : ListView {
    [DllImport("user32.dll")] static extern bool ShowScrollBar(IntPtr hWnd, int wBar, bool bShow);
    public NoHScrollListView() {
        DoubleBuffered = true;
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0083) { // WM_NCCALCSIZE -> suppress horizontal scrollbar before Win32 layout
            ShowScrollBar(Handle, 0, false); // SB_HORZ = 0
        } else if (m.Msg == 0x0114) { // WM_HSCROLL -> block horizontal scrolling
            return;
        }
        base.WndProc(ref m);
    }
}

public class VerticalScrollPanel : Panel {
    [DllImport("user32.dll")] static extern bool ShowScrollBar(IntPtr hWnd, int wBar, bool bShow);
    public VerticalScrollPanel() {
        AutoScroll = true;
        HorizontalScroll.Enabled = false;
        HorizontalScroll.Visible = false;
        HorizontalScroll.Maximum = 0;
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0083 || m.Msg == 0x0114) {
            ShowScrollBar(Handle, 0, false);
            if (m.Msg == 0x0114) return;
        }
        base.WndProc(ref m);
    }
    protected override void OnLayout(LayoutEventArgs levent) {
        if (HorizontalScroll.Enabled || HorizontalScroll.Visible || HorizontalScroll.Maximum != 0) {
            HorizontalScroll.Enabled = false;
            HorizontalScroll.Visible = false;
            HorizontalScroll.Maximum = 0;
        }
        base.OnLayout(levent);
        if (IsHandleCreated && !UiAnimator.FastSlide) ShowScrollBar(Handle, 0, false);
    }
}

public class SidebarNavHostPanel : Panel {
    public float CollapseT;
    public int MacroCount = 1;
    public int ActiveMacroCount = 1;
    public Font HeaderFont;
    public Font SubFont;
    public SidebarNavHostPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(BackColor);
        float ct = Math.Max(0f, Math.Min(1f, CollapseT));
        float hdrA = Math.Max(0f, Math.Min(1f, 1f - ct * 2.4f));
        if (hdrA > 0.02f && HeaderFont != null) {
            Color secCol = Color.FromArgb(95, 95, 95);
            Skin.DrawTrackedTextAlpha(g, "LAUNCHER", HeaderFont, 22, 10, 22, secCol, BackColor, hdrA, 0.6f);
            Skin.DrawTrackedTextAlpha(g, "MACROS", HeaderFont, 22, 122, 22, secCol, BackColor, hdrA, 0.6f);
            if (SubFont != null && ClientSize.Width > 90) {
                string actTxt = ActiveMacroCount > 0 ? "1 active" : "0 active";
                Skin.DrawTextAlpha(g, actTxt, SubFont, new Rectangle(ClientSize.Width - 86, 122, 64, 22), Color.FromArgb(79, 79, 79), BackColor, hdrA, ContentAlignment.MiddleRight, false);
            }
            int sysY = 144 + MacroCount * 36 + 14;
            Skin.DrawTrackedTextAlpha(g, "SYSTEM", HeaderFont, 22, sysY, 22, secCol, BackColor, hdrA, 0.6f);
        }
        float divA = Math.Max(0f, Math.Min(1f, (ct - 0.50f) * 2.0f));
        if (divA > 0.02f) {
            using (Pen pen = new Pen(Color.FromArgb((int)Math.Round(255 * divA), 24, 24, 24), 1f)) {
                g.DrawLine(pen, 10, 44, Math.Max(18, ClientSize.Width - 10), 44);
            }
        }
    }
}

public class SidebarAnimator {
    readonly Panel sidebar;
    readonly SidebarNavHostPanel navHost;
    readonly Panel footer;
    readonly Control btnCollapse;
    readonly SidebarNavButton[] launcherBtns;
    readonly SidebarNavButton[] macroBtns;
    readonly SidebarNavButton[] systemBtns;
    readonly MultiLockFooterButton tglLock;
    readonly System.Diagnostics.Stopwatch sw = new System.Diagnostics.Stopwatch();
    readonly Func<bool> step;
    float curT, startT, targetT;
    double activeDurationMs = 250.0;
    bool running;
    int lastW = -1;
    float lastCt = -1f;

    public SidebarAnimator(Panel sidebar, SidebarNavHostPanel navHost, Panel footer, Control btnCollapse,
        SidebarNavButton[] launcherBtns, SidebarNavButton[] macroBtns, SidebarNavButton[] systemBtns,
        MultiLockFooterButton tglLock) {
        this.sidebar = sidebar;
        this.navHost = navHost;
        this.footer = footer;
        this.btnCollapse = btnCollapse;
        this.launcherBtns = launcherBtns ?? new SidebarNavButton[0];
        this.macroBtns = macroBtns ?? new SidebarNavButton[0];
        this.systemBtns = systemBtns ?? new SidebarNavButton[0];
        this.tglLock = tglLock;
        this.step = Step;
    }

    static void SetBoundsIfChanged(Control ctrl, int x, int y, int w, int h) {
        if (ctrl == null) return;
        if (ctrl.Left != x || ctrl.Top != y || ctrl.Width != w || ctrl.Height != h) {
            ctrl.SetBounds(x, y, w, h);
        }
    }

    public void AnimateTo(bool collapsed) {
        float newTarget = collapsed ? 1f : 0f;
        startT = curT;
        targetT = newTarget;
        float dist = Math.Abs(targetT - startT);
        if (dist < 0.005f) {
            curT = targetT;
            running = false;
            ApplyState(true);
            return;
        }
        activeDurationMs = Math.Max(110.0, 260.0 * dist);
        running = true;
        sw.Restart();
        UiAnimator.FastSlide = true;
        UiAnimator.AddVSync(step);
    }

    public void ApplyInstant(bool collapsed) {
        curT = targetT = collapsed ? 1f : 0f;
        running = false;
        ApplyState(true);
    }

    bool Step() {
        if (sidebar == null || sidebar.IsDisposed || !sidebar.IsHandleCreated || navHost == null || navHost.IsDisposed) {
            running = false;
            return false;
        }
        double u = Math.Min(1.0, sw.Elapsed.TotalMilliseconds / activeDurationMs);
        float eased = (float)(1.0 - Math.Pow(1.0 - u, 3.5)); // silky ease-out curve with smooth deceleration to rest
        curT = startT + (targetT - startT) * eased;
        bool finishing = (u >= 1.0);
        if (finishing) {
            curT = targetT;
            running = false;
            UiAnimator.FastSlide = false;
        }
        bool dirty = ApplyState(!running);
        if (finishing) {
            UiAnimator.FireFastSlideEnded();
        }
        if (dirty) {
            Control host = sidebar.Parent != null ? sidebar.Parent : (Control)sidebar;
            UiAnimator.FlushPaint(host.Handle);
        }
        return running;
    }

    public void ApplyState() {
        ApplyState(true);
    }

    public bool ApplyState(bool force) {
        if (sidebar == null || sidebar.IsDisposed || navHost == null || navHost.IsDisposed) return false;
        float ct = curT;
        bool halfCollapsed = ct >= 0.5f;
        int newW = (int)Math.Round(228.0 + (58.0 - 228.0) * ct);
        if (!force && newW == lastW && Math.Abs(ct - lastCt) < 0.0005f) return false;

        navHost.CollapseT = ct;
        if (tglLock != null) { tglLock.CollapseT = ct; tglLock.Collapsed = halfCollapsed; }
        for (int i = 0; i < launcherBtns.Length; i++) { launcherBtns[i].CollapseT = ct; launcherBtns[i].Collapsed = halfCollapsed; }
        for (int i = 0; i < macroBtns.Length; i++)    { macroBtns[i].CollapseT = ct;    macroBtns[i].Collapsed = halfCollapsed; }
        for (int i = 0; i < systemBtns.Length; i++)   { systemBtns[i].CollapseT = ct;   systemBtns[i].Collapsed = halfCollapsed; }

        navHost.SuspendLayout();
        if (footer != null) footer.SuspendLayout();

        if (sidebar.Width != newW) sidebar.Width = newW;

        int w = navHost.ClientSize.Width;
        int btnW = Math.Max(34, w - 20);
        int cbSz = (int)Math.Round(24.0 + 2.0 * ct);
        int cbX = (int)Math.Round((w - 36.0) + (((w - cbSz) / 2.0) - (w - 36.0)) * ct);
        SetBoundsIfChanged(btnCollapse, cbX, 10, cbSz, cbSz);

        double yL = 36.0 + (55.0 - 36.0) * ct;
        for (int i = 0; i < launcherBtns.Length; i++) {
            SetBoundsIfChanged(launcherBtns[i], 10, (int)Math.Round(yL + i * 36.0), btnW, 32);
        }
        double yM = 144.0 + (139.0 - 144.0) * ct;
        for (int i = 0; i < macroBtns.Length; i++) {
            SetBoundsIfChanged(macroBtns[i], 10, (int)Math.Round(yM + i * 36.0), btnW, 32);
        }
        int mc = macroBtns.Length;
        double ySExp = 144.0 + mc * 36.0 + 36.0;
        double ySCol = 139.0 + mc * 36.0 + 12.0;
        double yS = ySExp + (ySCol - ySExp) * ct;
        for (int i = 0; i < systemBtns.Length; i++) {
            SetBoundsIfChanged(systemBtns[i], 10, (int)Math.Round(yS + i * 36.0), btnW, 32);
        }

        if (footer != null && tglLock != null) {
            int fw = footer.ClientSize.Width;
            int lx = (int)Math.Round(10.0 + (((fw - 32.0) / 2.0) - 10.0) * ct);
            int ly = (int)Math.Round(12.0 + (10.0 - 12.0) * ct);
            int lw = (int)Math.Round(Math.Max(40, fw - 20) + (32.0 - Math.Max(40, fw - 20)) * ct);
            int lh = (int)Math.Round(28.0 + (32.0 - 28.0) * ct);
            SetBoundsIfChanged(tglLock, lx, ly, Math.Max(32, lw), lh);
        }

        navHost.ResumeLayout(false);
        if (footer != null) footer.ResumeLayout(false);

        navHost.Invalidate();
        if (tglLock != null) tglLock.Invalidate();
        for (int i = 0; i < launcherBtns.Length; i++) launcherBtns[i].Invalidate();
        for (int i = 0; i < macroBtns.Length; i++)    macroBtns[i].Invalidate();
        for (int i = 0; i < systemBtns.Length; i++)   systemBtns[i].Invalidate();

        lastW = newW;
        lastCt = ct;
        return true;
    }
}

public class BorderPanel : Panel {
    public Color TopLine = Color.Empty;
    public Color BottomLine = Color.Empty;
    public Color RightLine = Color.Empty;
    public int TopInset;
    public Color DotColor = Color.Empty;
    public int DotY = 19;
    public string TrackedTitle;
    public Font TitleFont;
    public Color TitleColor = Color.Empty;
    public float TitleTracking = 0.4f;
    public int TitleHeight = 22;
    public Control[] RightPinControls;
    public int RightPinY = 8;

    public BorderPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
    }
    protected override void OnLayout(LayoutEventArgs levent) {
        base.OnLayout(levent);
        if (RightPinControls != null) {
            int cw = ClientSize.Width;
            for (int i = 0; i < RightPinControls.Length; i++) {
                Control ctrl = RightPinControls[i];
                if (ctrl == null || ctrl.IsDisposed) continue;
                int rx = cw - ctrl.Width;
                if (ctrl.Left != rx || ctrl.Top != RightPinY) {
                    ctrl.Location = new Point(rx, RightPinY);
                }
            }
        }
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(BackColor);
        if (!string.IsNullOrEmpty(TrackedTitle) && TitleFont != null && TitleColor.A > 0) {
            Skin.DrawTrackedText(g, TrackedTitle, TitleFont, 0, 0, TitleHeight, TitleColor, BackColor, TitleTracking);
        }
        if (DotColor.A > 0) {
            SmoothingMode prev = g.SmoothingMode;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using (SolidBrush br = new SolidBrush(DotColor)) {
                g.FillEllipse(br, 0, DotY, 8, 8);
            }
            g.SmoothingMode = prev;
        }
        if (TopLine.A > 0) {
            using (Pen pen = new Pen(TopLine)) g.DrawLine(pen, TopInset, 0, Width - TopInset, 0);
        }
        if (BottomLine.A > 0) {
            using (Pen pen = new Pen(BottomLine)) g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
        }
        if (RightLine.A > 0) {
            using (Pen pen = new Pen(RightLine)) g.DrawLine(pen, Width - 1, 0, Width - 1, Height);
        }
    }
}

public class TilePreviewHeaderPanel : Panel {
    public Font TitleFont;
    public Font SubFont;
    public string ScreenText = "";
    public TilePreviewHeaderPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(BackColor);
        Font tf = TitleFont != null ? TitleFont : Font;
        Font sf = SubFont != null ? SubFont : Font;
        int endX = Skin.DrawTrackedText(g, "SCREEN TILE PREVIEW", tf, 0, 0, Height, Color.FromArgb(132, 138, 148), BackColor, 0.4f);
        string dotTxt = "\u00B7 " + (ScreenText ?? "");
        Skin.DrawText(g, dotTxt, sf, new Rectangle(endX + 4, 0, Math.Max(10, Width - endX - 4), Height), Color.FromArgb(115, 120, 130), BackColor, ContentAlignment.MiddleLeft, true);
    }
}

public class ClientsEmptyPanel : Panel {
    public Font RegFont;
    public Font SemiFont;
    public ClientsEmptyPanel() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(BackColor);
        Font rf = RegFont != null ? RegFont : Font;
        Font sf = SemiFont != null ? SemiFont : Font;
        string p1 = "No active Roblox clients. Launch an account or click ";
        string p2 = "Launch all";
        string p3 = ".";
        int w1 = Skin.MeasureWidth(g, p1, rf);
        int w2 = Skin.MeasureWidth(g, p2, sf);
        int w3 = Skin.MeasureWidth(g, p3, rf);
        int x = (Width - (w1 + w2 + w3)) / 2;
        int y = 42;
        Skin.DrawText(g, p1, rf, new Rectangle(x, y, w1 + 4, 22), Color.FromArgb(115, 120, 130), BackColor, ContentAlignment.MiddleLeft, false); x += w1;
        Skin.DrawText(g, p2, sf, new Rectangle(x, y, w2 + 4, 22), Color.FromArgb(200, 204, 212), BackColor, ContentAlignment.MiddleLeft, false); x += w2;
        Skin.DrawText(g, p3, rf, new Rectangle(x, y, w3 + 4, 22), Color.FromArgb(115, 120, 130), BackColor, ContentAlignment.MiddleLeft, false);
    }
}

public class MacroRowEntry {
    public Control Row;
    public Control LblName;
    public Control Col2;
    public Control Col3;
    public Control TimerLabel;
    public Control EditBtn;
}

public class MacroTableLayout {
    public Control HeaderPanel;
    public Control RowsHost;
    public Control[] HeaderLabels;
    public MacroRowEntry[] Rows;
    public bool IsBossRush;
    public bool TextCol3;   // the third column is a label that fills it, not a button
    bool bound;

    public void Bind() {
        if (bound || RowsHost == null) return;
        bound = true;
        RowsHost.Resize += delegate { Apply(); };
        RowsHost.VisibleChanged += delegate { if (RowsHost.Visible) Apply(); };
        UiAnimator.FastSlideEnded += delegate { if (RowsHost.Visible) Apply(); };
    }

    static void SetBoundsIfChanged(Control ctrl, int x, int y, int w, int h) {
        if (ctrl == null || ctrl.IsDisposed) return;
        if (ctrl.Left != x || ctrl.Top != y || ctrl.Width != w || ctrl.Height != h) {
            ctrl.SetBounds(x, y, w, h);
        }
    }

    static void SetLocIfChanged(Control ctrl, int x, int y) {
        if (ctrl == null || ctrl.IsDisposed) return;
        if (ctrl.Left != x || ctrl.Top != y) {
            ctrl.Location = new Point(x, y);
        }
    }

    public void Apply() {
        if (HeaderPanel == null || HeaderPanel.IsDisposed || RowsHost == null || RowsHost.IsDisposed || !RowsHost.Visible) return;
        int w = Math.Max(200, RowsHost.ClientSize.Width);
        int c1 = 0;
        int w1 = (int)Math.Floor(w * 0.25);
        int c2 = w1;
        int w2 = (int)Math.Floor(w * (IsBossRush ? 0.14 : 0.26));
        int c3 = c2 + w2;
        int w3 = (int)Math.Floor(w * (IsBossRush ? 0.45 : 0.34));
        int c4 = c3 + w3;
        int w4 = Math.Max(40, w - c4);

        if (HeaderLabels != null && HeaderLabels.Length == 4) {
            SetBoundsIfChanged(HeaderLabels[0], c1, 0, w1, 32);
            SetBoundsIfChanged(HeaderLabels[1], c2, 0, w2, 32);
            SetBoundsIfChanged(HeaderLabels[2], c3, 0, w3, 32);
            SetBoundsIfChanged(HeaderLabels[3], c4, 0, w4, 32);
        }
        if (Rows != null && Rows.Length > 0) {
            RowsHost.SuspendLayout();
            for (int i = 0; i < Rows.Length; i++) {
                MacroRowEntry rc = Rows[i];
                if (rc == null || rc.Row == null || rc.Row.IsDisposed) continue;
                rc.Row.SuspendLayout();
                bool rowChanged = (rc.Row.Width != w);
                SetBoundsIfChanged(rc.Row, 0, rc.Row.Top, w, 39);
                int nameW = Math.Max(10, w1 - 8);
                bool nameBoundsChanged = (rc.LblName != null && !rc.LblName.IsDisposed && (rc.LblName.Left != c1 || rc.LblName.Top != 0 || rc.LblName.Width != nameW || rc.LblName.Height != 38));
                SetBoundsIfChanged(rc.LblName, c1, 0, nameW, 38);
                if (!nameBoundsChanged && rowChanged && rc.LblName != null && !rc.LblName.IsDisposed) {
                    rc.LblName.Invalidate();
                }
                SetLocIfChanged(rc.Col2, c2 - 8, 6);
                if (TextCol3) SetBoundsIfChanged(rc.Col3, c3, 0, Math.Max(10, w3 - 8), 38);
                else SetLocIfChanged(rc.Col3, c3 - 8, 6);
                if (rc.EditBtn != null && !rc.EditBtn.IsDisposed) {
                    SetBoundsIfChanged(rc.EditBtn, c4 + w4 - 26, 6, 26, 26);
                    SetBoundsIfChanged(rc.TimerLabel, c4, 0, Math.Max(10, w4 - 32), 38);
                } else {
                    SetBoundsIfChanged(rc.TimerLabel, c4, 0, w4, 38);
                }
                rc.Row.ResumeLayout(false);
            }
            RowsHost.ResumeLayout(false);
        }
    }
}

public class SettingRowEntry {
    public Control Row;
    public Control Label;
    public Control Toggle;
    public bool FixedLabel;
}

public class SettingsHostPanel : Panel {
    public readonly List<Control> Sections = new List<Control>();
    public readonly List<SettingRowEntry> Rows = new List<SettingRowEntry>();
    bool applying;

    public SettingsHostPanel() {
        UiAnimator.FastSlideEnded += delegate { if (!IsDisposed && Visible) ApplyLayout(); };
        VisibleChanged += delegate { if (!IsDisposed && Visible) ApplyLayout(); };
    }

    protected override void OnLayout(LayoutEventArgs levent) {
        base.OnLayout(levent);
        ApplyLayout();
    }

    public void ApplyLayout() {
        if (applying || IsDisposed || !Visible) return;
        applying = true;
        SuspendLayout();
        try {
            int w = Math.Max(200, ClientSize.Width);
            for (int i = 0; i < Sections.Count; i++) {
                Control sec = Sections[i];
                if (sec != null && !sec.IsDisposed && sec.Width != w) {
                    sec.Width = w;
                    sec.Invalidate();
                }
            }
            for (int i = 0; i < Rows.Count; i++) {
                SettingRowEntry sr = Rows[i];
                if (sr == null || sr.Row == null || sr.Row.IsDisposed) continue;
                if (sr.Row.Width != w) {
                    sr.Row.Width = w;
                    sr.Row.Invalidate();
                }
                if (!sr.FixedLabel && sr.Label != null && !sr.Label.IsDisposed) {
                    int lw = Math.Max(180, w - 60);
                    if (sr.Label.Width != lw) sr.Label.Width = lw;
                }
                if (sr.Toggle != null && !sr.Toggle.IsDisposed) {
                    int tx = Math.Max(340, w - 42);
                    if (sr.Toggle.Left != tx) sr.Toggle.Left = tx;
                }
            }
        } finally {
            ResumeLayout(false);
            applying = false;
        }
    }
}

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
    readonly int pad = 4;
    readonly int rowH = 28;
    readonly int gap = 1;
    bool picked;
    bool closedFired;
    bool closing;
    bool dwmBorder;
    float animT;
    int startY, targetY;
    readonly System.Windows.Forms.Timer anim = new System.Windows.Forms.Timer();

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
        this.fontTag = new Font("Segoe UI", 11.5f, FontStyle.Regular, GraphicsUnit.Pixel);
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
        BackColor = Color.FromArgb(17, 17, 17);

        int contentH = pad * 2 + items.Length * rowH + Math.Max(0, items.Length - 1) * gap;
        int h = Math.Min(240, Math.Max(pad * 2 + rowH, contentH));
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
            int border = 0x002a2a2a; // DWMWA_BORDER_COLOR (#2a2a2a in 0x00BBGGRR)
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
        g.Clear(Color.FromArgb(17, 17, 17));

        bool hasScroll = MaxScroll > 0;
        int rightReserve = hasScroll ? 10 : 0;
        int rx = pad;
        int rw = ClientSize.Width - pad * 2 - rightReserve;

        g.SetClip(new Rectangle(1, pad, ClientSize.Width - 2, ClientSize.Height - pad * 2));
        if (hoverAlpha > 0.02f && hoverYInit) {
            int hy = (int)Math.Round(hoverY - scrollY);
            int a = (int)Math.Round(255 * hoverAlpha);
            using (var p = RoundRect(rx, hy, rw, rowH, 4))
            using (var br = new SolidBrush(Color.FromArgb(a, 30, 30, 30))) g.FillPath(br, p);
        }
        for (int i = 0; i < items.Length; i++) {
            int y = (int)Math.Round(pad + i * (rowH + gap) - scrollY);
            if (y + rowH < 0 || y > ClientSize.Height) continue;

            bool isSel = (i == selectedIndex);
            bool isHov = (i == hoverIndex);

            if (isSel) {
                using (var p = RoundRect(rx, y, rw, rowH, 4))
                using (var br = new SolidBrush(Color.FromArgb(26, 26, 26))) g.FillPath(br, p);
            }

            int rightEnd = rx + rw - 10;
            if (isSel) {
                float cx = rightEnd - 12f;
                float cy = y + (rowH - 12f) / 2f;
                using (Pen cp = new Pen(Color.White, 1.7f)) {
                    cp.StartCap = LineCap.Round; cp.EndCap = LineCap.Round; cp.LineJoin = LineJoin.Round;
                    g.DrawLines(cp, new PointF[] {
                        new PointF(cx + 1.5f, cy + 6.5f),
                        new PointF(cx + 4.8f, cy + 9.8f),
                        new PointF(cx + 10.5f, cy + 3.0f)
                    });
                }
                rightEnd -= 20;
            }
            if (tags[i] != null) {
                int twTag = Skin.MeasureWidth(g, tags[i], fontTag);
                int bw = twTag + 12;
                int bh = 18;
                int bx = rightEnd - bw;
                int by = y + (rowH - bh) / 2;
                Color badgeBg = isSel ? Color.FromArgb(46, 46, 46) : (isHov ? Color.FromArgb(36, 36, 36) : Color.FromArgb(24, 24, 24));
                Color badgeFg = isSel ? Color.FromArgb(212, 216, 224) : (isHov ? Color.FromArgb(200, 204, 212) : Color.FromArgb(143, 149, 160));
                using (var bp = RoundRect(bx, by, bw, bh, 4))
                using (var bbr = new SolidBrush(badgeBg)) g.FillPath(bbr, bp);
                Skin.DrawText(g, tags[i], fontTag, new Rectangle(bx, by, bw, bh), badgeFg, badgeBg, ContentAlignment.MiddleCenter, false);
                rightEnd = bx - 8;
            }

            Color fg = isSel ? Color.FromArgb(212, 216, 224) : (isHov ? Color.FromArgb(212, 216, 224) : Color.FromArgb(165, 170, 180));
            Color rowBg = isSel ? Color.FromArgb(26, 26, 26) : (isHov && hoverAlpha >= 0.98f ? Color.FromArgb(30, 30, 30) : (hoverAlpha <= 0.02f ? Color.FromArgb(17, 17, 17) : Color.Transparent));
            Rectangle tr = new Rectangle(rx + 10, y, Math.Max(20, rightEnd - (rx + 10)), rowH);
            Skin.DrawText(g, lefts[i], fontBold, tr, fg, rowBg, ContentAlignment.MiddleLeft, true);
        }
        g.ResetClip();

        if (hasScroll) {
            int trackH = ClientSize.Height - pad * 2;
            int thumbH = Math.Max(24, (int)((long)trackH * ClientSize.Height / ContentHeight));
            int thumbY = pad + (int)((long)(trackH - thumbH) * scrollY / MaxScroll);
            using (var tp = RoundRect(ClientSize.Width - 8, thumbY, 4, thumbH, 2))
            using (var tbr = new SolidBrush(Color.FromArgb(72, 72, 72))) g.FillPath(tbr, tp);
        }

        if (!dwmBorder) {
            using (var pen = new Pen(Color.FromArgb(42, 42, 42), 1f))
                g.DrawRectangle(pen, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
        }
    }

    protected override void Dispose(bool disposing) {
        if (disposing) { anim.Dispose(); fontTag.Dispose(); }
        base.Dispose(disposing);
    }

    public static Rectangle GetHostBounds(Control anchor, Rectangle fallbackRect) {
        Rectangle wa = anchor != null ? Screen.FromControl(anchor).WorkingArea : Screen.FromRectangle(fallbackRect).WorkingArea;
        Form root = anchor != null ? anchor.FindForm() : null;
        while (root != null && root.Owner != null) root = root.Owner;
        if (root != null && root.IsHandleCreated && root.Visible) {
            Rectangle hostRect = root.RectangleToScreen(root.ClientRectangle);
            Rectangle clip = Rectangle.Intersect(wa, hostRect);
            if (clip.Width >= 160 && clip.Height >= 100) wa = clip;
        }
        return wa;
    }

    public static Rectangle ComputePlacement(Rectangle anchorRect, Size popupSize, Rectangle bounds, int margin, bool preferRightAlign, int minHeight, out bool flipped) {
        int maxW = Math.Max(100, bounds.Width - margin * 2);
        int w = Math.Min(popupSize.Width, maxW);
        int h = popupSize.Height;

        int x = preferRightAlign ? (anchorRect.Right - w) : anchorRect.Left;
        if (!preferRightAlign && x + w > bounds.Right - margin) x = anchorRect.Right - w;
        else if (preferRightAlign && x < bounds.Left + margin) x = anchorRect.Left;
        x = Math.Max(bounds.Left + margin, Math.Min(x, bounds.Right - w - margin));

        int belowY = anchorRect.Bottom + 4;
        int spaceBelow = (bounds.Bottom - margin) - belowY;
        int spaceAbove = (anchorRect.Top - 4) - (bounds.Top + margin);
        int y = belowY;
        flipped = false;
        if (h > spaceBelow) {
            if (spaceAbove >= h || spaceAbove > spaceBelow) {
                flipped = true;
                if (h > spaceAbove) h = Math.Max(minHeight, Math.Min(spaceAbove, bounds.Height - margin * 2));
                y = anchorRect.Top - h - 4;
            } else if (h > spaceBelow) {
                h = Math.Max(minHeight, Math.Min(spaceBelow, bounds.Height - margin * 2));
            }
        }
        y = Math.Max(bounds.Top + margin, Math.Min(y, bounds.Bottom - h - margin));
        return new Rectangle(x, y, w, h);
    }

    public static void ShowFor(Control anchor, string[] items, int selected, int width, Font reg, Font bold, Action<int> onPick, Action onClose) {
        var pop = new DarkDropdownPopup(items, selected, width, reg, bold, onPick, onClose);
        Rectangle anchorRect = new Rectangle(anchor.PointToScreen(new Point(0, 0)), anchor.Size);
        Rectangle bounds = GetHostBounds(anchor, anchorRect);
        bool flipped;
        Rectangle placed = ComputePlacement(anchorRect, pop.ClientSize, bounds, 12, false, pop.pad * 2 + pop.rowH, out flipped);
        if (placed.Width != pop.ClientSize.Width || placed.Height != pop.ClientSize.Height) {
            pop.ClientSize = new Size(placed.Width, placed.Height);
            pop.EnsureVisible(selected);
            pop.scrollY = pop.targetScrollY;
        }
        pop.targetY = placed.Y;
        pop.startY = pop.targetY + (flipped ? 5 : -5);
        pop.Location = new Point(placed.X, pop.startY);
        pop.Show(anchor.FindForm());
        pop.Activate();
        pop.Kick();
    }
}

public class DarkActionMenuPopup : Form {
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    readonly string[] labels;
    readonly string[] icons;
    readonly bool[] danger;
    readonly Font fontBold;
    readonly Action<int> onPick;
    readonly int pad = 4;
    readonly int rowH = 28;
    readonly int gap = 1;
    int hoverIndex = -1;
    bool picked, closedFired, closing, dwmBorder;
    float animT;
    int startY, targetY;
    readonly System.Windows.Forms.Timer anim = new System.Windows.Forms.Timer();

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

    static void DrawPathIcon(Graphics g, string data, Color color, float x, float y, float size) {
        if (string.IsNullOrEmpty(data)) return;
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
                g.DrawPath(pen, path);
            }
        }
    }

    public DarkActionMenuPopup(string[] labels, string[] icons, bool[] danger, int width, Font bold, Action<int> onPick) {
        this.labels = labels;
        this.icons = icons;
        this.danger = danger;
        this.fontBold = bold;
        this.onPick = onPick;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        DoubleBuffered = true;
        KeyPreview = true;
        BackColor = Color.FromArgb(17, 17, 17);
        int h = pad * 2 + labels.Length * rowH + Math.Max(0, labels.Length - 1) * gap;
        ClientSize = new Size(width, h);
        Opacity = 0;
        anim.Interval = 16;
        anim.Tick += delegate { if (!Animate()) anim.Stop(); };
    }

    bool Animate() {
        if (IsDisposed) return false;
        if (closing) {
            animT = Math.Max(0f, animT - 0.18f);
            float ease = animT * animT;
            Opacity = ease;
            Top = startY + (int)Math.Round((targetY - startY) * ease);
            if (animT <= 0f) { anim.Stop(); if (!IsDisposed) Close(); return false; }
            return true;
        }
        if (animT < 1f) {
            animT = Math.Min(1f, animT + 0.14f);
            float ease = 1f - (1f - animT) * (1f - animT) * (1f - animT);
            Opacity = ease;
            Top = startY + (int)Math.Round((targetY - startY) * ease);
            return animT < 1f;
        }
        return false;
    }

    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        try {
            int round = 2; int r1 = DwmSetWindowAttribute(Handle, 33, ref round, 4);
            int border = 0x002a2a2a; int r2 = DwmSetWindowAttribute(Handle, 34, ref border, 4);
            dwmBorder = (r1 == 0 && r2 == 0);
        } catch { dwmBorder = false; }
    }

    protected override void OnDeactivate(EventArgs e) { base.OnDeactivate(e); FinishClose(); }
    void FinishClose() {
        if (closedFired) return;
        closedFired = true; closing = true;
        if (!IsDisposed && IsHandleCreated) { if (animT <= 0.05f) { Close(); return; } anim.Start(); }
    }
    int IndexAt(int y) {
        int cy = y - pad;
        if (cy < 0) return -1;
        int stride = rowH + gap;
        int idx = cy / stride;
        if (idx < 0 || idx >= labels.Length || cy % stride >= rowH) return -1;
        return idx;
    }
    protected override void OnMouseMove(MouseEventArgs e) {
        int idx = IndexAt(e.Y);
        if (idx != hoverIndex) { hoverIndex = idx; Invalidate(); }
        Cursor = idx >= 0 ? Cursors.Hand : Cursors.Default;
        base.OnMouseMove(e);
    }
    protected override void OnMouseLeave(EventArgs e) { if (hoverIndex != -1) { hoverIndex = -1; Invalidate(); } base.OnMouseLeave(e); }
    protected override void OnMouseClick(MouseEventArgs e) {
        if (e.Button == MouseButtons.Left && !picked) {
            int idx = IndexAt(e.Y);
            if (idx >= 0) {
                picked = true;
                if (onPick != null) onPick(idx);
                FinishClose();
            }
        }
        base.OnMouseClick(e);
    }
    protected override void OnKeyDown(KeyEventArgs e) {
        if (e.KeyCode == Keys.Escape) { FinishClose(); e.Handled = true; }
        base.OnKeyDown(e);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Color.FromArgb(17, 17, 17));
        for (int i = 0; i < labels.Length; i++) {
            int y = pad + i * (rowH + gap);
            bool isHov = (i == hoverIndex);
            bool isDng = (danger != null && i < danger.Length && danger[i]);
            Color rowBg = Color.FromArgb(17, 17, 17);
            if (isHov) {
                Color hc = isDng ? Color.FromArgb(38, 22, 25) : Color.FromArgb(30, 30, 30);
                rowBg = hc;
                using (var hp = RoundRect(pad, y, ClientSize.Width - pad * 2, rowH, 4))
                using (var hbr = new SolidBrush(hc)) g.FillPath(hbr, hp);
            }
            Color fg = isDng ? Color.FromArgb(224, 128, 138) : (isHov ? Color.FromArgb(212, 216, 224) : Color.FromArgb(200, 204, 212));
            int tx = pad + 10;
            if (icons != null && i < icons.Length && !string.IsNullOrEmpty(icons[i])) {
                DrawPathIcon(g, icons[i], fg, tx, y + (rowH - 14f) / 2f, 14f);
                tx += 22;
            }
            Skin.DrawText(g, labels[i], fontBold, new Rectangle(tx, y, Math.Max(10, ClientSize.Width - tx - 8), rowH), fg, rowBg, ContentAlignment.MiddleLeft, false);
        }
        if (!dwmBorder) {
            using (var pen = new Pen(Color.FromArgb(42, 42, 42), 1f))
                g.DrawRectangle(pen, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
        }
    }
    protected override void Dispose(bool disposing) { if (disposing) anim.Dispose(); base.Dispose(disposing); }

    public static void ShowAt(Control owner, Rectangle anchorScreenRect, string[] labels, string[] icons, bool[] danger, int width, Font bold, Action<int> onPick) {
        Rectangle bounds = DarkDropdownPopup.GetHostBounds(owner, anchorScreenRect);
        int clampedW = Math.Min(width, Math.Max(100, bounds.Width - 24));
        var pop = new DarkActionMenuPopup(labels, icons, danger, clampedW, bold, onPick);
        bool flipped;
        Rectangle placed = DarkDropdownPopup.ComputePlacement(anchorScreenRect, pop.ClientSize, bounds, 12, true, pop.Height, out flipped);
        pop.targetY = placed.Y;
        pop.startY = pop.targetY + (flipped ? 5 : -5);
        pop.Location = new Point(placed.X, pop.startY);
        pop.Show(owner != null ? owner.FindForm() : null);
        pop.Activate();
        pop.anim.Start();
    }
}

public static class RaidPalette {
    public static readonly Color Bg       = Color.FromArgb(0, 0, 0);
    public static readonly Color CardBg   = Color.FromArgb(12, 12, 12);
    public static readonly Color RowHover = Color.FromArgb(16, 17, 20);
    public static readonly Color RowSel   = Color.FromArgb(24, 26, 32);
    public static readonly Color Line     = Color.FromArgb(29, 31, 36);
    public static readonly Color RowLine  = Color.FromArgb(24, 26, 30);
    public static readonly Color Strong   = Color.FromArgb(212, 216, 224);
    public static readonly Color Text     = Color.FromArgb(200, 204, 212);
    public static readonly Color Muted    = Color.FromArgb(143, 149, 160);
    public static readonly Color Label    = Color.FromArgb(132, 138, 148);
    public static readonly Color Dim      = Color.FromArgb(115, 120, 130);
    public static readonly Color IconBg   = Color.FromArgb(25, 18, 48);

    static readonly Color[] DivineColors = new Color[] {
        Color.FromArgb(255, 90, 110),
        Color.FromArgb(255, 210, 74),
        Color.FromArgb(95, 240, 138),
        Color.FromArgb(79, 214, 255),
        Color.FromArgb(183, 123, 255),
        Color.FromArgb(255, 150, 220)
    };

    public static Color DivineColorAt(int index, int count) {
        if (count <= 1) return DivineColors[0];
        float t = Math.Max(0f, Math.Min(1f, (float)index / (count - 1)));
        float pos = t * (DivineColors.Length - 1);
        int i0 = Math.Min(DivineColors.Length - 2, (int)pos);
        float f = pos - i0;
        Color a = DivineColors[i0];
        Color b = DivineColors[i0 + 1];
        return Color.FromArgb(
            (int)Math.Round(a.R + (b.R - a.R) * f),
            (int)Math.Round(a.G + (b.G - a.G) * f),
            (int)Math.Round(a.B + (b.B - a.B) * f));
    }

    public static Brush RarityBrush(string rarity, float x, float width) {
        if (string.Equals(rarity, "Divine", StringComparison.OrdinalIgnoreCase)) {
            float w = Math.Max(4f, width);
            var br = new LinearGradientBrush(new PointF(x - 1f, 0f), new PointF(x + w + 1f, 0f), DivineColors[0], DivineColors[DivineColors.Length - 1]);
            var cb = new ColorBlend(DivineColors.Length);
            cb.Colors = DivineColors;
            cb.Positions = new float[] { 0f, 0.2f, 0.4f, 0.6f, 0.8f, 1f };
            br.InterpolationColors = cb;
            return br;
        }
        return new SolidBrush(RarityColor(rarity));
    }

    public static Color RarityColor(string rarity) {
        if (string.IsNullOrEmpty(rarity)) return Label;
        switch (rarity.ToLowerInvariant()) {
            case "divine":    return Color.FromArgb(255, 210, 74);
            case "secret":    return Color.FromArgb(201, 176, 255);
            case "limited":   return Color.FromArgb(60, 235, 200);
            case "mythic":    return Color.FromArgb(255, 70, 110);
            case "legendary": return Color.FromArgb(255, 196, 46);
            case "epic":      return Color.FromArgb(196, 96, 255);
            case "rare":      return Color.FromArgb(74, 160, 255);
            case "uncommon":  return Color.FromArgb(123, 214, 107);
            case "common":    return Color.FromArgb(180, 182, 194);
            default:          return Label;
        }
    }

    public static GraphicsPath RoundPath(float x, float y, float w, float h, float r) {
        var p = new GraphicsPath();
        float d = Math.Min(r * 2f, Math.Min(w, h));
        if (d <= 0.1f) { p.AddRectangle(new RectangleF(x, y, w, h)); return p; }
        p.AddArc(x, y, d, d, 180, 90);
        p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
}

public class RaidChipButton : Button {
    public bool IsSelected;
    bool hover;

    public RaidChipButton() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        AutoSize = false;
        Height = 26;
        Margin = new Padding(0);
    }

    public void FitWidth(int padX = 12) {
        Width = Math.Max(36, Skin.MeasureWidth(Text ?? "", Font) + padX * 2);
        Invalidate();
    }

    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : RaidPalette.Bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;

        Color fill = !Enabled ? RaidPalette.CardBg
            : IsSelected ? Color.FromArgb(31, 34, 42)
            : hover ? Color.FromArgb(22, 24, 30)
            : RaidPalette.CardBg;
        Color border = !Enabled ? RaidPalette.RowLine
            : IsSelected ? Color.FromArgb(58, 62, 72)
            : hover ? Color.FromArgb(43, 46, 54)
            : RaidPalette.Line;
        Color fg = !Enabled ? Color.FromArgb(72, 76, 84)
            : IsSelected ? RaidPalette.Strong
            : hover ? RaidPalette.Text
            : RaidPalette.Muted;

        using (var path = RaidPalette.RoundPath(0.5f, 0.5f, Width - 2f, Height - 2f, 6f))
        using (var br = new SolidBrush(fill))
        using (var pen = new Pen(border, 1f)) {
            g.FillPath(br, path);
            g.DrawPath(pen, path);
        }

        Skin.DrawText(g, Text ?? "", Font, new Rectangle(0, 0, Width, Height), fg, fill, ContentAlignment.MiddleCenter, false);
    }
}

public class RaidHeroStats : Control {
    public string[] Labels = new string[0];
    public string[] Values = new string[0];
    public Font LabelFont;
    public Font ValueFont;
    public Font CompactValueFont;

    public RaidHeroStats() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = RaidPalette.Bg;
        Height = 52;
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = Parent != null ? Parent.BackColor : RaidPalette.Bg;
        g.Clear(bg);

        int n = Math.Min(Labels != null ? Labels.Length : 0, Values != null ? Values.Length : 0);
        if (n <= 0) return;

        Font lf = LabelFont ?? Font;
        Font vf = ValueFont ?? Font;
        Font cvf = CompactValueFont ?? vf;

        int[] widths = new int[n];
        Font useVf = vf;
        int gap = 38;

        for (int attempt = 0; attempt < 3; attempt++) {
            int sum = 0;
            for (int i = 0; i < n; i++) {
                int lw = Skin.MeasureWidth(Labels[i] ?? "", lf) + 2;
                int vw = Skin.MeasureWidth(Values[i] ?? "", useVf) + 2;
                widths[i] = Math.Max(lw, vw);
                sum += widths[i];
            }
            int total = sum + gap * (n - 1);
            if (total <= Width - 2) break;
            if (attempt == 0) gap = 24;
            else if (attempt == 1) { useVf = cvf; gap = 22; }
        }

        int x = 0;
        for (int i = 0; i < n; i++) {
            if (x >= Width - 8) break;
            int room = Math.Max(12, Math.Min(widths[i] + 2, Width - x));
            Skin.DrawText(g, Labels[i] ?? "", lf, new Rectangle(x, 4, room, 18), RaidPalette.Label, bg, ContentAlignment.MiddleLeft, true);
            Skin.DrawText(g, Values[i] ?? "", useVf, new Rectangle(x, 22, room, 28), RaidPalette.Strong, bg, ContentAlignment.MiddleLeft, true);
            x += widths[i] + gap;
        }
    }
}

public class RaidColHeader : Control {
    public bool SwitchMode;
    public int ActiveTab;
    public string LeftTitle = "";
    public string SecondTitle = "";
    public string RightText = "";
    public bool RightClickable;
    public Font TitleFont;
    public Font MetaFont;
    public Action<int> OnPickTab;
    public Action OnRightClick;

    RectangleF tab0Rect, tab1Rect, rightRect;
    int hoverZone = -1; // 0=tab0, 1=tab1, 2=right

    public RaidColHeader() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = RaidPalette.Bg;
        Height = 28;
    }

    int HitZone(Point p) {
        if (SwitchMode) {
            if (!tab0Rect.IsEmpty && tab0Rect.Contains(p)) return 0;
            if (!tab1Rect.IsEmpty && tab1Rect.Contains(p)) return 1;
        }
        if (RightClickable && !rightRect.IsEmpty && rightRect.Contains(p)) return 2;
        return -1;
    }

    protected override void OnMouseMove(MouseEventArgs e) {
        int z = HitZone(e.Location);
        if (z != hoverZone) {
            hoverZone = z;
            Cursor = z >= 0 ? Cursors.Hand : Cursors.Default;
            Invalidate();
        }
        base.OnMouseMove(e);
    }

    protected override void OnMouseLeave(EventArgs e) {
        if (hoverZone != -1) {
            hoverZone = -1;
            Cursor = Cursors.Default;
            Invalidate();
        }
        base.OnMouseLeave(e);
    }

    protected override void OnMouseClick(MouseEventArgs e) {
        if (e.Button == MouseButtons.Left) {
            int z = HitZone(e.Location);
            if ((z == 0 || z == 1) && OnPickTab != null) { OnPickTab(z); return; }
            if (z == 2 && OnRightClick != null) { OnRightClick(); return; }
        }
        base.OnMouseClick(e);
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = Parent != null ? Parent.BackColor : RaidPalette.Bg;
        g.Clear(bg);

        Font tf = TitleFont ?? Font;
        Font mf = MetaFont ?? Font;
        tab0Rect = RectangleF.Empty; tab1Rect = RectangleF.Empty; rightRect = RectangleF.Empty;

        int textH = Math.Max(14, Height - 4);
        string t0 = (LeftTitle ?? "").ToUpperInvariant();

        if (SwitchMode) {
            Color c0 = ActiveTab == 0 ? RaidPalette.Strong : (hoverZone == 0 ? Color.FromArgb(174, 180, 192) : Color.FromArgb(97, 103, 115));
            int end0 = Skin.DrawTrackedText(g, t0, tf, 0, 0, textH, c0, bg, 0.5f);
            tab0Rect = new RectangleF(0f, 0f, Math.Max(20f, end0 + 2f), Height);

            string t1 = (SecondTitle ?? "").ToUpperInvariant();
            if (!string.IsNullOrEmpty(t1)) {
                int x1 = end0 + 16;
                Color c1 = ActiveTab == 1 ? RaidPalette.Strong : (hoverZone == 1 ? Color.FromArgb(174, 180, 192) : Color.FromArgb(97, 103, 115));
                int end1 = Skin.DrawTrackedText(g, t1, tf, x1, 0, textH, c1, bg, 0.5f);
                tab1Rect = new RectangleF(x1 - 2f, 0f, Math.Max(20f, end1 - x1 + 4f), Height);
            }
        } else {
            Skin.DrawTrackedText(g, t0, tf, 0, 0, textH, RaidPalette.Label, bg, 0.5f);
        }

        if (!string.IsNullOrEmpty(RightText)) {
            int rw = Skin.MeasureWidth(RightText, mf) + 2;
            int rx = Math.Max(0, Width - rw);
            Color rCol = RightClickable ? (hoverZone == 2 ? RaidPalette.Strong : RaidPalette.Muted) : RaidPalette.Dim;
            Skin.DrawText(g, RightText, mf, new Rectangle(rx, 0, rw + 2, textH), rCol, bg, ContentAlignment.MiddleRight, false);
            rightRect = new RectangleF(rx - 4f, 0f, rw + 8f, Height);
        }

        using (var pen = new Pen(RaidPalette.Line, 1f))
            g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
    }
}

public class RaidAccountRow : Control {
    public string AccountName = "";
    public string SubText = "";
    public string RightText = "";
    public bool IsSelected;
    public bool ShowBottomBorder = true;
    public Font NameFont;
    public Font SubFont;
    public Font RightFont;

    bool hover;

    public RaidAccountRow() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = RaidPalette.Bg;
        Cursor = Cursors.Hand;
        Height = 48;
    }

    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = IsSelected ? RaidPalette.RowSel : (hover ? RaidPalette.RowHover : RaidPalette.Bg);
        g.Clear(bg);

        Font nf = NameFont ?? Font;
        Font subF = SubFont ?? Font;
        Font rf = RightFont ?? subF;

        int padX = 6;
        int rightEdge = Width - 6;
        int rw = 0;
        if (!string.IsNullOrEmpty(RightText)) {
            rw = Math.Min(Math.Max(50, (int)(Width * 0.45)), Skin.MeasureWidth(RightText, rf) + 2);
            Skin.DrawText(g, RightText, rf, new Rectangle(rightEdge - rw, 0, rw, Height - 1), RaidPalette.Muted, bg, ContentAlignment.MiddleRight, true);
        }
        int leftRoom = Math.Max(40, rightEdge - padX - (rw > 0 ? rw + 10 : 0));
        Skin.DrawText(g, AccountName ?? "", nf, new Rectangle(padX, 6, leftRoom, 18), IsSelected ? RaidPalette.Strong : RaidPalette.Text, bg, ContentAlignment.MiddleLeft, true);
        if (!string.IsNullOrEmpty(SubText)) {
            Skin.DrawText(g, SubText, subF, new Rectangle(padX, 24, leftRoom, 18), RaidPalette.Dim, bg, ContentAlignment.MiddleLeft, true);
        }

        if (ShowBottomBorder) {
            using (var pen = new Pen(RaidPalette.RowLine, 1f))
                g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
        }
    }
}

public class RaidItemRow : Control {
    public bool ShowIcon;
    public int IconSize = 32;
    public Image IconImage;
    public string PrimaryText = "";
    public string Rarity = "";
    public string SubText = "";
    public string StatsText = "";
    public string RightPrimary = "";
    public string RightSecondary = "";
    public Color RightPrimaryColor = Color.FromArgb(212, 216, 224);
    public bool ShowBottomBorder = true;
    public bool Clickable;
    public Font PrimaryFont;
    public Font SubFont;
    public Font RarityFont;
    public Font RightFont;

    bool hover;

    public RaidItemRow() {
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        BackColor = RaidPalette.Bg;
        DoubleBuffered = true;
    }

    protected override void OnMouseEnter(EventArgs e) {
        hover = true;
        if (Clickable) Cursor = Cursors.Hand;
        Invalidate();
        base.OnMouseEnter(e);
    }

    protected override void OnMouseLeave(EventArgs e) {
        hover = false;
        Cursor = Cursors.Default;
        Invalidate();
        base.OnMouseLeave(e);
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        Color bg = hover ? RaidPalette.RowHover : RaidPalette.Bg;
        g.Clear(bg);

        Font pf = PrimaryFont ?? Font;
        Font subF = SubFont ?? Font;
        Font rarF = RarityFont ?? Font;
        Font rtF = RightFont ?? pf;

        int padX = 8;
        int rightEdge = Width - 8;
        int leftX = padX;

        if (!ShowIcon) {
            int rightW = 0;
            if (!string.IsNullOrEmpty(RightPrimary)) {
                rightW = Math.Min(Math.Max(60, (int)(Width * 0.6)), Skin.MeasureWidth(RightPrimary, rtF) + 2);
                Skin.DrawText(g, RightPrimary, rtF, new Rectangle(rightEdge - rightW, 0, rightW, Height - 1), RightPrimaryColor, bg, ContentAlignment.MiddleRight, true);
            }
            int leftRoom = Math.Max(40, rightEdge - leftX - (rightW > 0 ? rightW + 14 : 0));
            Skin.DrawText(g, PrimaryText ?? "", pf, new Rectangle(leftX, 0, leftRoom, Height - 1), Clickable ? RaidPalette.Strong : RaidPalette.Muted, bg, ContentAlignment.MiddleLeft, true);
        } else {
            float boxSize = IconSize;
            float boxY = string.IsNullOrEmpty(StatsText) ? (Height - boxSize) / 2f : 8f;
            DrawIconBox(g, leftX, boxY, boxSize, 6f);
            leftX += IconSize + 12;

            int r1W = 0, r2W = 0;
            if (!string.IsNullOrEmpty(RightPrimary))
                r1W = Math.Min(180, Skin.MeasureWidth(RightPrimary, rtF) + 2);
            if (!string.IsNullOrEmpty(RightSecondary))
                r2W = Math.Min(220, Skin.MeasureWidth(RightSecondary, subF) + 2);

            if (r1W > 0) {
                Skin.DrawText(g, RightPrimary, rtF, new Rectangle(rightEdge - r1W, 6, r1W, 18), RightPrimaryColor, bg, ContentAlignment.MiddleRight, true);
            }
            if (r2W > 0) {
                Skin.DrawText(g, RightSecondary, subF, new Rectangle(rightEdge - r2W, 24, r2W, 18), RaidPalette.Label, bg, ContentAlignment.MiddleRight, true);
            }

            int nameRoom = Math.Max(40, rightEdge - leftX - (r1W > 0 ? r1W + 12 : 0));
            Skin.DrawText(g, PrimaryText ?? "", pf, new Rectangle(leftX, 6, nameRoom, 18), RaidPalette.Text, bg, ContentAlignment.MiddleLeft, true);

            int metaX = leftX;
            int metaLimit = rightEdge - (r2W > 0 ? r2W + 12 : 0);
            if (!string.IsNullOrEmpty(Rarity)) {
                string rText = Rarity.ToUpperInvariant();
                if (string.Equals(Rarity, "Divine", StringComparison.OrdinalIgnoreCase)) {
                    int curX = metaX;
                    for (int i = 0; i < rText.Length; i++) {
                        string ch = rText[i].ToString();
                        int cw = Skin.MeasureWidth(ch, rarF);
                        if (curX + cw > metaLimit) break;
                        Skin.DrawText(g, ch, rarF, new Rectangle(curX, 24, cw + 2, 18), RaidPalette.DivineColorAt(i, rText.Length), bg, ContentAlignment.MiddleLeft, false);
                        curX += cw + 1;
                    }
                    metaX = curX;
                } else {
                    int endR = Skin.DrawTrackedText(g, rText, rarF, metaX, 24, 18, RaidPalette.RarityColor(Rarity), bg, 0.5f);
                    metaX = endR;
                }
            }
            if (!string.IsNullOrEmpty(SubText) && metaX < metaLimit - 12) {
                string sep = string.IsNullOrEmpty(Rarity) ? SubText : "  \u00B7  " + SubText;
                Skin.DrawText(g, sep, subF, new Rectangle(metaX, 24, Math.Max(10, metaLimit - metaX), 18), RaidPalette.Muted, bg, ContentAlignment.MiddleLeft, true);
            }

            if (!string.IsNullOrEmpty(StatsText)) {
                int stRoom = Math.Max(40, rightEdge - leftX);
                Skin.DrawText(g, StatsText, subF, new Rectangle(leftX, 43, stRoom, 18), RaidPalette.Muted, bg, ContentAlignment.MiddleLeft, true);
            }
        }

        if (ShowBottomBorder) {
            using (var pen = new Pen(RaidPalette.RowLine, 1f))
                g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
        }
    }

    void DrawIconBox(Graphics g, float x, float y, float size, float radius) {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (var box = RaidPalette.RoundPath(x + 0.75f, y + 0.75f, size - 1.5f, size - 1.5f, radius))
        using (var back = new SolidBrush(RaidPalette.IconBg))
        using (var edge = RaidPalette.RarityBrush(Rarity, x, size))
        using (var pen = new Pen(edge, 1.5f)) {
            GraphicsState state = g.Save();
            try {
                g.FillPath(back, box);
                if (IconImage != null) {
                    g.SetClip(box, CombineMode.Intersect);
                    g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                    g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    g.DrawImage(IconImage, x, y, size, size);
                }
            } finally {
                g.Restore(state);
            }
            g.DrawPath(pen, box);
        }
    }
}

public class RaidSlimScroll : Control {
    readonly ScrollableControl target;
    readonly System.Windows.Forms.Timer watch = new System.Windows.Forms.Timer();
    int range, page, pos, grab;
    bool hover, drag;

    public RaidSlimScroll(ScrollableControl target) {
        this.target = target;
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        SetStyle(ControlStyles.Selectable, false);
        BackColor = RaidPalette.Bg;
        Visible = false;
        watch.Interval = 40;
        watch.Tick += delegate { Sync(); };
        watch.Start();
    }

    public void Sync() {
        if (IsDisposed || target == null || target.IsDisposed || !target.IsHandleCreated) return;
        int r = target.DisplayRectangle.Height;
        int p = target.ClientSize.Height;
        int at = -target.AutoScrollPosition.Y;
        if (r == range && p == page && at == pos) return;
        range = r; page = p; pos = at;
        bool show = page > 0 && range > page + 1;
        if (Visible != show) Visible = show;
        Invalidate();
    }

    Rectangle Thumb() {
        if (range <= page || page <= 0) return Rectangle.Empty;
        int h = Math.Min(Height, Math.Max(24, (int)((long)Height * page / range)));
        int maxPos = Math.Max(1, range - page);
        int clamped = Math.Max(0, Math.Min(maxPos, pos));
        int y = (int)((long)(Height - h) * clamped / maxPos);
        return new Rectangle(0, y, Width, h);
    }

    void ScrollTo(int to) {
        Sync();
        int maxPos = Math.Max(0, range - page);
        int clamped = Math.Max(0, Math.Min(maxPos, to));
        target.AutoScrollPosition = new Point(0, clamped);
        Sync();
    }

    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.Clear(BackColor);
        Rectangle t = Thumb();
        if (t.IsEmpty) return;
        int w = (hover || drag) ? 6 : 4;
        Color color = drag ? Color.FromArgb(189, 189, 189) : hover ? Color.FromArgb(110, 110, 110) : Color.FromArgb(58, 58, 58);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        float x = (Width - w) / 2f, y = t.Y + 1, h = Math.Max(w + 1, t.Height - 2);
        using (var path = RaidPalette.RoundPath(x, y, w, h, w / 2f))
        using (var brush = new SolidBrush(color)) {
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
        if (free > 0) ScrollTo((int)Math.Round((double)(e.Y - grab) * Math.Max(1, range - page) / free));
    }
    protected override void OnMouseUp(MouseEventArgs e) { drag = false; Invalidate(); }
    protected override void Dispose(bool disposing) { if (disposing) watch.Dispose(); base.Dispose(disposing); }
}

public class RaidScrollHost : Panel {
    public readonly ScrollableControl Target;
    public readonly RaidSlimScroll Bar;

    public RaidScrollHost(ScrollableControl target) {
        Target = target;
        Dock = DockStyle.Fill;
        BackColor = RaidPalette.Bg;
        Bar = new RaidSlimScroll(target);
        target.Dock = DockStyle.None;
        Controls.Add(Bar);
        Controls.Add(target);
    }

    protected override void OnLayout(LayoutEventArgs levent) {
        base.OnLayout(levent);
        int w = ClientSize.Width;
        int h = ClientSize.Height;
        if (w < 40) return;
        if (Target != null && !Target.IsDisposed) {
            int tw = w + SystemInformation.VerticalScrollBarWidth;
            if (Target.Left != 0 || Target.Top != 0 || Target.Width != tw || Target.Height != h)
                Target.SetBounds(0, 0, tw, h);
        }
        int bx = w - 10;
        if (Bar.Left != bx || Bar.Top != 0 || Bar.Width != 10 || Bar.Height != h)
            Bar.SetBounds(bx, 0, 10, Math.Max(0, h - 2));
        Bar.BringToFront();
        Bar.Sync();
    }
}
'@
}
if ($script:HasBundledInter) { [Skin]::RegisterFontDir($script:FontDir) }

# Symbols (exact Lucide 24x24 paths matching prototype). Name = @(path, filled, strokeWidth)
$script:Icons = @{
    'add'            = @('M 12 5 L 12 19 M 5 12 L 19 12', $false, 2.0)
    'edit'           = @('M 12 20 L 21 20 M 16.5 3.5 C 17.33 2.67 18.67 2.67 19.5 3.5 C 20.33 4.33 20.33 5.67 19.5 6.5 L 7 19 L 3 20 L 4 16 L 16.5 3.5 Z', $false, 1.8)
    'duplicate'      = @('M 11 9 L 20 9 C 21.1 9 22 9.9 22 11 L 22 20 C 22 21.1 21.1 22 20 22 L 11 22 C 9.9 22 9 21.1 9 20 L 9 11 C 9 9.9 9.9 9 11 9 Z M 5 15 L 4 15 C 2.9 15 2 14.1 2 13 L 2 4 C 2 2.9 2.9 2 4 2 L 13 2 C 14.1 2 15 2.9 15 4 L 15 5', $false, 1.8)
    'remove'         = @('M 3 6 L 21 6 M 19 6 L 18 20 C 17.9 21.1 17 22 16 22 L 8 22 C 7 22 6.1 21.1 6 20 L 5 6 M 10 11 L 10 17 M 14 11 L 14 17 M 9 6 L 9 4 L 15 4 L 15 6', $false, 1.8)
    'mute'           = @('M 11 5 L 6 9 L 2 9 L 2 15 L 6 15 L 11 19 Z M 22 9 L 16 15 M 16 9 L 22 15', $false, 1.8)
    'stop'           = @('M 6.5 5 L 17.5 5 C 18.3 5 19 5.7 19 6.5 L 19 17.5 C 19 18.3 18.3 19 17.5 19 L 6.5 19 C 5.7 19 5 18.3 5 17.5 L 5 6.5 C 5 5.7 5.7 5 6.5 5 Z', $true, 1.5)
    'launch'         = @('M 6 4 L 20 12 L 6 20 Z', $true, 1.2)
    'pause'          = @('M 6 4 L 10 4 L 10 20 L 6 20 Z M 14 4 L 18 4 L 18 20 L 14 20 Z', $true, 1.2)
    'launch-all'     = @('M 4 5 L 13 12 L 4 19 Z M 12 5 L 21 12 L 12 19 Z', $true, 1.2)
    'tile'           = @('M 3 3 L 10 3 L 10 10 L 3 10 Z M 14 3 L 21 3 L 21 10 L 14 10 Z M 14 14 L 21 14 L 21 21 L 14 21 Z M 3 14 L 10 14 L 10 21 L 3 21 Z', $false, 1.8)
    'users'          = @('M 17 21 L 17 19 C 17 16.79 15.21 15 13 15 L 5 15 C 2.79 15 1 16.79 1 19 L 1 21 M 9 11 C 11.21 11 13 9.21 13 7 C 13 4.79 11.21 3 9 3 C 6.79 3 5 4.79 5 7 C 5 9.21 6.79 11 9 11 Z M 23 21 L 23 19 C 23 17.14 21.73 15.57 20 15.13 M 16 3.13 C 17.73 3.57 19 5.14 19 7 C 19 8.86 17.73 10.43 16 10.87', $false, 1.8)
    'monitor'        = @('M 4 3 L 20 3 C 21.1 3 22 3.9 22 5 L 22 15 C 22 16.1 21.1 17 20 17 L 4 17 C 2.9 17 2 16.1 2 15 L 2 5 C 2 3.9 2.9 3 4 3 Z M 8 21 L 16 21 M 12 17 L 12 21', $false, 1.8)
    'swords'         = @('M 14.5 17.5 L 3 6 L 3 3 L 6 3 L 17.5 14.5 M 13 19 L 19 13 M 16 16 L 20 20 M 19 21 L 21 19 M 14.5 6.5 L 18 3 L 21 3 L 21 6 L 17.5 9.5 M 5 14 L 9 18 M 7 17 L 4 20 M 3 19 L 5 21', $false, 1.8)
    'terminal'       = @('M 4 17 L 10 11 L 4 5 M 12 19 L 20 19', $false, 1.8)
    'settings'       = @('GEAR', $false, 1.8)
    'panel'          = @('M 5 4 L 19 4 C 20.1 4 21 4.9 21 6 L 21 18 C 21 19.1 20.1 20 19 20 L 5 20 C 3.9 20 3 19.1 3 18 L 3 6 C 3 4.9 3.9 4 5 4 Z M 9 4 L 9 20', $false, 1.8)
    'copy'           = @('M 11 9 L 20 9 C 21.1 9 22 9.9 22 11 L 22 20 C 22 21.1 21.1 22 20 22 L 11 22 C 9.9 22 9 21.1 9 20 L 9 11 C 9 9.9 9.9 9 11 9 Z M 5 15 L 4 15 C 2.9 15 2 14.1 2 13 L 2 4 C 2 2.9 2.9 2 4 2 L 13 2 C 14.1 2 15 2.9 15 4 L 15 5', $false, 1.8)
    'arrow-right'    = @('M 5 12 L 19 12 M 12 5 L 19 12 L 12 19', $false, 2.0)
    'check'          = @('M 20 6 L 9 17 L 4 12', $false, 2.2)
    'cancel'         = @('M 18 6 L 6 18 M 6 6 L 18 18', $false, 1.8)
    'help'           = @('M 12 2 C 17.52 2 22 6.48 22 12 C 22 17.52 17.52 22 12 22 C 6.48 22 2 17.52 2 12 C 2 6.48 6.48 2 12 2 Z M 9.09 9 C 9.55 7.65 10.95 6.8 12.4 7.03 C 13.85 7.27 14.92 8.53 14.92 10 C 14.92 12 11.92 13 11.92 13 M 12 16.9 L 12 17.1', $false, 1.8)
    'telegram'       = @('M 22 2 L 11 13 M 22 2 L 15 22 L 11 13 L 2 9 L 22 2 Z', $false, 1.9)
    'bell'           = @('M 18 8 C 18 4.69 15.31 2 12 2 C 8.69 2 6 4.69 6 8 C 6 15 3 17 3 17 L 21 17 C 21 17 18 15 18 8 M 13.73 21 C 13.37 21.62 12.71 22 12 22 C 11.29 22 10.63 21.62 10.27 21', $false, 1.8)
    'bell-off'       = @('M 8.7 3 C 9.7 2.36 10.8 2 12 2 C 15.31 2 18 4.69 18 8 C 18 10.3 18.4 12.2 18.9 13.6 M 17 17 L 3 17 C 3 17 6 15 6 8 C 6 7.3 6.1 6.6 6.3 6 M 13.73 21 C 13.37 21.62 12.71 22 12 22 C 11.29 22 10.63 21.62 10.27 21 M 2 2 L 22 22', $false, 1.8)
    'refresh'        = @('M 21 4 L 21 9.5 L 15.5 9.5 M 20.5 14.5 C 19.4 18.3 16 21 12 21 C 7.03 21 3 16.97 3 12 C 3 7.03 7.03 3 12 3 C 15.6 3 18.7 5.1 20.1 8.1', $false, 1.8)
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
    $minW = [math]::Max($anchor.Width, 132)
    foreach ($lbl in $arr) {
        $tw = [Skin]::MeasureWidth($lbl, $script:F.Semi12) + 46
        if ($tw -gt $minW) { $minW = $tw }
    }
    $script:ActiveDropAnchor = $anchor
    if ($anchor -is [SmoothDropdownButton]) { $anchor.SetOpen($true) }
    $onPick = [Action[int]]{ param($idx) Set-Choice $script:ActiveDropAnchor $idx }
    $onClose = [Action]{
        $script:MenuClosedAt[$script:ActiveDropAnchor.GetHashCode()] = Get-Date
        if ($script:ActiveDropAnchor -is [SmoothDropdownButton]) { $script:ActiveDropAnchor.SetOpen($false) }
        else { $script:ActiveDropAnchor.Invalidate() }
    }
    [DarkDropdownPopup]::ShowFor($anchor, $arr, [int]$current, $minW, $script:F.Reg12, $script:F.Semi12, $onPick, $onClose)
}

# Flat or input-variant animated dropdown trigger with 60 FPS rotating chevron.
function New-ChoiceButton($data, [bool]$inputVariant = $false) {
    $b = New-Object SmoothDropdownButton
    $b.Tag = $data; $b.IsInputVariant = $inputVariant
    $b.Font = $script:F.Med12; $b.TagFont = $script:F.Reg11
    $b.Height = 26; $b.Margin = New-Object System.Windows.Forms.Padding(0)
    $b
}

# Multi-instance footer button (Fix A: flat borderless hoverable row).
function New-LockButton {
    $b = New-Object MultiLockFooterButton
    $b.Text = 'Multi-instance'; $b.Font = $script:F.Med12; $b.StatusFont = $script:F.Reg12
    $b.Size = New-Object System.Drawing.Size(208, 28); $b.Margin = New-Object System.Windows.Forms.Padding(0)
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
        $fg = if ($s.Enabled) { [System.Drawing.Color]::White } else { $script:C.Muted }
        [Skin]::DrawText($g, $s.Text, $script:FontBold, (New-Object System.Drawing.Rectangle(0, 0, $s.Width, $s.Height)), $fg, [System.Drawing.ContentAlignment]::MiddleCenter, $false)
        Write-FocusLine $g $s
    })
    $b
}

function New-CaptionButton($kind, $tip) {
    $b = New-Object SmoothCaptionButton
    $b.Kind = $kind; $b.AccessibleName = $tip
    $script:Tips.SetToolTip($b, $tip)
    $b
}

function Update-Choice($b) {
    $d = $b.Tag
    if ($d.Num) { $b.Text = "$([int]$d.Num.Value) $($d.Unit)" }
    elseif ($d.Items) { $b.Text = [string]$d.Items[[int]$d.Index] }
    else { $b.Text = [string]$d.Combo.SelectedItem }
    $b.AccessibleName = $b.Text
    if ($b -is [SmoothDropdownButton]) { $b.FitWidth() }
    $b.Invalidate()
}

function Set-Choice($b, $index) {
    $d = $b.Tag
    if ($d.Num) { $d.Num.Value = $d.Values[$index] }
    elseif ($d.Items) { $d.Index = $index }
    else { $d.Combo.SelectedIndex = $index }
    Update-Choice $b
    if ($d.OnPick) { & $d.OnPick $b $index }
}

# A number chosen from a short list; the mouse wheel over it adjusts by one. The (never shown) NumericUpDown holds the value.
function New-NumberChoice($num, $unit, $values, [bool]$inputVariant = $false) {
    $b = New-ChoiceButton @{ Num = $num; Unit = $unit; Values = $values } $inputVariant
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
    $baseBack = $script:C.Bg
    if ($want -cne $have) {
        $selected = @($lv.SelectedItems | ForEach-Object { $_.Name })
        $top = if ($lv.TopItem) { $lv.TopItem.Index } else { 0 }
        $lv.BeginUpdate(); $lv.Items.Clear()
        foreach ($row in $rows) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$row.Cells[0])
            $it.Name = $row.Key; $it.Tag = $row.Tag; $it.UseItemStyleForSubItems = $false
            $it.Font = $script:FontBold; $it.ForeColor = $script:C.Fg
            $it.BackColor = if ($row.New) { $script:C.New } else { $baseBack }
            $colorCol = if ($null -ne $row.ColorCol) { [int]$row.ColorCol } else { $row.Cells.Count - 1 }
            for ($i = 1; $i -lt $row.Cells.Count; $i++) {
                $color = if ($i -eq $colorCol) { $row.Color } else { $script:C.Muted }
                $fnt = if ($i -eq $colorCol -and $row.Color -eq $script:C.Green) { $script:FontBold } else { $script:Font }
                [void]$it.SubItems.Add([string]$row.Cells[$i], $color, $baseBack, $fnt)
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
        $back = if ($row.New) { $script:C.New } else { $baseBack }
        if ($it.BackColor.ToArgb() -ne $back.ToArgb()) { $it.BackColor = $back }
        for ($i = 0; $i -lt $row.Cells.Count; $i++) {
            $sub = $it.SubItems[$i]
            if ($sub.Text -cne [string]$row.Cells[$i]) { $sub.Text = [string]$row.Cells[$i] }
        }
        $colorCol = if ($null -ne $row.ColorCol) { [int]$row.ColorCol } else { $row.Cells.Count - 1 }
        $colSub = $it.SubItems[$colorCol]
        if ($colSub.ForeColor.ToArgb() -ne $row.Color.ToArgb()) {
            $colSub.ForeColor = $row.Color
            $colSub.Font = if ($row.Color -eq $script:C.Green) { $script:FontBold } else { $script:Font }
        }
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
        SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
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

public class SlimScrollHost : Panel {
    public readonly Control Target;
    public readonly SlimScroll Bar;
    public readonly Panel Mask;
    public readonly int TopOffset;
    public SlimScrollHost(Control target, int topOffset, Color bg) {
        Target = target;
        TopOffset = topOffset;
        Dock = DockStyle.Fill;
        BackColor = bg;
        Bar = new SlimScroll(target);
        Bar.BackColor = bg;
        Mask = new Panel();
        Mask.BackColor = bg;
        Mask.Visible = topOffset > 0;
        if (target != null) target.Dock = DockStyle.None;
        Controls.Add(Mask);
        Controls.Add(Bar);
        if (target != null) Controls.Add(target);
        Tag = this;
    }
    static void SetBoundsIfChanged(Control ctrl, int x, int y, int w, int h) {
        if (ctrl == null || ctrl.IsDisposed) return;
        if (ctrl.Left != x || ctrl.Top != y || ctrl.Width != w || ctrl.Height != h) {
            ctrl.SetBounds(x, y, w, h);
        }
    }
    protected override void OnLayout(LayoutEventArgs levent) {
        base.OnLayout(levent);
        int w = ClientSize.Width;
        int h = ClientSize.Height;
        if (w < 40) return;
        if (Target != null && !Target.IsDisposed) {
            int tw = w + SystemInformation.VerticalScrollBarWidth;
            SetBoundsIfChanged(Target, 0, 0, tw, h);
            RichTextBox rtb = Target as RichTextBox;
            if (rtb != null) {
                int rm = Math.Max(0, w - 14);
                if (rtb.RightMargin != rm) rtb.RightMargin = rm;
            }
        }
        SetBoundsIfChanged(Bar, w - 12, TopOffset, 12, Math.Max(0, h - TopOffset - 2));
        if (Mask != null && TopOffset > 0) {
            SetBoundsIfChanged(Mask, w - 4, 0, 4, TopOffset + 1);
        }
    }
}
'@
}

# Puts a list or the log in a holder with the slim bar over its right edge. $top leaves the column header free.
function New-SlimScroll($target, $top) {
    New-Object SlimScrollHost($target, [int]$top, $script:C.Bg)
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
    $c.Text = $text; $c.Font = $script:F.Med12; $c.ForeColor = $script:C.Fg; $c.Checked = $checked
    $tw = if ($text) { [Skin]::MeasureWidth($text, $script:F.Med12) } else { 0 }
    $c.Size = New-Object System.Drawing.Size($(if ($text) { 42 + $tw + 4 } else { 34 }), 22)
    $c.Margin = New-Object System.Windows.Forms.Padding(0)
    $c
}

function New-Label($text, $muted) {
    $l = New-Object CrispLabel
    $l.AutoFit = $true; $l.BackColor = [System.Drawing.Color]::Transparent
    $l.Font = $script:Font; $l.Text = $text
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
    $t = New-Label $title $false; $t.Font = $script:F.Semi12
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

function New-DarkList($columns, $stretchCol = -1, [int]$rowHeight = 36) {
    $lv = New-Object NoHScrollListView
    $lv.Dock = 'Fill'; $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.HideSelection = $false; $lv.MultiSelect = $true
    $lv.BorderStyle = 'None'; $lv.BackColor = $script:C.Bg; $lv.ForeColor = $script:C.Fg; $lv.Font = $script:F.Reg12
    $lv.OwnerDraw = $true; $lv.HeaderStyle = 'None'
    $lv.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($lv, $true, $null)
    $rows = New-Object System.Windows.Forms.ImageList; $rows.ImageSize = New-Object System.Drawing.Size(1, $rowHeight)
    $lv.SmallImageList = $rows
    foreach ($c in $columns) { [void]$lv.Columns.Add($c[0], $c[1]) }
    $lv.Tag = $stretchCol
    if ($stretchCol -ge 0) { [Skin]::AttachStretchColumn($lv, [int]$stretchCol) }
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
    $d.PickProfile.Text = if ($d.Profile.SelectedIndex -ge 0) { [string]$d.Profile.SelectedItem } else { '' }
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

# A double-buffered rounded input box with smooth 60 FPS border transition (no white flash on focus).
function New-InputBox($control, $y) {
    $box = New-Object SmoothInputBox
    $box.Location = New-Object System.Drawing.Point(20, $y); $box.Size = New-Object System.Drawing.Size(380, 34)
    $box.BackColor = $script:C.Panel
    $control.Font = $script:F.Med12; $control.ForeColor = $script:C.Fg; $control.BackColor = (RGB '#090a0c')
    $control.Location = New-Object System.Drawing.Point(12, 9); $control.Width = 356
    $box.Bind($control)
    $box
}

# Drop-down drawn like the prototype (input variant with rotating chevron and [Folder] tag support).
function New-Picker($combo, $y) {
    $b = New-Object SmoothDropdownButton
    $b.Tag = $combo; $b.IsInputVariant = $true
    $b.Font = $script:F.Med12; $b.TagFont = $script:F.Reg11
    $b.PlaceholderText = 'Pick a profile'
    $b.Location = New-Object System.Drawing.Point(20, $y); $b.Size = New-Object System.Drawing.Size(184, 34)
    $combo.Add_SelectedIndexChanged({
        if ($script:dlg -and $script:dlg.PickBrowser -and $script:dlg.Browser) {
            $script:dlg.PickBrowser.Text = [string]$script:dlg.Browser.SelectedItem
            $script:dlg.PickBrowser.Invalidate()
        }
        if ($script:dlg -and $script:dlg.PickProfile -and $script:dlg.Profile) {
            $script:dlg.PickProfile.Text = [string]$script:dlg.Profile.SelectedItem
            $script:dlg.PickProfile.Invalidate()
        }
    })
    $b.Add_Click({ param($s, $e)
        $key = $s.GetHashCode()
        if ($script:MenuClosedAt.ContainsKey($key) -and ((Get-Date) - $script:MenuClosedAt[$key]).TotalMilliseconds -lt 220) { return }
        $arr = [string[]]@($s.Tag.Items | ForEach-Object { [string]$_ })
        if (-not $arr.Length) { return }
        $script:ActivePickerBtn = $s
        $s.SetOpen($true)
        $onPick = [Action[int]]{ param($idx)
            $script:ActivePickerBtn.Tag.SelectedIndex = $idx
            $script:ActivePickerBtn.Text = [string]$script:ActivePickerBtn.Tag.SelectedItem
            $script:ActivePickerBtn.Invalidate()
        }
        $onClose = [Action]{
            $script:MenuClosedAt[$script:ActivePickerBtn.GetHashCode()] = Get-Date
            $script:ActivePickerBtn.SetOpen($false)
        }
        [DarkDropdownPopup]::ShowFor($s, $arr, [int]$s.Tag.SelectedIndex, $s.Width, $script:F.Reg12, $script:F.Semi12, $onPick, $onClose)
    })
    $b
}

function Show-AccountDialog($acct) {
    $isEdit = ($null -ne $acct -and ($script:Accounts -contains $acct))
    $f = New-Object System.Windows.Forms.Form
    $f.Text = if ($isEdit) { [string]$acct.Name } else { 'New account' }
    $f.FormBorderStyle = 'None'; $f.StartPosition = 'Manual'; $f.ShowInTaskbar = $false; $f.KeyPreview = $true
    $f.ClientSize = New-Object System.Drawing.Size(420, 372); $f.BackColor = $script:C.Panel; $f.ForeColor = $script:C.Fg; $f.Font = $script:F.Reg12
    Enable-DoubleBuffer $f
    $script:dlgDwmBorder = $false
    $f.Add_HandleCreated({ param($s, $e)
        try {
            $round = 2; $r1 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 33, [ref]$round, 4)
            $bcol = 0x00242424; $r2 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 34, [ref]$bcol, 4)
            $script:dlgDwmBorder = ($r1 -eq 0 -and $r2 -eq 0)
        } catch { $script:dlgDwmBorder = $false }
    })
    $f.Add_Paint({ param($s, $e)
        if (-not $script:dlgDwmBorder) {
            $pen = New-Object System.Drawing.Pen (RGB '#242424')
            $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
            $pen.Dispose()
        }
    })

    $divTabs = New-Object System.Windows.Forms.Panel
    $divTabs.Location = New-Object System.Drawing.Point(0, 80); $divTabs.Size = New-Object System.Drawing.Size(420, 1); $divTabs.BackColor = RGB '#1c1c1c'
    $divFoot = New-Object System.Windows.Forms.Panel
    $divFoot.Location = New-Object System.Drawing.Point(0, 317); $divFoot.Size = New-Object System.Drawing.Size(420, 1); $divFoot.BackColor = RGB '#1c1c1c'
    $f.Controls.AddRange(@($divTabs, $divFoot))

    $titleLbl = New-At (New-Label $f.Text $false) 20 16
    $titleLbl.Font = $script:F.Semi14
    $titleLbl.UseMnemonic = $false
    $titleLbl.MaximumSize = New-Object System.Drawing.Size(348, 24)
    $titleLbl.AutoEllipsis = $true
    $titleLbl.Margin = New-Object System.Windows.Forms.Padding(0)
    $f.Controls.Add($titleLbl)

    $x = New-Object SmoothIconButton
    $x.IconData = $script:Icons['cancel'][0]; $x.IconFilled = $false; $x.IconSize = 14
    $x.ForeColor = RGB '#a8a8a8'; $x.AccessibleName = 'Close'; $x.DialogResult = 'Cancel'
    $x.Location = New-Object System.Drawing.Point(376, 14); $x.Size = New-Object System.Drawing.Size(24, 24)
    $f.Controls.Add($x)

    # Tabs (no horizontal line between title and tabs; full-width hairline at y=80)
    $tabGen = New-Object SubTabButton
    $tabGen.Text = 'General'; $tabGen.Font = $script:F.Med12; $tabGen.IsActive = $true; $tabGen.Height = 36
    $tabGen.FitWidth(); $tabGen.Location = New-Object System.Drawing.Point(20, 44)
    $tabLaunch = New-Object SubTabButton
    $tabLaunch.Text = 'Launch'; $tabLaunch.Font = $script:F.Med12; $tabLaunch.IsActive = $false; $tabLaunch.Height = 36
    $tabLaunch.FitWidth(); $tabLaunch.Location = New-Object System.Drawing.Point((20 + $tabGen.Width + 20), 44)
    $f.Controls.AddRange(@($tabGen, $tabLaunch))

    $pnlGen = New-Object System.Windows.Forms.Panel
    $pnlGen.Location = New-Object System.Drawing.Point(0, 81); $pnlGen.Size = New-Object System.Drawing.Size(420, 236); $pnlGen.BackColor = $script:C.Panel
    $pnlLaunch = New-Object System.Windows.Forms.Panel
    $pnlLaunch.Location = New-Object System.Drawing.Point(0, 81); $pnlLaunch.Size = New-Object System.Drawing.Size(420, 236); $pnlLaunch.BackColor = $script:C.Panel; $pnlLaunch.Visible = $false

    function Add-DlgLbl($parent, $text, $xPos, $yPos) {
        $l = New-At (New-Label $text $true) $xPos ($yPos - 3)
        $l.Font = $script:F.Reg12
        $l.ForeColor = $script:C.Muted; $l.Margin = New-Object System.Windows.Forms.Padding(0)
        $parent.Controls.Add($l)
    }

    # --- General Tab
    Add-DlgLbl $pnlGen 'Account name' 20 20
    $txtName = New-Object System.Windows.Forms.TextBox; $txtName.BorderStyle = 'None'
    $boxName = New-InputBox $txtName 40; $boxName.Left = 20; $boxName.Width = 380; $boxName.Height = 34; $txtName.Font = $script:F.Semi12; $txtName.Width = 356; $txtName.Top = 9
    $txtName.Add_TextChanged({ param($s, $e)
        $font = if ([Skin]::NeedsFallback($s.Text, $script:F.Semi12)) { $script:F.NameBox } else { $script:F.Semi12 }
        if (-not [object]::ReferenceEquals($s.Font, $font)) { $s.Font = $font }
    })
    $pnlGen.Controls.Add($boxName)

    Add-DlgLbl $pnlGen 'Browser' 20 88
    $cmbBrowser = New-Object System.Windows.Forms.ComboBox; $cmbBrowser.DropDownStyle = 'DropDownList'
    [void]$cmbBrowser.Items.AddRange(@('Chrome', 'Edge', 'Brave'))
    $pickBrowser = New-Picker $cmbBrowser 108; $pickBrowser.Left = 20; $pickBrowser.Width = 184; $pickBrowser.Height = 34
    $pnlGen.Controls.Add($pickBrowser)

    Add-DlgLbl $pnlGen 'Profile' 216 88
    $cmbProfile = New-Object System.Windows.Forms.ComboBox; $cmbProfile.DropDownStyle = 'DropDownList'
    $pickProfile = New-Picker $cmbProfile 108; $pickProfile.Left = 216; $pickProfile.Width = 184; $pickProfile.Height = 34
    $pnlGen.Controls.Add($pickProfile)

    Add-DlgLbl $pnlGen 'Game URL / Place ID' 20 156
    $txtGame = New-Object System.Windows.Forms.TextBox; $txtGame.BorderStyle = 'None'
    $boxGame = New-InputBox $txtGame 176; $boxGame.Left = 20; $boxGame.Width = 380; $boxGame.Height = 34; $txtGame.Font = $script:F.Reg12; $txtGame.Width = 356; $txtGame.Top = 9
    $pnlGen.Controls.Add($boxGame)

    # --- Launch Tab
    Add-DlgLbl $pnlLaunch 'Start delay (s)' 20 20
    $txtDelay = New-Object System.Windows.Forms.TextBox; $txtDelay.BorderStyle = 'None'; $txtDelay.MaxLength = 4; $txtDelay.Text = '0'
    $txtDelay.Add_KeyPress({ param($s, $e) if (-not [char]::IsDigit($e.KeyChar) -and -not [char]::IsControl($e.KeyChar)) { $e.Handled = $true } })
    $boxDelay = New-InputBox $txtDelay 40; $boxDelay.Left = 20; $boxDelay.Width = 184; $boxDelay.Height = 34; $txtDelay.Font = $script:F.Semi12; $txtDelay.Width = 160; $txtDelay.Top = 9
    $pnlLaunch.Controls.Add($boxDelay)

    Add-DlgLbl $pnlLaunch 'Max FPS' 216 20
    $fps = New-Object System.Windows.Forms.ComboBox; $fps.DropDownStyle = 'DropDownList'
    $fps.Items.AddRange(@($script:FpsChoices | ForEach-Object { if ($_) { "$_ FPS" } else { 'Roblox setting' } }))
    $fps.SelectedIndex = [array]::IndexOf($script:FpsChoices, (Get-FpsCap $acct.Fps))
    $pickFps = New-Picker $fps 40; $pickFps.Left = 216; $pickFps.Width = 184; $pickFps.Height = 34
    $pickFps.Text = [string]$fps.SelectedItem
    $pnlLaunch.Controls.Add($pickFps)

    $divLaunch = New-Object System.Windows.Forms.Panel
    $divLaunch.Location = New-Object System.Drawing.Point(20, 90); $divLaunch.Size = New-Object System.Drawing.Size(380, 1); $divLaunch.BackColor = RGB '#1c1c1c'
    $pnlLaunch.Controls.Add($divLaunch)

    function Add-DlgToggleRow($parent, $labelText, $checked, $yPos) {
        $chk = New-Object SmoothToggle
        $chk.Text = ''; $chk.Checked = $checked; $chk.Size = New-Object System.Drawing.Size(34, 22)
        $chk.Location = New-Object System.Drawing.Point(366, $yPos)
        $lbl = New-At (New-Label $labelText $false) 20 ($yPos + 3)
        $lbl.Font = $script:F.Med12; $lbl.Cursor = 'Hand'; $lbl.Tag = $chk; $lbl.Margin = New-Object System.Windows.Forms.Padding(0)
        $lbl.Add_Click({ param($s, $e) $s.Tag.Checked = -not $s.Tag.Checked })
        $parent.Controls.AddRange(@($lbl, $chk))
        $chk
    }
    $chk       = Add-DlgToggleRow $pnlLaunch 'Auto-rejoin' $false 108
    $chkNewAcc = Add-DlgToggleRow $pnlLaunch 'Anti-AFK (15m)' $false 144
    $chkMute   = Add-DlgToggleRow $pnlLaunch 'Mute audio' ([bool]$acct.Mute) 180

    $f.Controls.AddRange(@($pnlGen, $pnlLaunch))

    $tabGen.Add_Click({
        $script:dlg.TabGen.IsActive = $true; $script:dlg.TabLaunch.IsActive = $false
        $script:dlg.TabGen.RefreshState(); $script:dlg.TabLaunch.RefreshState()
        $script:dlg.PnlGen.Visible = $true; $script:dlg.PnlLaunch.Visible = $false
    })
    $tabLaunch.Add_Click({
        $script:dlg.TabGen.IsActive = $false; $script:dlg.TabLaunch.IsActive = $true
        $script:dlg.TabGen.RefreshState(); $script:dlg.TabLaunch.RefreshState()
        $script:dlg.PnlGen.Visible = $false; $script:dlg.PnlLaunch.Visible = $true
    })

    $txtName.Add_HandleCreated({ param($s, $e) [void][Popup]::SendMessage($s.Handle, 0x1501, [IntPtr]1, 'e.g. Alvax09') })
    $txtGame.Add_HandleCreated({ param($s, $e) [void][Popup]::SendMessage($s.Handle, 0x1501, [IntPtr]1, 'Place ID or private-server link') })

    # Preserve existing per-account macro settings (BossRush, Raid, Food, FoodType, Pixelmas, ElementalLimit) when saving.
    $keepBossRush = if ($acct) { Test-BossRushEnabled $acct } else { $true }
    $keepRaid     = if ($acct) { Get-RaidIndex $acct.Raid } else { 0 }
    $keepFood     = if ($acct) { Get-FoodHours $acct.Food } else { 0 }
    $keepFoodType = if ($acct) { Get-FoodType $acct.FoodType } else { 1 }
    $keepPixelmas = if ($acct) { Test-PixelmasEnabled $acct } else { $true }
    $keepElemLim  = if ($acct) { Get-ElementalLimit $acct.ElementalLimit } else { 0 }

    # handlers must NOT use GetNewClosure(): that gives them a private $script: scope and the result would be lost
    $script:dlgResult = $null
    $script:dlg = @{
        Form = $f; TabGen = $tabGen; TabLaunch = $tabLaunch; PnlGen = $pnlGen; PnlLaunch = $pnlLaunch
        PickBrowser = $pickBrowser; PickProfile = $pickProfile; PickFps = $pickFps
        Name = $txtName; Browser = $cmbBrowser; Profile = $cmbProfile; ProfileList = @()
        Game = $txtGame; Rejoin = $chk; NewAccount = $chkNewAcc; Delay = $txtDelay; Fps = $fps; Mute = $chkMute
        KeepBossRush = $keepBossRush; KeepRaid = $keepRaid; KeepFood = $keepFood; KeepFoodType = $keepFoodType; KeepPixelmas = $keepPixelmas; KeepElementalLimit = $keepElemLim
        Editing = if ($isEdit) { $acct } else { $null }
    }
    if ($acct) {
        $txtName.Text = $acct.Name; $txtName.SelectionStart = $txtName.Text.Length; $txtName.SelectionLength = 0
        $cmbBrowser.SelectedItem = $acct.Browser; $txtGame.Text = $acct.Url; $chk.Checked = [bool]$acct.Rejoin
        $chkNewAcc.Checked = Test-NewAccount $acct
        $txtDelay.Text = [string][math]::Min(3600, [math]::Max(0, [int]$acct.Delay))
        $pickBrowser.Text = [string]$cmbBrowser.SelectedItem
        Update-ProfileList $acct.Profile
    } else {
        $cmbBrowser.SelectedIndex = 0; $chk.Checked = $true; $chkNewAcc.Checked = $false
        $pickBrowser.Text = [string]$cmbBrowser.SelectedItem
        Update-ProfileList $null
    }
    $cmbBrowser.Add_SelectedIndexChanged({ Update-ProfileList $null })

    $cancel = New-Object SmoothTextButton
    $cancel.Text = 'Dismiss'; $cancel.Font = $script:F.Semi12; $cancel.AutoSize = $false
    $cancel.Size = New-Object System.Drawing.Size(78, 30)
    $cancel.Location = New-Object System.Drawing.Point(246, 329); $cancel.DialogResult = 'Cancel'
    $cancel.BackColor = $script:C.Btn; $cancel.ForeColor = $script:C.Fg
    $cancel.BorderColor = $script:C.Line; $cancel.HoverBorderColor = (RGB '#3a3e48'); $cancel.CornerRadius = 6

    $ok = New-Object SmoothTextButton
    $ok.Text = 'Save'; $ok.Font = $script:F.Semi12; $ok.AutoSize = $false
    $ok.Size = New-Object System.Drawing.Size(68, 30)
    $ok.Location = New-Object System.Drawing.Point(332, 329)
    $ok.BackColor = $script:C.Accent; $ok.ForeColor = [System.Drawing.Color]::Black
    $ok.CornerRadius = 6
    $f.Controls.AddRange(@($cancel, $ok)); $f.CancelButton = $cancel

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
        $script:dlgResult = @{
            Name = $name; Browser = [string]$d.Browser.SelectedItem; Profile = $profile; Url = $url
            Rejoin = [bool]$d.Rejoin.Checked; NewAccount = [bool]$d.NewAccount.Checked
            Delay = [math]::Min(3600, [int]($d.Delay.Text -replace '\D', ''))
            Fps = $script:FpsChoices[$d.Fps.SelectedIndex]; Mute = [bool]$d.Mute.Checked
            BossRush = [bool]$d.KeepBossRush; Raid = [int]$d.KeepRaid; Food = [int]$d.KeepFood; FoodType = [int]$d.KeepFoodType; Pixelmas = [bool]$d.KeepPixelmas; ElementalLimit = [int]$d.KeepElementalLimit
        }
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
    $f.Location = New-Object System.Drawing.Point($targetLeft, ($targetTop + 8))

    $script:dlgAnim = @{ T = 0.0; StartY = ($targetTop + 8); TargetY = $targetTop; Form = $f; Shade = $shade; Closing = $false; Done = $false; Result = [System.Windows.Forms.DialogResult]::Cancel }
    $dlgTimer = New-Object System.Windows.Forms.Timer; $dlgTimer.Interval = 16
    $script:dlgAnim.Timer = $dlgTimer
    $dlgTimer.Add_Tick({
        $a = $script:dlgAnim
        if (-not $a -or $a.Form.IsDisposed) { if ($a -and $a.Timer) { $a.Timer.Stop() }; return }
        if ($a.Closing) {
            $a.T = [math]::Max(0.0, $a.T - 0.16)
            $ease = $a.T * $a.T
            $a.Form.Opacity = $ease
            $a.Shade.Opacity = 0.75 * $ease
            $a.Form.Top = $a.StartY + [int][math]::Round(($a.TargetY - $a.StartY) * $ease)
            if ($a.T -le 0.0) {
                $a.Timer.Stop()
                $a.Done = $true
                $a.Form.DialogResult = $a.Result
                $a.Form.Close()
            }
        } else {
            $a.T = [math]::Min(1.0, $a.T + 0.14)
            $ease = 1.0 - [math]::Pow(1.0 - $a.T, 3)
            $a.Form.Opacity = $ease
            $a.Shade.Opacity = 0.75 * $ease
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
    $snapModalTimer = $null
    if ($script:SnapshotModalDir) {
        $script:SnapModalStep = 0
        $snapModalTimer = New-Object System.Windows.Forms.Timer; $snapModalTimer.Interval = 360
        $snapModalTimer.Add_Tick({ param($s, $e)
            if ($script:SnapModalStep -eq 0) {
                $script:SnapModalStep = 1
                $script:dlg.Form.Opacity = 1; $script:dlg.Shade.Opacity = 0.75
                $script:dlg.Form.Top = $script:dlgAnim.TargetY
                [System.Windows.Forms.Application]::DoEvents()
                Save-FormSnapshot (Join-Path $script:SnapshotModalDir '08_modal_general.png')
                $script:dlg.TabLaunch.PerformClick()
                $script:dlg.TabGen.IsActive = $false; $script:dlg.TabLaunch.IsActive = $true
                $script:dlg.TabGen.Invalidate(); $script:dlg.TabLaunch.Invalidate()
                $script:dlg.PnlGen.Visible = $false; $script:dlg.PnlLaunch.Visible = $true
                $s.Interval = 220
            } else {
                $s.Stop()
                [System.Windows.Forms.Application]::DoEvents()
                Save-FormSnapshot (Join-Path $script:SnapshotModalDir '09_modal_launch.png')
                $script:dlgAnim.Done = $true
                $script:dlg.Form.DialogResult = 'Cancel'
                $script:dlg.Form.Close()
            }
        })
    }
    $f.Add_Shown({
        [void][Popup]::EnableWindow($script:dlg.Shade.Handle, $true)
        if (-not $script:SnapshotModalDir) {
            if ($script:dlg.Editing) {
                $script:dlg.Name.SelectionStart = $script:dlg.Name.Text.Length
                $script:dlg.Name.SelectionLength = 0
                $script:dlg.Form.ActiveControl = $null
            } else {
                $script:dlg.Name.Focus()
                $script:dlg.Name.SelectionStart = $script:dlg.Name.Text.Length
                $script:dlg.Name.SelectionLength = 0
            }
        }
        $script:dlgAnim.Timer.Start()
        if ($script:SnapModalTimer) { $script:SnapModalTimer.Start() }
    })
    $script:SnapModalTimer = $snapModalTimer
    $script:EditHoldUntil = (Get-Date).AddMinutes(2)
    try {
        $shade.Show($script:form)
        if ($f.ShowDialog($shade) -eq 'OK') { return $script:dlgResult }
        return $null
    } finally {
        $script:EditHoldUntil = [datetime]::MinValue
        if ($snapModalTimer) { $snapModalTimer.Stop(); $snapModalTimer.Dispose(); $script:SnapModalTimer = $null }
        $dlgTimer.Stop(); $dlgTimer.Dispose()
        $shade.Close(); $shade.Dispose(); $f.Dispose(); $script:form.Activate()
    }
}

function Show-TimerDialog([string]$acctName, [string]$kind) {
    $isBoss = ($kind -eq 'bossrush')
    $key = if ($isBoss) { "account/$acctName" } else { "food/account/$acctName" }
    $utcNow = [datetime]::UtcNow
    $ticks = $script:BossNext[$key]
    $curMins = if ($ticks -gt $utcNow.Ticks) { [int][math]::Ceiling([timespan]::FromTicks($ticks - $utcNow.Ticks).TotalMinutes) } else { 0 }

    $f = New-Object System.Windows.Forms.Form
    $f.Text = $acctName
    $f.FormBorderStyle = 'None'; $f.StartPosition = 'Manual'; $f.ShowInTaskbar = $false; $f.KeyPreview = $true
    $f.ClientSize = New-Object System.Drawing.Size(360, 216); $f.BackColor = $script:C.Panel; $f.ForeColor = $script:C.Fg; $f.Font = $script:F.Reg12
    Enable-DoubleBuffer $f
    $script:timerDlgDwmBorder = $false
    $f.Add_HandleCreated({ param($s, $e)
        try {
            $round = 2; $r1 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 33, [ref]$round, 4)
            $bcol = 0x00242424; $r2 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 34, [ref]$bcol, 4)
            $script:timerDlgDwmBorder = ($r1 -eq 0 -and $r2 -eq 0)
        } catch { $script:timerDlgDwmBorder = $false }
    })
    $f.Add_Paint({ param($s, $e)
        if (-not $script:timerDlgDwmBorder) {
            $pen = New-Object System.Drawing.Pen (RGB '#242424')
            $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
            $pen.Dispose()
        }
    })

    $divFoot = New-Object System.Windows.Forms.Panel
    $divFoot.Location = New-Object System.Drawing.Point(0, 161); $divFoot.Size = New-Object System.Drawing.Size(360, 1); $divFoot.BackColor = RGB '#1c1c1c'
    $f.Controls.Add($divFoot)

    $titleLbl = New-At (New-Label $f.Text $false) 20 16
    $titleLbl.Font = $script:F.Semi14; $titleLbl.UseMnemonic = $false
    $titleLbl.MaximumSize = New-Object System.Drawing.Size(292, 24); $titleLbl.AutoEllipsis = $true
    $titleLbl.Margin = New-Object System.Windows.Forms.Padding(0)
    $f.Controls.Add($titleLbl)

    $x = New-Object SmoothIconButton
    $x.IconData = $script:Icons['cancel'][0]; $x.IconFilled = $false; $x.IconSize = 14
    $x.ForeColor = RGB '#a8a8a8'; $x.AccessibleName = 'Close'; $x.DialogResult = 'Cancel'
    $x.Location = New-Object System.Drawing.Point(316, 14); $x.Size = New-Object System.Drawing.Size(24, 24)
    $f.Controls.Add($x)

    $lblPrompt = New-At (New-Label $(if ($isBoss) { 'Time until next run' } else { 'Time until next feed' }) $true) 20 52
    $lblPrompt.Font = $script:F.Reg12; $lblPrompt.ForeColor = $script:C.Muted; $lblPrompt.Margin = New-Object System.Windows.Forms.Padding(0)
    $f.Controls.Add($lblPrompt)

    $txtTime = New-Object System.Windows.Forms.TextBox; $txtTime.BorderStyle = 'None'
    $boxTime = New-InputBox $txtTime 74; $boxTime.Left = 20; $boxTime.Width = 320; $boxTime.Height = 34
    $txtTime.Font = $script:F.Semi12; $txtTime.Width = 296; $txtTime.Top = 9
    $txtTime.Text = [string]$curMins
    $f.Controls.Add($boxTime)

    $presets = if ($isBoss) {
        @(@('Due now', '0'), @('15m', '15'), @('30m', '30'), @('1h', '60'))
    } else {
        @(@('Due now', '0'), @('1h', '60'), @('3h', '180'), @('5h', '300'))
    }
    $px = 20
    foreach ($pr in $presets) {
        $pb = New-GhostBtn $pr[0] $null $false $false
        $pb.Height = 24; $pb.Margin = New-Object System.Windows.Forms.Padding(0)
        $pb.Location = New-Object System.Drawing.Point($px, 118)
        $pb.Tag = $pr[1]
        $pb.FitWidth()
        $pb.Add_Click({ param($s, $e)
            $script:timerDlg.Input.Text = [string]$s.Tag
            $script:timerDlg.Input.Focus()
            $script:timerDlg.Input.SelectionStart = $script:timerDlg.Input.Text.Length
        })
        $f.Controls.Add($pb)
        $px += $pb.Width + 6
    }

    $cancel = New-Object SmoothTextButton
    $cancel.Text = 'Dismiss'; $cancel.Font = $script:F.Semi12; $cancel.AutoSize = $false
    $cancel.Size = New-Object System.Drawing.Size(78, 30)
    $cancel.Location = New-Object System.Drawing.Point(186, 173); $cancel.DialogResult = 'Cancel'
    $cancel.BackColor = $script:C.Btn; $cancel.ForeColor = $script:C.Fg
    $cancel.BorderColor = $script:C.Line; $cancel.HoverBorderColor = (RGB '#3a3e48'); $cancel.CornerRadius = 6

    $ok = New-Object SmoothTextButton
    $ok.Text = 'Save'; $ok.Font = $script:F.Semi12; $ok.AutoSize = $false
    $ok.Size = New-Object System.Drawing.Size(68, 30)
    $ok.Location = New-Object System.Drawing.Point(272, 173)
    $ok.BackColor = $script:C.Accent; $ok.ForeColor = [System.Drawing.Color]::Black
    $ok.CornerRadius = 6
    $f.Controls.AddRange(@($cancel, $ok))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $script:timerDlgResult = $null
    $script:timerDlg = @{ Form = $f; Input = $txtTime }

    $ok.Add_Click({
        $d = $script:timerDlg
        $m = Parse-ManualMinutes $d.Input.Text
        if ($null -eq $m) {
            [System.Windows.Forms.MessageBox]::Show('Enter minutes (45), h:mm (2:30), 2h 30m, or 0 for Due now (max 24h).', 'Multi Roblox') | Out-Null
            $d.Input.Focus(); $d.Input.SelectAll()
            return
        }
        $script:timerDlgResult = [int]$m
        $d.Form.DialogResult = 'OK'
    })

    $shade = New-Object System.Windows.Forms.Form
    $shade.FormBorderStyle = 'None'; $shade.StartPosition = 'Manual'; $shade.ShowInTaskbar = $false
    $shade.BackColor = $script:C.Backdrop; $shade.Opacity = 0.72
    $shade.Bounds = $script:form.RectangleToScreen($script:form.ClientRectangle)
    $shade.Add_Click({ $script:timerDlg.Form.DialogResult = 'Cancel' })
    $script:timerDlg.Shade = $shade

    $area = [System.Windows.Forms.Screen]::FromControl($script:form).WorkingArea
    $left = $shade.Left + [int](($shade.Width - $f.Width) / 2); $top = $shade.Top + [int](($shade.Height - $f.Height) / 2)
    $f.Location = New-Object System.Drawing.Point(
        [math]::Max($area.Left, [math]::Min($left, $area.Right - $f.Width)),
        [math]::Max($area.Top,  [math]::Min($top,  $area.Bottom - $f.Height))
    )

    $f.Add_Shown({
        [void][Popup]::EnableWindow($script:timerDlg.Shade.Handle, $true)
        $script:timerDlg.Input.Focus()
        $script:timerDlg.Input.SelectAll()
    })

    $script:EditHoldUntil = (Get-Date).AddMinutes(2)
    try {
        $shade.Show($script:form)
        if ($f.ShowDialog($shade) -eq 'OK') { return $script:timerDlgResult }
        return $null
    } finally {
        $script:EditHoldUntil = [datetime]::MinValue
        $shade.Close(); $shade.Dispose(); $f.Dispose(); $script:form.Activate()
    }
}

function Show-ElementalLimitDialog([string]$acctName) {
    $a = Find-Account $acctName
    if (-not $a) { return $null }
    $curLim = Get-ElementalLimit $a.ElementalLimit

    $f = New-Object System.Windows.Forms.Form
    $f.Text = $acctName
    $f.FormBorderStyle = 'None'; $f.StartPosition = 'Manual'; $f.ShowInTaskbar = $false; $f.KeyPreview = $true
    $f.ClientSize = New-Object System.Drawing.Size(360, 216); $f.BackColor = $script:C.Panel; $f.ForeColor = $script:C.Fg; $f.Font = $script:F.Reg12
    Enable-DoubleBuffer $f
    $script:elemDlgDwmBorder = $false
    $f.Add_HandleCreated({ param($s, $e)
        try {
            $round = 2; $r1 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 33, [ref]$round, 4)
            $bcol = 0x00242424; $r2 = [DarkTitle]::DwmSetWindowAttribute($s.Handle, 34, [ref]$bcol, 4)
            $script:elemDlgDwmBorder = ($r1 -eq 0 -and $r2 -eq 0)
        } catch { $script:elemDlgDwmBorder = $false }
    })
    $f.Add_Paint({ param($s, $e)
        if (-not $script:elemDlgDwmBorder) {
            $pen = New-Object System.Drawing.Pen (RGB '#242424')
            $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
            $pen.Dispose()
        }
    })

    $divFoot = New-Object System.Windows.Forms.Panel
    $divFoot.Location = New-Object System.Drawing.Point(0, 161); $divFoot.Size = New-Object System.Drawing.Size(360, 1); $divFoot.BackColor = RGB '#1c1c1c'
    $f.Controls.Add($divFoot)

    $titleLbl = New-At (New-Label $f.Text $false) 20 16
    $titleLbl.Font = $script:F.Semi14; $titleLbl.UseMnemonic = $false
    $titleLbl.MaximumSize = New-Object System.Drawing.Size(292, 24); $titleLbl.AutoEllipsis = $true
    $titleLbl.Margin = New-Object System.Windows.Forms.Padding(0)
    $f.Controls.Add($titleLbl)

    $x = New-Object SmoothIconButton
    $x.IconData = $script:Icons['cancel'][0]; $x.IconFilled = $false; $x.IconSize = 14
    $x.ForeColor = RGB '#a8a8a8'; $x.AccessibleName = 'Close'; $x.DialogResult = 'Cancel'
    $x.Location = New-Object System.Drawing.Point(316, 14); $x.Size = New-Object System.Drawing.Size(24, 24)
    $f.Controls.Add($x)

    $lblPrompt = New-At (New-Label 'Stop after wins (0 = until out of keys)' $true) 20 52
    $lblPrompt.Font = $script:F.Reg12; $lblPrompt.ForeColor = $script:C.Muted; $lblPrompt.Margin = New-Object System.Windows.Forms.Padding(0)
    $f.Controls.Add($lblPrompt)

    $txtLim = New-Object System.Windows.Forms.TextBox; $txtLim.BorderStyle = 'None'
    $boxLim = New-InputBox $txtLim 74; $boxLim.Left = 20; $boxLim.Width = 320; $boxLim.Height = 34
    $txtLim.Font = $script:F.Semi12; $txtLim.Width = 296; $txtLim.Top = 9
    $txtLim.Text = [string]$curLim
    $f.Controls.Add($boxLim)

    $px = 20
    foreach ($pr in @(@('All keys', '0'), @('10', '10'), @('25', '25'), @('50', '50'))) {
        $pb = New-GhostBtn $pr[0] $null $false $false
        $pb.Height = 24; $pb.Margin = New-Object System.Windows.Forms.Padding(0)
        $pb.Location = New-Object System.Drawing.Point($px, 118)
        $pb.Tag = $pr[1]
        $pb.FitWidth()
        $pb.Add_Click({ param($s, $e)
            $script:elemDlg.Input.Text = [string]$s.Tag
            $script:elemDlg.Input.Focus()
            $script:elemDlg.Input.SelectionStart = $script:elemDlg.Input.Text.Length
        })
        $f.Controls.Add($pb)
        $px += $pb.Width + 6
    }

    $cancel = New-Object SmoothTextButton
    $cancel.Text = 'Dismiss'; $cancel.Font = $script:F.Semi12; $cancel.AutoSize = $false
    $cancel.Size = New-Object System.Drawing.Size(78, 30)
    $cancel.Location = New-Object System.Drawing.Point(186, 173); $cancel.DialogResult = 'Cancel'
    $cancel.BackColor = $script:C.Btn; $cancel.ForeColor = $script:C.Fg
    $cancel.BorderColor = $script:C.Line; $cancel.HoverBorderColor = (RGB '#3a3e48'); $cancel.CornerRadius = 6

    $ok = New-Object SmoothTextButton
    $ok.Text = 'Save'; $ok.Font = $script:F.Semi12; $ok.AutoSize = $false
    $ok.Size = New-Object System.Drawing.Size(68, 30)
    $ok.Location = New-Object System.Drawing.Point(272, 173)
    $ok.BackColor = $script:C.Accent; $ok.ForeColor = [System.Drawing.Color]::Black
    $ok.CornerRadius = 6
    $f.Controls.AddRange(@($cancel, $ok))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $script:elemDlgResult = $null
    $script:elemDlg = @{ Form = $f; Input = $txtLim }
    $ok.Add_Click({
        $d = $script:elemDlg
        $raw = $d.Input.Text.Trim()
        $n = 0
        if (-not [int]::TryParse($raw, [ref]$n) -or $n -lt 0 -or $n -gt 9999) {
            [System.Windows.Forms.MessageBox]::Show('Enter a number from 0 (until out of keys) to 9999.', 'Multi Roblox') | Out-Null
            $d.Input.Focus(); $d.Input.SelectAll()
            return
        }
        $script:elemDlgResult = [int]$n
        $d.Form.DialogResult = 'OK'
    })

    $shade = New-Object System.Windows.Forms.Form
    $shade.FormBorderStyle = 'None'; $shade.StartPosition = 'Manual'; $shade.ShowInTaskbar = $false
    $shade.BackColor = $script:C.Backdrop; $shade.Opacity = 0.72
    $shade.Bounds = $script:form.RectangleToScreen($script:form.ClientRectangle)
    $shade.Add_Click({ $script:elemDlg.Form.DialogResult = 'Cancel' })
    $script:elemDlg.Shade = $shade

    $area = [System.Windows.Forms.Screen]::FromControl($script:form).WorkingArea
    $left = $shade.Left + [int](($shade.Width - $f.Width) / 2); $top = $shade.Top + [int](($shade.Height - $f.Height) / 2)
    $f.Location = New-Object System.Drawing.Point(
        [math]::Max($area.Left, [math]::Min($left, $area.Right - $f.Width)),
        [math]::Max($area.Top,  [math]::Min($top,  $area.Bottom - $f.Height))
    )

    $f.Add_Shown({
        [void][Popup]::EnableWindow($script:elemDlg.Shade.Handle, $true)
        $script:elemDlg.Input.Focus()
        $script:elemDlg.Input.SelectAll()
    })

    $script:EditHoldUntil = (Get-Date).AddMinutes(2)
    try {
        $shade.Show($script:form)
        if ($f.ShowDialog($shade) -eq 'OK') { return $script:elemDlgResult }
        return $null
    } finally {
        $script:EditHoldUntil = [datetime]::MinValue
        $shade.Close(); $shade.Dispose(); $f.Dispose(); $script:form.Activate()
    }
}

# How to link this PC to the Pixel Prices bot (Raid Link.bat), behind the faint ? on the Anime Pixel Legend page. The README has the same steps.
$script:RaidGuide = @(
    @('Click Start bot', 'It opens the Pixel Prices bot in Telegram.'),
    @('Press Start in that chat', 'That links this PC. The bot''s owner can see your raids too.'),
    @('Send /raids to see your raid rewards', 'Raid Link has to stay open. Do not minimize the games.')
)
# Somebody's own bot (Raid Bot.bat) leaves its errors in this file.
function Sync-RaidBotErrors {
    try {
        $errFile = Join-Path $PSScriptRoot 'raid-bot.error.log'
        if (Test-Path -LiteralPath $errFile) {
            $msg = "$(Get-Content -LiteralPath $errFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue)".Trim()
            Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
            if ($msg) { Write-Log "Raid bot error: $msg" }
        }
    } catch { }
}
# Raid Link.bat links this PC the first time, and only sends its raids after that. Its window says what is wrong when it cannot start.
$script:RaidLinkOpened = [datetime]::MinValue
function Start-RaidLinkWindow {
    if (([datetime]::UtcNow - $script:RaidLinkOpened).TotalSeconds -lt 5) { return }   # its window is just opening
    try {
        Start-Process -FilePath (Join-Path $PSScriptRoot 'Raid Link.bat') -WorkingDirectory $PSScriptRoot
        $script:RaidLinkOpened = [datetime]::UtcNow
        Write-Log 'Raid Link: opened its window.'
    } catch { Write-Log "Raid Link: could not open Raid Link.bat: $($_.Exception.Message)" }
}
# Only asks it to stop: it still sends what was just won, so its window can take some seconds to close.
function Stop-RaidLinkWindow {
    try {
        $stop = [Threading.EventWaitHandle]::OpenExisting("$(Get-RaidLinkMutexName)-stop")
        try { [void]$stop.Set() } finally { $stop.Dispose() }
        Write-Log 'Raid Link: closing.'
    } catch { Write-Log 'Raid Link: could not stop it. Close its window instead.' }
}
function Switch-RaidLinkWindow {
    if (Test-RaidLinkRunning) { Stop-RaidLinkWindow } else { Start-RaidLinkWindow }
    Update-RaidLinkUi
}
function Show-RaidGuide {
    $wide = 420; $foot = 78 + 46 * $script:RaidGuide.Count + 6
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Raid rewards on Telegram'
    $f.FormBorderStyle = 'None'; $f.StartPosition = 'Manual'; $f.ShowInTaskbar = $false; $f.KeyPreview = $true
    $f.ClientSize = New-Object System.Drawing.Size($wide, ($foot + 55)); $f.BackColor = $script:C.Panel; $f.ForeColor = $script:C.Fg; $f.Font = $script:F.Reg12
    Enable-DoubleBuffer $f
    $f.Add_HandleCreated({ param($s, $e) try { $round = 2; [void][DarkTitle]::DwmSetWindowAttribute($s.Handle, 33, [ref]$round, 4) } catch { } })
    $f.Add_Paint({ param($s, $e)
        $pen = New-Object System.Drawing.Pen (RGB '#242424')
        $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1)); $pen.Dispose()
    })
    # One line of text; New-Label fits its width to the text
    $addLine = { param($text, $x, $y, $font, $color)
        $l = New-At (New-Label $text $false) $x $y
        $l.Font = $font; $l.ForeColor = $color; $l.UseMnemonic = $false; $l.Margin = New-Object System.Windows.Forms.Padding(0)
        $f.Controls.Add($l)
    }
    & $addLine $f.Text 20 16 $script:F.Semi14 $script:C.FgStrong
    & $addLine 'Shows on your phone what your accounts won in raids.' 20 42 $script:F.Reg12 $script:C.Muted
    $y = 78; $n = 0
    foreach ($step in $script:RaidGuide) {
        $n++
        & $addLine "$n" 20 $y $script:F.Semi12 $script:C.Dim
        & $addLine $step[0] 42 $y $script:F.Med12 $script:C.Fg
        & $addLine $step[1] 42 ($y + 19) $script:F.Reg11 $script:C.Muted
        $y += 46
    }

    $x = New-Object SmoothIconButton
    $x.IconData = $script:Icons['cancel'][0]; $x.IconFilled = $false; $x.IconSize = 14
    $x.ForeColor = RGB '#a8a8a8'; $x.AccessibleName = 'Close'; $x.DialogResult = 'Cancel'
    $x.Location = New-Object System.Drawing.Point(($wide - 44), 14); $x.Size = New-Object System.Drawing.Size(24, 24)
    $divFoot = New-Object System.Windows.Forms.Panel
    $divFoot.Location = New-Object System.Drawing.Point(0, $foot); $divFoot.Size = New-Object System.Drawing.Size($wide, 1); $divFoot.BackColor = RGB '#1c1c1c'
    $close = New-Object SmoothTextButton
    $close.Text = 'Close'; $close.Font = $script:F.Semi12; $close.AutoSize = $false
    $close.Size = New-Object System.Drawing.Size(68, 30); $close.Location = New-Object System.Drawing.Point(($wide - 180), ($foot + 12))
    $close.BackColor = $script:C.Btn; $close.ForeColor = $script:C.Fg; $close.DialogResult = 'Cancel'
    $close.BorderColor = $script:C.Line; $close.HoverBorderColor = (RGB '#3a3e48'); $close.CornerRadius = 6
    $linkRunning = Test-RaidLinkRunning
    $ok = New-Object SmoothTextButton
    $ok.Text = if ($linkRunning) { 'Stop bot' } else { 'Start bot' }; $ok.Font = $script:F.Semi12; $ok.AutoSize = $false
    $ok.Size = New-Object System.Drawing.Size(84, 30); $ok.Location = New-Object System.Drawing.Point(($wide - 104), ($foot + 12))
    $ok.BackColor = $script:C.Accent; $ok.ForeColor = [System.Drawing.Color]::Black; $ok.CornerRadius = 6; $ok.DialogResult = 'OK'
    $f.Controls.AddRange(@($x, $divFoot, $close, $ok))
    $f.AcceptButton = $ok; $f.CancelButton = $close

    $shade = New-Object System.Windows.Forms.Form
    $shade.FormBorderStyle = 'None'; $shade.StartPosition = 'Manual'; $shade.ShowInTaskbar = $false
    $shade.BackColor = $script:C.Backdrop; $shade.Opacity = 0.72
    $shade.Bounds = $script:form.RectangleToScreen($script:form.ClientRectangle)
    $script:raidGuideDlg = @{ Form = $f; Shade = $shade }
    $shade.Add_Click({ $script:raidGuideDlg.Form.DialogResult = 'Cancel' })
    $area = [System.Windows.Forms.Screen]::FromControl($script:form).WorkingArea
    $f.Location = New-Object System.Drawing.Point(
        [math]::Max($area.Left, [math]::Min($shade.Left + [int](($shade.Width - $f.Width) / 2), $area.Right - $f.Width)),
        [math]::Max($area.Top,  [math]::Min($shade.Top + [int](($shade.Height - $f.Height) / 2), $area.Bottom - $f.Height))
    )
    $f.Add_Shown({ [void][Popup]::EnableWindow($script:raidGuideDlg.Shade.Handle, $true) })
    $start = $false
    try { $shade.Show($script:form); $start = $f.ShowDialog($shade) -eq 'OK' }
    finally { $shade.Close(); $shade.Dispose(); $f.Dispose(); $script:form.Activate() }
    if ($start) { if ($linkRunning) { Stop-RaidLinkWindow } else { Start-RaidLinkWindow } }
}

function Invoke-EditMacroTimer([string]$acctName, [string]$kind) {
    $a = Find-Account $acctName
    if (-not $a) { return }
    if ($kind -eq 'bossrush' -and -not (Test-BossRushEnabled $a)) { return }
    if ($kind -eq 'autofeed' -and (Get-FoodHours $a.Food) -le 0) { return }
    $mins = Show-TimerDialog $acctName $kind
    if ($null -eq $mins) { return }
    $next = Set-ManualBossTimer $acctName $kind ([int]$mins) ([datetime]::UtcNow)
    Save-Config
    Update-BossTimers
    Set-BossUi
    $label = if ($kind -eq 'bossrush') { 'Boss Rush' } else { 'Auto Feed' }
    $what = if ($kind -eq 'bossrush') { 'next run' } else { 'next feed' }
    if ($null -eq $next) {
        Write-Log "$label ($acctName): $what set manually to Due now.$(if (-not $script:Bindings.ContainsKey($acctName)) { ' It starts once this account is launched from the manager.' })"
    } else {
        Write-Log "$label ($acctName): $what set manually to $($next.ToLocalTime().ToString('HH:mm:ss')) (in ${mins}m)."
    }
}

# ---------------------------------------------------------------- Boss Rush UI status
function Wait-Ui($ms) {   # sleeps while keeping the window responsive
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms -and -not $script:Boss.Abort) { Start-Sleep -Milliseconds 50; [System.Windows.Forms.Application]::DoEvents() }
}

function Set-BossUi {
    if ($script:AplSubTab -in 'rewards', 'misc') { $script:lblBoss.Visible = $false; return }
    if ($script:Cfg.MacrosPaused) { $script:lblBoss.Text = 'All macros are paused. Click the Resume icon at the top right to continue.'; $script:lblBoss.ForeColor = $script:C.Amber; $script:lblBoss.Visible = $true; return }
    if (Test-AnyElementalActive) {
        $who = (Get-ActiveElementalNames) -join ', '
        $script:lblBoss.Text = "Paused while Elemental Rush runs ($who)."
        $script:lblBoss.ForeColor = $script:C.Amber; $script:lblBoss.Visible = $true
        return
    }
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
            if (-not $script:IsPreview -and $script:chkPrio.Checked) { try { $p.PriorityClass = 'BelowNormal' } catch { } }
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
        if ($p.MainWindowHandle -ne [IntPtr]::Zero) { $st.Hwnd = [long]$p.MainWindowHandle }   # remembered: Windows can hide the real window of a frozen program
        Update-Frozen $st ([bool]$st.Hwnd -and [Tiler]::IsHung($st.Hwnd)) $now
    }

    # a bound client that stayed open on a disconnect screen, or froze: close it so the rejoin logic below brings it back
    if (-not $script:IsPreview) {
        foreach ($name in @($script:Bindings.Keys)) {
            $b = $script:Bindings[$name]; $st = $script:Logs[$b.Pid]
            $why = Get-CloseReason $st $now
            if ($why) {
                $acct = Find-Account $name
                if ($script:chkRejoin.Checked -and $acct -and $acct.Rejoin) {
                    $st.Killed = $true
                    Write-Log "'$name' $why. Closing the client so it can rejoin."
                    try { Stop-Process -Id $b.Pid -Force -ErrorAction Stop } catch { }
                } elseif (-not $st.Reason -and -not $st.FrozenLogged) {
                    $st.FrozenLogged = $true
                    Write-Log "'$name' $why. Rejoin is off for it, so it stays open."
                }
            }
        }
    }

    # Window creation can precede installer shutdown. Gate both launches and page retries.
    $installing = $false
    if ($script:Pending.Count -or $script:Queue.Count -or $script:StoppedLaunches.Count -or $script:InstallerBusy) {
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

    Update-StoppedLaunches $procs $now $installing

    # bind freshly started clients to the account we just launched
    foreach ($pend in @($script:Pending)) {
        Resolve-PendingWindow $pend   # remember this launch's browser window early, before anything else can open one
        # A windowless process can still be starting. Do not count it as a game or retry over it.
        $age = ($now - $pend.Time).TotalSeconds
        if ($installing) { $pend.SawInstaller = $true }
        $newPlayers = @(Get-NewPlayers $procs $pend)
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
            $script:Bindings[$pend.Name] = @{ Pid = $cand.Id; At = $now; Key = (Get-BossClientKey $cand) }
            # Advance a normal batch on the next tick. Keep the last client's
            # loading time before Boss Rush and the longer installer handoff.
            $gap = if ($script:Queue.Count -and !$pend.SawInstaller -and !$pend.Replaced) { 2 } else { 10 }
            $script:LaunchAfter = $now.AddSeconds($gap)
            if ($script:chkClose.Checked -and $pend.Hwnd) { [void]$script:CloseQueue.Add(@{ Name = $pend.Name; Hwnd = $pend.Hwnd; At = $now.AddSeconds(5) }) }   # short wait so the browser can finish handing off to Roblox
            [void]$script:Pending.Remove($pend)
            Write-Log "'$($pend.Name)' is running (PID $($cand.Id))."
            $script:LastActivity[$pend.Name] = ([datetime]::UtcNow).Ticks
            Sync-BossBinding $pend.Name $cand ([datetime]::UtcNow)
            Save-Config   # keeps the link between account and game, even if the manager does not get to close normally
        } else {
            if ($pend.StableSince) {
                Write-Log "'$($pend.Name)': first window disappeared. Waiting for a replacement."
                $pend.StableSince = $null
                $script:LaunchAfter = $now.AddSeconds(10)
            }
            if ($age -gt 120 -and -not $installing -and $now -ge $script:LaunchAfter) {
                [void]$script:Pending.Remove($pend)
                foreach ($p in $newPlayers) { $script:Strays[$p.Id] = $true }   # a stuck process must not be claimed by a later launch
                $pa = Find-Account $pend.Name
                # Tries is above 0 only for an auto-rejoin: launching by hand resets it.
                if ([int]$script:Tries[$pend.Name] -gt 0 -and $script:chkRejoin.Checked -and $pa -and $pa.Rejoin) {
                    Write-Log "'$($pend.Name)': no stable Roblox window after 2 minutes."
                    # The next try opens its own browser window, so do not let the old ones pile up.
                    if ((Add-Rejoin $pend.Name $now) -and $script:chkClose.Checked -and $pend.Hwnd) { [void]$script:CloseQueue.Add(@{ Name = $pend.Name; Hwnd = $pend.Hwnd; At = $now }) }
                } else { Write-Log "'$($pend.Name)': no stable Roblox window after 2 minutes. Check the browser, then launch this account again." }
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
            if (-not $script:IsPreview) {
                if ($lived -gt 120) { $script:Tries[$name] = 0 }
                $acct = Find-Account $name
                if ($script:chkRejoin.Checked -and $acct -and $acct.Rejoin) { [void](Add-Rejoin $name $now) }
            }
        }
    }

    if (-not $script:IsPreview) {
        # rejoins that are due join the launch queue
        foreach ($name in @($script:Due.Keys)) {
            if ($now -ge $script:Due[$name]) {
                $script:Due.Remove($name)
                $acct = Find-Account $name
                if ($acct -and -not $script:Bindings.ContainsKey($name)) { [void](Add-ToQueue $acct 0) }
            }
        }

        # Do not let a slow launch overlap the next account or claim its client.
        if ($script:Queue.Count -and -not $script:Pending.Count -and -not $script:StoppedLaunches.Count -and -not $installing -and $now -ge $script:LaunchAfter) {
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
    }

    $script:FreeGb = [Skin]::FreeGb()
    $mb = [int](($procs | Measure-Object WorkingSet64 -Sum).Sum / 1MB)
    $script:LastProcCount = $procs.Count
    $script:LastRamMb = $mb

    Update-Telemetry $procs
    Update-PageHeaderCounts

    # clients list
    $sortedProcs = @($procs | Sort-Object { Get-StartTime $_ })
    Sync-ListRows $script:lvClients @(foreach ($p in $sortedProcs) {
        $start = Get-StartTime $p
        $up = if ($start) { $ts = $now - $start; '{0}:{1:00}:{2:00}' -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds } else { '?' }
        $acctName = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $p.Id } | Select-Object -First 1).Key
        $prio = try { [string]$p.PriorityClass } catch { '?' }
        $lg = $script:Logs[$p.Id]
        if ($lg -and $lg.Reason) { $state = "Disconnected: $($lg.Reason)"; $stCol = $script:C.Red } elseif (Test-Hung $lg) { $state = 'Not responding'; $stCol = $script:C.Red } else { $state = 'Running'; $stCol = $script:C.Green }
        @{ Key = "$($p.Id)"; Tag = @{ Pid = $p.Id }; Color = $stCol
           Cells = @("$($p.Id)", $(if ($acctName) { $acctName } else { '-' }), $up, ('{0} MB' -f [int]($p.WorkingSet64 / 1MB)), $prio, $p.MainWindowTitle, $state) }
    })

    if ($script:tilePreview -and -not $script:tilePreview.IsDisposed) {
        $names = @(foreach ($p in $sortedProcs) {
            $n = ($script:Bindings.GetEnumerator() | Where-Object { $_.Value.Pid -eq $p.Id } | Select-Object -First 1).Key
            if ($n) { $n } else { "PID $($p.Id)" }
        })
        $specs = @(foreach ($p in $sortedProcs) {
            $t = [string]$p.MainWindowTitle
            if ($t) { $t } else { 'Default' }
        })
        $script:tilePreview.AccountNames = [string[]]$names
        $script:tilePreview.WindowSpecs = [string[]]$specs
        $script:tilePreview.Invalidate()
    }
    if ($script:lblClientsEmpty -and -not $script:lblClientsEmpty.IsDisposed) {
        $script:lblClientsEmpty.Visible = ($sortedProcs.Count -eq 0)
    }
    Update-ClientActionButtons

    Update-AccountList $procs
    Rebuild-MacroRows $false

    Set-BossUi
    Update-BossTimers
    if (-not $script:IsPreview) {
        Update-ElementalSchedule $procs
        if ($script:Cfg.ActiveMacro -eq 'apl') { Update-BossSchedule $procs }
        Update-AfkSchedule $procs
    }
    Update-MiscStatus
    Update-RaidViewTick
    Update-RaidLinkUi
    if (-not $script:IsPreview) { Update-AutoUpdate $PSScriptRoot }
}

function Update-AccountList($procs = $null) {
    $now = Get-Date
    $saved = if ($script:Saved -and $now -lt $script:Saved.Until) { $script:Saved.Name } else { $null }
    if ($script:lblSaved) {
        $script:lblSaved.Text = if ($saved) { "$saved saved" } else { '' }
        $script:lblSaved.Visible = ($script:ActivePage -eq 'accounts' -and [bool]$saved)
    }
    $dot = [string][char]0x00B7
    $dash = [string][char]0x2014
    $procMap = @{}
    if ($null -ne $procs) {
        foreach ($pr in @($procs)) { if ($pr) { $procMap[[int]$pr.Id] = $pr } }
    }
    Sync-ListRows $script:lvAccts @(foreach ($a in $script:Accounts) {
        $n = $a.Name
        $isRunning = $script:Bindings.ContainsKey($n)
        $isPending = @($script:Pending | Where-Object { $_.Name -eq $n }).Count -gt 0
        $isQueued  = @($script:Queue | Where-Object { $_.Name -eq $n }).Count -gt 0
        $isDue     = $script:Due.ContainsKey($n)
        if ($isRunning) {
            $bPid = [int]$script:Bindings[$n].Pid
            $pr = if ($procMap.ContainsKey($bPid)) { $procMap[$bPid] } else { Get-Process -Id $bPid -ErrorAction SilentlyContinue }
            $ramStr = if ($pr) { "$([int]($pr.WorkingSet64 / 1MB)) MB" } else { "PID $bPid" }
            if (Test-Hung $script:Logs[$bPid]) { $status = 'Not responding'; $col = $script:C.Red }
            else { $status = "Running $dot $ramStr"; $col = $script:C.Green }
        }
        elseif ($isDue) { $s = [int][math]::Max(0, ($script:Due[$n] - $now).TotalSeconds); $status = "Launching in ${s}s"; $col = $script:C.Amber }
        elseif ($isQueued) { $status = 'Queued'; $col = $script:C.Amber }
        elseif ($isPending) {
            $status = if ($script:InstallerBusy) { 'Installer active' } elseif ($script:Pending[0].StableSince) { 'Checking first window...' } else { 'Waiting for client...' }
            $col = $script:C.Amber
        }
        else { $status = 'Stopped'; $col = RGB '#787878' }

        $fpsNum = Get-FpsCap $a.Fps
        $fpsTxt = if ($fpsNum) { "$fpsNum FPS" } else { 'Roblox cap' }
        $fpsDelay = "$fpsTxt $dot $([int]$a.Delay)s"

        $flags = New-Object System.Collections.ArrayList
        if ($a.Rejoin) { [void]$flags.Add('Rejoin') }
        if (Test-NewAccount $a) { [void]$flags.Add('Anti-AFK') }
        if ($a.Mute) { [void]$flags.Add('Muted') }
        $coreTxt = if ($flags.Count) { $flags -join " $dot " } else { $dash }

        $actState = if ($isRunning -or $isDue -or $isQueued -or $isPending) { 'stop' } else { 'play' }

        @{ Key = $n; Tag = $n; Color = $col; ColorCol = 4; New = ($n -eq $saved)
           Cells = @($n, "$($a.Browser) / $($a.Profile)", $fpsDelay, $coreTxt, $status, $actState) }
    })
    if ($script:lblAcctsEmpty -and -not $script:lblAcctsEmpty.IsDisposed) {
        $script:lblAcctsEmpty.Visible = ($script:Accounts.Count -eq 0)
    }
    Update-PageHeaderCounts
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

# What the Pixelmas tab says about one account: its last check and when the next one is.
function Get-PixelmasStatus($a, $utc) {
    $state = $script:PixelmasState[$a.Name]
    $dash = [string][char]0x2014
    if (!(Test-PixelmasEnabled $a)) { return @{ Text = 'Skipped'; Color = $script:C.Muted; Next = 'Off' } }
    if (!$script:Bindings.ContainsKey($a.Name)) { return @{ Text = 'Game not running'; Color = $script:C.Muted; Next = $dash } }
    if (!$script:chkPixelmas.Checked -or $script:Cfg.ActiveMacro -ne 'apl') { return @{ Text = 'Ready'; Color = $script:C.Muted; Next = $dash } }
    if (!$state) { return @{ Text = 'Waiting for its turn'; Color = $script:C.Amber; Next = 'Due' } }
    $min = [int][math]::Ceiling(($state.Next - $utc).TotalMinutes)
    @{ Text = $state.Text.Substring(0, 1).ToUpper() + $state.Text.Substring(1)
       Color = $(if ($state.Code -in 50, 51) { $script:C.Green } else { $script:C.Amber })
       Next = $(if ($min -gt 0) { "in ${min}m" } else { 'Due' }) }
}

function Update-BossTimers {
    $utc = [datetime]::UtcNow
    foreach ($row in @($script:MacroRowControls)) {
        $lbl = $row.TimerLabel
        if (-not $lbl -or $lbl.IsDisposed) { continue }
        $a = Find-Account $row.Name
        if (-not $a) { continue }
        if ($script:AplSubTab -eq 'pixelmas') {
            $st = Get-PixelmasStatus $a $utc
            $txt = $st.Next
            if ($row.Col3.Text -cne $st.Text) { $row.Col3.Text = $st.Text }
            if ($row.Col3.ForeColor.ToArgb() -ne $st.Color.ToArgb()) { $row.Col3.ForeColor = $st.Color; $row.Col3.Invalidate() }
        } elseif ($script:AplSubTab -eq 'bossrush') {
            $ticks = $script:BossNext["account/$($a.Name)"]
            $txt = if (!(Test-BossRushEnabled $a)) { 'Off' }
                   elseif ($ticks -gt $utc.Ticks) { 'in {0}m' -f [int][math]::Ceiling([timespan]::FromTicks($ticks - $utc.Ticks).TotalMinutes) }
                   elseif ($script:chkBoss.Checked -and $script:Cfg.ActiveMacro -eq 'apl') { 'Due' }
                   else { [string][char]0x2014 }
        } else {
            if (!(Get-FoodHours $a.Food)) { $txt = 'Off' }
            else {
                $ticks = $script:BossNext["food/account/$($a.Name)"]
                $txt = if ($ticks -gt $utc.Ticks) { 'in {0}m' -f [int][math]::Ceiling([timespan]::FromTicks($ticks - $utc.Ticks).TotalMinutes) }
                       elseif ($script:chkFood.Checked -and $script:Cfg.ActiveMacro -eq 'apl') { 'Due' }
                       else { [string][char]0x2014 }
            }
        }
        if ($lbl.Text -cne $txt) { $lbl.Text = $txt }
        if ($script:AplSubTab -in 'bossrush', 'autofeed' -and $row.EditBtn -and -not $row.EditBtn.IsDisposed) {
            $editable = if ($script:AplSubTab -eq 'bossrush') { [bool](Test-BossRushEnabled $a) } else { (Get-FoodHours $a.Food) -gt 0 }
            $row.EditBtn.Enabled = $editable
            $tip = if (-not $editable) { '' } elseif ($script:AplSubTab -eq 'bossrush') { 'Edit next run time' } else { 'Edit next feed time' }
            $row.EditBtn.AccessibleName = if ($tip) { $tip } else { 'Timer disabled' }
            if ($script:Tips) { $script:Tips.SetToolTip($row.EditBtn, $tip) }
        }
    }
}

# ---------------------------------------------------------------- UI helpers for sidebar shell
function Update-Telemetry($procs) {
    $n = if ($null -ne $procs) { @($procs).Count } else { [int]$script:LastProcCount }
    if ($script:btnAcctStopAll -and -not $script:btnAcctStopAll.IsDisposed) { $script:btnAcctStopAll.Enabled = ($n -gt 0 -or $script:Queue.Count -gt 0 -or $script:Pending.Count -gt 0 -or $script:Due.Count -gt 0) }
    if ($script:btnClientCloseAll -and -not $script:btnClientCloseAll.IsDisposed) { $script:btnClientCloseAll.Enabled = ($n -gt 0) }
}

function Update-ClientActionButtons {
    if ($script:btnClientClose -and -not $script:btnClientClose.IsDisposed) {
        $script:btnClientClose.Enabled = ($script:lvClients -and $script:lvClients.SelectedItems.Count -gt 0)
    }
}

function Update-PageHeaderCounts {
    $nClients = [int]$script:LastProcCount
    $mb = [int]$script:LastRamMb
    $ramStr = if ($mb -gt 999) { '{0:N1} GB RAM' -f ($mb / 1024.0) } else { "$mb MB RAM" }
    $dot = [string][char]0x00B7
    if ($script:NavButtons.ContainsKey('accounts')) {
        $b = $script:NavButtons['accounts']; $b.BadgeCount = $script:Accounts.Count; $b.Invalidate()
    }
    if ($script:NavButtons.ContainsKey('clients')) {
        $b = $script:NavButtons['clients']; $b.BadgeCount = $nClients; $b.Invalidate()
    }
    if ($script:lblPageCount -and -not $script:lblPageCount.IsDisposed) {
        $script:lblPageCount.Text = switch ($script:ActivePage) {
            'accounts' { "$($script:Accounts.Count) saved" }
            'clients'  { "$nClients active $dot $ramStr" }
            default    { '' }
        }
    }
}

function Update-MacroActiveUi {
    if ($script:sidebarNavHost -and -not $script:sidebarNavHost.IsDisposed) {
        $script:sidebarNavHost.ActiveMacroCount = if ($script:Cfg.ActiveMacro) { 1 } else { 0 }
        $script:sidebarNavHost.Invalidate()
    }
    foreach ($g in $script:MacroGames) {
        $isAct = ($script:Cfg.ActiveMacro -eq $g.Key)
        if ($script:NavButtons.ContainsKey($g.PageId)) {
            $nb = $script:NavButtons[$g.PageId]
            $nb.MacroActive = $isAct; $nb.Invalidate()
        }
    }
    if ($script:btnAplActive -and -not $script:btnAplActive.IsDisposed) {
        $isApl = ($script:Cfg.ActiveMacro -eq 'apl')
        $script:btnAplActive.DotMode = if ($isApl) { 1 } else { 2 }
        $script:btnAplActive.Text = if ($isApl) { 'Active' } else { 'Inactive' }
        $script:btnAplActive.FitWidth()
    }
    Update-MacroSubTabDots
    if ($script:chkBoss -and -not $script:chkBoss.IsDisposed) {
        $script:chkBoss.Dimmed = ($script:Cfg.ActiveMacro -ne 'apl')
        $script:chkBoss.RefreshDim()
    }
    if ($script:chkFood -and -not $script:chkFood.IsDisposed) {
        $script:chkFood.Dimmed = ($script:Cfg.ActiveMacro -ne 'apl')
        $script:chkFood.RefreshDim()
    }
    if ($script:chkPixelmas -and -not $script:chkPixelmas.IsDisposed) {
        $script:chkPixelmas.Dimmed = ($script:Cfg.ActiveMacro -ne 'apl')
        $script:chkPixelmas.RefreshDim()
    }
}

function Update-MacroSubTabDots {
    if ($script:tabBoss -and -not $script:tabBoss.IsDisposed) {
        $script:tabBoss.DotOn = [bool]$script:chkBoss.Checked
        $script:tabBoss.RefreshState()
    }
    if ($script:tabFeed -and -not $script:tabFeed.IsDisposed) {
        $script:tabFeed.DotOn = [bool]$script:chkFood.Checked
        $script:tabFeed.RefreshState()
    }
    if ($script:tabPixelmas -and -not $script:tabPixelmas.IsDisposed) {
        $script:tabPixelmas.DotOn = [bool]$script:chkPixelmas.Checked
        $script:tabPixelmas.RefreshState()
    }
    if ($script:tabRewards -and -not $script:tabRewards.IsDisposed) {
        $script:tabRewards.DotOn = [bool](($script:chkRaidWatch -and $script:chkRaidWatch.Checked) -or (Test-RaidBotActive))
        $script:tabRewards.RefreshState()
    }
    if ($script:tabMisc -and -not $script:tabMisc.IsDisposed) {
        $script:tabMisc.DotOn = [bool](Test-AnyElementalActive)
        $script:tabMisc.RefreshState()
    }
    if ($script:btnStopAllElemental -and -not $script:btnStopAllElemental.IsDisposed) {
        $script:btnStopAllElemental.Enabled = [bool](Test-AnyElementalActive)
    }
}

function Set-ActiveMacro($key) {
    if ($script:Cfg.ActiveMacro -eq $key) {
        $script:Cfg.ActiveMacro = ''
        $script:Boss.Abort = $true
        Write-Log 'Macro paused.'
    } else {
        $script:Cfg.ActiveMacro = $key
        $g = $script:MacroGames | Where-Object { $_.Key -eq $key } | Select-Object -First 1
        Write-Log "Active macro: $(if ($g) { $g.Name } else { $key })."
    }
    Save-Config
    Update-MacroActiveUi
    Update-BossTimers
}

# The icon button in the top-right titlebar. It stops a running worker at once and holds every macro until it is clicked again.
# Timers keep counting, and launching and auto-rejoin are not macros, so they carry on.
function Set-MacrosPaused([bool]$paused) {
    $script:Cfg.MacrosPaused = $paused
    if ($paused) { $script:Boss.Abort = $true }
    else { $script:BossLayout = $null }   # windows may have been moved meanwhile: tile again, which also leaves a few seconds before the mouse is used
    Save-Config
    Write-Log $(if ($paused) { 'All macros paused (Boss Rush, raids, Auto Feed, Pixelmas, Elemental Rush and Anti-AFK).' } else { 'Macros resumed.' })
    Update-PauseUi
    Set-BossUi
}

function Update-PauseUi {
    $b = $script:btnPauseMacros
    if (-not $b -or $b.IsDisposed) { return }
    $paused = [bool]$script:Cfg.MacrosPaused
    $icon = $script:Icons[$(if ($paused) { 'launch' } else { 'pause' })]
    $b.IconData = $icon[0]; $b.IconFilled = [bool]$icon[1]; $b.IconStroke = [single]$icon[2]
    $b.IsPrimary = $false
    $b.Text = ''
    $tip = if ($paused) { 'Unpause all macros' } else { 'Pause all macros' }
    $b.AccessibleName = $tip
    $b.FitWidth(); $b.Invalidate()
    $script:Tips.SetToolTip($b, $tip)
}

$script:RaidLinkUiSig = ''
function Update-RaidLinkUi {
    if (-not $script:IsSnapshot) { Sync-RaidBotErrors }
    $b = $script:btnRaidLink
    if (-not $b -or $b.IsDisposed) { return }
    $ready = if ($script:IsSnapshot) { $true } else { Test-RaidLinkReady }
    $running = if ($script:IsSnapshot) { $true } else { Test-RaidLinkRunning }
    $show = [bool]($ready -or $running)
    $sig = "$show|$running"
    if ($sig -eq $script:RaidLinkUiSig) { return }
    $script:RaidLinkUiSig = $sig
    $b.Visible = $show
    if ($show) {
        $b.DotMode = if ($running) { 1 } else { 0 }
        $b.Text = ''
        $tip = if ($running) { 'Raids go to Telegram. Click to stop (Raid Link)' } else { 'Send raids to Telegram (Raid Link)' }
        $b.AccessibleName = $tip
        $b.FitWidth(); $b.Invalidate()
        $script:Tips.SetToolTip($b, $tip)
    }
}

function Set-ActivePage($pageId) {
    if (-not $script:pages.ContainsKey($pageId)) { return }
    $script:ActivePage = $pageId
    foreach ($k in @($script:NavButtons.Keys)) {
        $b = $script:NavButtons[$k]
        $b.IsActive = ($k -eq $pageId)
        $b.RefreshState()
    }
    foreach ($k in @($script:pages.Keys)) { $script:pages[$k].Visible = ($k -eq $pageId) }
    foreach ($k in @($script:HeaderActions.Keys)) { $script:HeaderActions[$k].Visible = ($k -eq $pageId) }
    $titles = @{
        accounts  = 'Accounts'
        clients   = 'Clients & Windows'
        macro_apl = 'Anime Pixel Legend'
        logs      = 'Log'
        settings  = 'Settings'
    }
    if ($script:lblPageTitle) { $script:lblPageTitle.Text = [string]$titles[$pageId] }
    if ($script:lblSaved) { $script:lblSaved.Visible = ($pageId -eq 'accounts' -and [bool]$script:lblSaved.Text) }
    Update-PageHeaderCounts
    if ($pageId -eq 'macro_apl') {
        if ($script:AplSubTab -eq 'rewards') { Update-RaidRewardsView $true }
        elseif ($script:AplSubTab -eq 'misc') { Rebuild-MiscRows $false; Layout-MiscTable; Update-MiscStatus }
        else { Rebuild-MacroRows $false; Layout-MacroTable; Update-BossTimers }
    }
    if ($pageId -eq 'clients') {
        Update-Screens
        if ($script:pickScreen) { Update-Choice $script:pickScreen }
        if ($script:prevHeadBar) {
            $script:prevHeadBar.ScreenText = if ($script:cmbScreen.SelectedItem) { [string]$script:cmbScreen.SelectedItem } else { '' }
            $script:prevHeadBar.Invalidate()
        }
        Update-ClientActionButtons
    }
    if ($pageId -eq 'settings') { Layout-Settings }
}

function Set-SidebarCollapsed([bool]$collapsed) {
    $script:SidebarCollapsed = $collapsed
    $script:SidebarWidthTgt = if ($collapsed) { 58.0 } else { 228.0 }

    $tip = if ($collapsed) { 'Expand sidebar' } else { 'Collapse sidebar' }
    $script:btnCollapse.AccessibleName = $tip
    if ($script:Tips) {
        $script:Tips.Hide($script:btnCollapse)
        $script:Tips.Active = $false
        $script:Tips.SetToolTip($script:btnCollapse, $tip)
        foreach ($k in @($script:NavButtons.Keys)) {
            $b = $script:NavButtons[$k]
            $script:Tips.SetToolTip($b, $(if ($collapsed) { [string]$b.AccessibleName } else { '' }))
        }
        $script:Tips.Active = $true
    }

    if ($script:sidebarAnim) {
        $script:sidebarAnim.AnimateTo($collapsed)
    }
}

function Layout-SidebarControls {
    if ($script:sidebarAnim) {
        $script:sidebarAnim.ApplyState()
    }
}

function Set-AplSubTab($tab) {
    $script:AplSubTab = $tab
    $isRewards = ($tab -eq 'rewards')
    $isMisc = ($tab -eq 'misc')
    $isMacroTable = (-not $isRewards -and -not $isMisc)
    $script:tabBoss.IsActive = ($tab -eq 'bossrush'); $script:tabFeed.IsActive = ($tab -eq 'autofeed'); $script:tabPixelmas.IsActive = ($tab -eq 'pixelmas'); $script:tabRewards.IsActive = $isRewards; $script:tabMisc.IsActive = $isMisc
    $script:tabBoss.RefreshState(); $script:tabFeed.RefreshState(); $script:tabPixelmas.RefreshState(); $script:tabRewards.RefreshState(); $script:tabMisc.RefreshState()
    $script:chkBoss.Visible = ($tab -eq 'bossrush')
    $script:chkFood.Visible = ($tab -eq 'autofeed')
    $script:chkPixelmas.Visible = ($tab -eq 'pixelmas')
    $script:chkRaidWatch.Visible = $isRewards
    $script:btnStopAllElemental.Visible = $isMisc
    $script:macroTableHeader.Visible = $isMacroTable
    $script:macroRowsHost.Visible = $isMacroTable
    $script:pnlRewards.Visible = $isRewards
    $script:pnlMisc.Visible = $isMisc
    if ($isRewards) {
        $script:lblBoss.Visible = $false
        Update-RaidRewardsView $true
    } elseif ($isMisc) {
        $script:lblBoss.Visible = $false
        Rebuild-MiscRows $true
        Layout-MiscTable
        Update-MiscStatus
    } else {
        Set-BossUi
        Rebuild-MacroRows $true
        Update-BossTimers
    }
}

function Build-MiscPanel {
    $pnl = New-Object System.Windows.Forms.Panel
    $pnl.Dock = 'Fill'; $pnl.BackColor = $script:C.Bg; $pnl.Visible = $false

    $intro = New-Object System.Windows.Forms.Panel
    $intro.Dock = 'Top'; $intro.Height = 102; $intro.BackColor = $script:C.Bg
    $sec = New-Object CrispLabel
    $sec.Text = 'ELEMENTAL RUSH'
    $sec.Font = $script:F.Semi12; $sec.ForeColor = $script:C.FgStrong; $sec.BackColor = $script:C.Bg
    $sec.SetBounds(0, 18, 300, 20); $sec.TextAlign = 'MiddleLeft'
    $sub1 = New-Object CrispLabel
    $sub1.Text = 'Start Elemental Rush in-game, then turn on Auto-retry. Clicks Try Again on Victory or Defeated.'
    $sub1.Font = $script:F.Med12; $sub1.ForeColor = $script:C.HeaderText; $sub1.BackColor = $script:C.Bg
    $sub1.SetBounds(0, 44, 700, 20); $sub1.TextAlign = 'MiddleLeft'; $sub1.AutoEllipsis = $true
    $sub2 = New-Object CrispLabel
    $sub2.Text = 'Stops when out of keys or at the win limit (leaving the popup open). Other macros pause while active.'
    $sub2.Font = $script:F.Med12; $sub2.ForeColor = $script:C.HeaderText; $sub2.BackColor = $script:C.Bg
    $sub2.SetBounds(0, 66, 700, 20); $sub2.TextAlign = 'MiddleLeft'; $sub2.AutoEllipsis = $true
    $intro.Add_Resize({ param($s, $e)
        $nw = [math]::Max(200, $s.ClientSize.Width)
        if ($s.Controls.Count -ge 3) { $s.Controls[1].Width = $nw; $s.Controls[2].Width = $nw }
    })
    $intro.Controls.AddRange(@($sec, $sub1, $sub2))

    $hdr = New-Object BorderPanel
    $hdr.Dock = 'Top'; $hdr.Height = 33; $hdr.BackColor = $script:C.Bg
    $hdr.BottomLine = $script:C.Line
    $script:miscHeaderPanel = $hdr
    $script:miscHeaderLabels = @()
    $hdrTexts = @('Account', 'Auto-retry', 'Stop after', 'Status')
    for ($i = 0; $i -lt 4; $i++) {
        $hl = New-Object CrispLabel
        $hl.Text = $hdrTexts[$i]
        $hl.ForeColor = $script:C.HeaderText; $hl.Font = $script:F.Semi11; $hl.BackColor = $script:C.Bg
        $hl.TextAlign = if ($i -eq 3) { 'MiddleRight' } else { 'MiddleLeft' }
        $hdr.Controls.Add($hl)
        $script:miscHeaderLabels += $hl
    }

    $rows = New-Object VerticalScrollPanel
    $rows.Dock = 'Fill'; $rows.BackColor = $script:C.Bg
    $rows.Add_Resize({ Layout-MiscTable })
    $rows.Add_VisibleChanged({ if ($this.Visible) { Layout-MiscTable } })
    $script:miscRowsHost = $rows

    $pnl.Controls.Add($rows)
    $pnl.Controls.Add($hdr)
    $pnl.Controls.Add($intro)
    return $pnl
}

function Layout-MiscTable {
    if (-not $script:miscRowsHost -or $script:miscRowsHost.IsDisposed -or -not $script:miscRowsHost.Visible) { return }
    $w = [math]::Max(360, $script:miscRowsHost.ClientSize.Width)
    $w1 = [int][math]::Floor($w * 0.24)
    $w2 = [int][math]::Floor($w * 0.14)
    $w3 = [int][math]::Floor($w * 0.24)
    $c2 = $w1; $c3 = $c2 + $w2; $c4 = $c3 + $w3
    $w4 = [math]::Max(100, $w - $c4)
    if ($script:miscHeaderLabels -and $script:miscHeaderLabels.Count -eq 4) {
        $script:miscHeaderLabels[0].SetBounds(0, 0, $w1, 32)
        $script:miscHeaderLabels[1].SetBounds($c2, 0, $w2, 32)
        $script:miscHeaderLabels[2].SetBounds($c3, 0, $w3, 32)
        $script:miscHeaderLabels[3].SetBounds($c4, 0, $w4, 32)
    }
    foreach ($rc in @($script:MiscRowControls)) {
        if (-not $rc.Row -or $rc.Row.IsDisposed) { continue }
        $rc.Row.SetBounds(0, $rc.Row.Top, $w, 39)
        $rc.LblName.SetBounds(0, 0, [math]::Max(10, $w1 - 8), 38)
        $rc.BtnToggle.Location = New-Object System.Drawing.Point(([math]::Max(0, $c2 - 8)), 6)
        $rc.BtnLimit.Location = New-Object System.Drawing.Point(([math]::Max(0, $c3 - 8)), 6)
        $rc.LblStatus.SetBounds($c4, 0, $w4, 38)
    }
}

function Get-ElementalLimitMenuIndex([int]$limit) {
    $idx = [array]::IndexOf($script:ElementalLimitValues, $limit)
    if ($idx -ge 0) { return $idx }
    return ($script:ElementalLimitChoices.Count - 1)
}

function Rebuild-MiscRows([bool]$force) {
    if (-not $script:miscRowsHost -or $script:miscRowsHost.IsDisposed) { return }
    $sig = (@($script:Accounts | ForEach-Object { "$($_.Name):$(Get-ElementalLimit $_.ElementalLimit)" }) -join ',')
    if (-not $force -and $sig -eq $script:MiscListSignature) { return }
    $script:MiscListSignature = $sig

    $hostPnl = $script:miscRowsHost
    $hostPnl.SuspendLayout()
    foreach ($old in @($hostPnl.Controls)) { $old.Dispose() }
    $hostPnl.Controls.Clear()
    $script:MiscRowControls = @()

    $y = 0
    $w = [math]::Max(440, $hostPnl.ClientSize.Width)
    $total = $script:Accounts.Count
    $idx = 0
    foreach ($a in $script:Accounts) {
        $row = New-Object HoverRowPanel
        $row.SetBounds(0, $y, $w, 39)
        $row.BaseColor = $script:C.Bg
        $row.HoverColor = RGB '#101114'
        $row.BorderBottomColor = RGB '#181a1e'
        $row.ShowBottomBorder = ($idx -lt ($total - 1))

        $lblName = New-Object CrispLabel
        $lblName.Font = $script:F.Med12; $lblName.ForeColor = $script:C.Fg
        $lblName.BackColor = $script:C.Bg; $lblName.TextAlign = 'MiddleLeft'; $lblName.AutoEllipsis = $true
        $lblName.UseMnemonic = $false; $lblName.Text = $a.Name

        $btnToggle = New-Object StateToggleButton
        $btnToggle.Font = $script:F.Semi12; $btnToggle.IsOn = (Test-ElementalActive $a.Name); $btnToggle.Size = New-Object System.Drawing.Size(38, 26)
        $btnToggle.Tag = $a.Name
        $btnToggle.AccessibleName = "Auto-retry Elemental Rush for $($a.Name)"
        $btnToggle.Add_Click({ param($s, $e)
            $nm = [string]$s.Tag
            $nextOn = -not (Test-ElementalActive $nm)
            Set-ElementalEnabled $nm $nextOn
            $s.IsOn = $nextOn; $s.Invalidate()
            $procsNow = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
            Sync-ElementalWatch $procsNow
            Update-MacroSubTabDots
            Update-MiscStatus
            Set-BossUi
            Write-Log "Elemental Rush ($nm): $(if ($nextOn) { 'enabled. Other macros paused while active.' } else { 'stopped.' })"
        })

        $lim = Get-ElementalLimit $a.ElementalLimit
        $btnLim = New-ChoiceButton @{
            Items = $script:ElementalLimitChoices; Index = (Get-ElementalLimitMenuIndex $lim); AccountName = $a.Name; Field = 'ElementalLimit'
            OnPick = { param($btn, $pickIdx)
                $acct = Find-Account $btn.Tag.AccountName
                if (-not $acct) { return }
                if ($pickIdx -lt $script:ElementalLimitValues.Count) {
                    $newLim = [int]$script:ElementalLimitValues[$pickIdx]
                } else {
                    $custom = Show-ElementalLimitDialog $acct.Name
                    if ($null -eq $custom) { return }
                    $newLim = [int]$custom
                }
                $acct.ElementalLimit = $newLim
                $btn.Tag.Index = Get-ElementalLimitMenuIndex $newLim
                $btn.Text = Format-ElementalLimit $newLim
                $btn.FitWidth(); $btn.Invalidate()
                Save-Config
                Update-MiscStatus
                $script:MiscListSignature = ''
            }
        } $false
        $btnLim.Text = Format-ElementalLimit $lim
        $btnLim.FitWidth()
        $btnLim.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })

        $lblStatus = New-Object CrispLabel
        $lblStatus.Font = $script:F.Reg12; $lblStatus.ForeColor = $script:C.Muted
        $lblStatus.BackColor = $script:C.Bg; $lblStatus.TextAlign = 'MiddleRight'; $lblStatus.AutoEllipsis = $true
        $lblStatus.Text = 'Off'

        $row.Controls.AddRange(@($lblName, $btnToggle, $btnLim, $lblStatus))
        $row.BindHover($lblName); $row.BindHover($btnToggle); $row.BindHover($btnLim); $row.BindHover($lblStatus)
        $script:MiscRowControls += @{ Name = $a.Name; Row = $row; LblName = $lblName; BtnToggle = $btnToggle; BtnLimit = $btnLim; LblStatus = $lblStatus }
        $hostPnl.Controls.Add($row)
        $y += 39
        $idx++
    }
    if ($total -eq 0) {
        $empty = New-Object CrispLabel
        $empty.BackColor = $script:C.Bg; $empty.ForeColor = $script:C.Dim; $empty.Font = $script:F.Reg12
        $empty.Text = 'No saved accounts.'
        $empty.SetBounds(0, 24, $w, 28); $empty.TextAlign = 'MiddleCenter'
        $hostPnl.Controls.Add($empty)
    }
    $hostPnl.ResumeLayout()
    Layout-MiscTable
    Update-MiscStatus
}

function Update-MiscStatus {
    if (-not $script:MiscRowControls -or -not $script:MiscRowControls.Count) { return }
    foreach ($rc in @($script:MiscRowControls)) {
        if (-not $rc.Row -or $rc.Row.IsDisposed) { continue }
        $nm = $rc.Name
        $on = Test-ElementalActive $nm
        if ($rc.BtnToggle -and -not $rc.BtnToggle.IsDisposed -and $rc.BtnToggle.IsOn -ne $on) {
            $rc.BtnToggle.IsOn = $on; $rc.BtnToggle.Invalidate()
        }
        $st = Get-ElementalState $nm
        $txt = if ($on -and $script:Cfg.MacrosPaused) { 'Paused (all macros paused)' }
               elseif ($on -and -not $script:ElementalWatchReady) { 'Watcher unavailable' }
               elseif ($on -and -not $script:Bindings.ContainsKey($nm)) { 'Game not running' }
               else { [string]$st.Status }
        $col = if ($on -and $script:Cfg.MacrosPaused) { $script:C.Amber }
               elseif ($on -and -not $script:ElementalWatchReady) { $script:C.Red }
               elseif ($on -and -not $script:Bindings.ContainsKey($nm)) { $script:C.Muted }
               else {
                   switch ($st.Color) {
                       'green' { $script:C.Green }
                       'amber' { $script:C.Amber }
                       'red'   { $script:C.Red }
                       default { $script:C.Muted }
                   }
               }
        if ($rc.LblStatus.Text -cne $txt) { $rc.LblStatus.Text = $txt }
        if ($rc.LblStatus.ForeColor.ToArgb() -ne $col.ToArgb()) { $rc.LblStatus.ForeColor = $col; $rc.LblStatus.Invalidate() }
    }
}

function Layout-MacroTable {
    if ($script:macroLayout) { $script:macroLayout.Apply() }
}

function Layout-Settings {
    if ($script:sHost -and -not $script:sHost.IsDisposed) { $script:sHost.ApplyLayout() }
}

function Rebuild-MacroRows([bool]$force) {
    if (-not $script:macroRowsHost -or $script:macroRowsHost.IsDisposed) { return }
    $sig = "$($script:AplSubTab)|" + (@($script:Accounts | ForEach-Object { "$($_.Name):$($_.BossRush):$($_.Raid):$($_.Food):$($_.FoodType):$($_.Pixelmas)" }) -join ',')
    if (-not $force -and $sig -eq $script:MacroListSignature) { return }
    $script:MacroListSignature = $sig

    $isBoss = ($script:AplSubTab -eq 'bossrush')
    $isPixelmas = ($script:AplSubTab -eq 'pixelmas')
    $hdrTexts = if ($isBoss) { @('Account', 'Include', 'After Boss Rush (solo, Abyss)', 'Next run') }
                elseif ($isPixelmas) { @('Account', 'Include', 'Status', 'Next check') }
                else { @('Account', 'Food item', 'Fill up to', 'Next feed') }
    for ($i = 0; $i -lt 4; $i++) { $script:macroHeaderLabels[$i].Text = $hdrTexts[$i] }

    $hostPnl = $script:macroRowsHost
    $hostPnl.SuspendLayout()
    foreach ($old in @($hostPnl.Controls)) { $old.Dispose() }
    $hostPnl.Controls.Clear()
    $script:MacroRowControls = @()
    $macroEntryList = New-Object System.Collections.Generic.List[MacroRowEntry]

    $y = 0
    $w = [math]::Max(440, $hostPnl.ClientSize.Width)
    $totalAccts = $script:Accounts.Count
    $rowIdx = 0
    foreach ($a in $script:Accounts) {
        $row = New-Object HoverRowPanel
        $row.SetBounds(0, $y, $w, 39)
        $row.BaseColor = $script:C.Bg
        $row.HoverColor = RGB '#101114'
        $row.BorderBottomColor = RGB '#181a1e'
        $row.ShowBottomBorder = ($rowIdx -lt ($totalAccts - 1))

        $lblName = New-Object CrispLabel
        $lblName.Font = $script:F.Med12; $lblName.ForeColor = $script:C.Fg
        $lblName.BackColor = $script:C.Bg; $lblName.TextAlign = 'MiddleLeft'; $lblName.AutoEllipsis = $true
        $lblName.UseMnemonic = $false; $lblName.Text = $a.Name

        $lblTimer = New-Object CrispLabel
        $lblTimer.Font = $script:F.Reg12; $lblTimer.ForeColor = $script:C.Muted
        $lblTimer.BackColor = $script:C.Bg; $lblTimer.TextAlign = 'MiddleRight'
        $lblTimer.Text = [string][char]0x2014

        $timerEditKind = if ($isBoss) { 'bossrush' } elseif (-not $isPixelmas) { 'autofeed' } else { $null }
        $btnEdit = $null
        if ($timerEditKind) {
            $editTag = @{ Name = $a.Name; Kind = $timerEditKind }
            $row.Tag = $editTag
            $lblName.Tag = $editTag
            $lblTimer.Tag = $editTag
            $dblHandler = { param($s, $e) if ($s.Tag) { Invoke-EditMacroTimer ([string]$s.Tag.Name) ([string]$s.Tag.Kind) } }
            $row.Add_DoubleClick($dblHandler)
            $lblName.Add_DoubleClick($dblHandler)
            $lblTimer.Add_DoubleClick($dblHandler)

            $btnEdit = New-GhostBtn '' 'edit' $false $false
            $btnEdit.IconSize = 14; $btnEdit.TabStop = $false; $btnEdit.Margin = New-Object System.Windows.Forms.Padding(0)
            $btnEdit.Tag = $editTag
            $btnEdit.Add_Click({ param($s, $e) Invoke-EditMacroTimer ([string]$s.Tag.Name) ([string]$s.Tag.Kind) })
        }

        if ($isBoss) {
            $enabled = Test-BossRushEnabled $a
            $btnInc = New-Object StateToggleButton
            $btnInc.Font = $script:F.Semi12; $btnInc.IsOn = $enabled; $btnInc.Size = New-Object System.Drawing.Size(38, 26)
            $btnInc.Tag = $a.Name
            $btnInc.AccessibleName = "Include $($a.Name) in Boss Rush"

            $raidIdx = Get-RaidIndex $a.Raid
            $btnRaid = New-ChoiceButton @{
                Items = $script:RaidChoices; Index = $raidIdx; AccountName = $a.Name; Field = 'Raid'
                OnPick = { param($btn, $idx)
                    $acct = Find-Account $btn.Tag.AccountName
                    if ($acct) { $acct.Raid = $idx; Save-Config; $script:MacroListSignature = '' }
                }
            } $false
            $btnRaid.Enabled = $enabled
            $btnEdit.Enabled = $enabled
            Update-Choice $btnRaid
            $btnRaid.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })

            $btnInc.Add_Click({ param($s, $e)
                $acct = Find-Account ([string]$s.Tag)
                if (-not $acct) { return }
                $acct.BossRush = -not (Test-BossRushEnabled $acct)
                $s.IsOn = [bool]$acct.BossRush; $s.Invalidate()
                foreach ($rc in @($script:MacroRowControls)) {
                    if ($rc.Name -eq $acct.Name -and $rc.Col3) { $rc.Col3.Enabled = [bool]$acct.BossRush; $rc.Col3.Invalidate() }
                }
                Save-Config; Set-BossUi; Update-BossTimers
                $script:MacroListSignature = ''
            })

            $row.Controls.AddRange(@($lblName, $btnInc, $btnRaid, $lblTimer, $btnEdit))
            $row.BindHover($lblName); $row.BindHover($btnInc); $row.BindHover($btnRaid); $row.BindHover($lblTimer); $row.BindHover($btnEdit)
            $script:MacroRowControls += @{ Name = $a.Name; Row = $row; LblName = $lblName; Col2 = $btnInc; Col3 = $btnRaid; TimerLabel = $lblTimer; EditBtn = $btnEdit }
            $me = New-Object MacroRowEntry
            $me.Row = $row; $me.LblName = $lblName; $me.Col2 = $btnInc; $me.Col3 = $btnRaid; $me.TimerLabel = $lblTimer; $me.EditBtn = $btnEdit
            $macroEntryList.Add($me)
        } elseif ($isPixelmas) {
            $btnInc = New-Object StateToggleButton
            $btnInc.Font = $script:F.Semi12; $btnInc.IsOn = Test-PixelmasEnabled $a; $btnInc.Size = New-Object System.Drawing.Size(38, 26)
            $btnInc.Tag = $a.Name
            $btnInc.AccessibleName = "Include $($a.Name) in Pixelmas"
            $btnInc.Add_Click({ param($s, $e)
                $acct = Find-Account ([string]$s.Tag)
                if (-not $acct) { return }
                $acct.Pixelmas = -not (Test-PixelmasEnabled $acct)
                $s.IsOn = [bool]$acct.Pixelmas; $s.Invalidate()
                Save-Config; Update-BossTimers
            })

            $lblState = New-Object CrispLabel
            $lblState.Font = $script:F.Reg12; $lblState.ForeColor = $script:C.Muted; $lblState.BackColor = $script:C.Bg
            $lblState.TextAlign = 'MiddleLeft'; $lblState.AutoEllipsis = $true

            $row.Controls.AddRange(@($lblName, $btnInc, $lblState, $lblTimer))
            $row.BindHover($lblName); $row.BindHover($btnInc); $row.BindHover($lblState); $row.BindHover($lblTimer)
            $script:MacroRowControls += @{ Name = $a.Name; Row = $row; LblName = $lblName; Col2 = $btnInc; Col3 = $lblState; TimerLabel = $lblTimer }
            $me = New-Object MacroRowEntry
            $me.Row = $row; $me.LblName = $lblName; $me.Col2 = $btnInc; $me.Col3 = $lblState; $me.TimerLabel = $lblTimer
            $macroEntryList.Add($me)
        } else {
            $foodIdx = (Get-FoodType $a.FoodType) - 1
            $btnFood = New-ChoiceButton @{
                Items = $script:FoodChoices; Index = $foodIdx; AccountName = $a.Name; Field = 'FoodType'
                OnPick = { param($btn, $idx)
                    $acct = Find-Account $btn.Tag.AccountName
                    if ($acct) {
                        $acct.FoodType = $idx + 1
                        $script:BossNext.Remove("food/account/$($acct.Name)")
                        Save-Config; Update-BossTimers; $script:MacroListSignature = ''
                    }
                }
            } $false
            Update-Choice $btnFood
            $btnFood.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })

            $hrsChoices = @('Off', '1 hour', '2 hours', '3 hours', '4 hours', '5 hours')
            $hrsIdx = Get-FoodHours $a.Food
            $btnHrs = New-ChoiceButton @{
                Items = $hrsChoices; Index = $hrsIdx; AccountName = $a.Name; Field = 'Food'
                OnPick = { param($btn, $idx)
                    $acct = Find-Account $btn.Tag.AccountName
                    if ($acct) {
                        $acct.Food = $idx
                        $script:BossNext.Remove("food/account/$($acct.Name)")
                        Save-Config; Update-BossTimers; $script:MacroListSignature = ''
                    }
                }
            } $false
            $btnHrs.Enabled = $true
            $btnEdit.Enabled = ($hrsIdx -gt 0)
            Update-Choice $btnHrs
            $btnHrs.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })

            $row.Controls.AddRange(@($lblName, $btnFood, $btnHrs, $lblTimer, $btnEdit))
            $row.BindHover($lblName); $row.BindHover($btnFood); $row.BindHover($btnHrs); $row.BindHover($lblTimer); $row.BindHover($btnEdit)
            $script:MacroRowControls += @{ Name = $a.Name; Row = $row; LblName = $lblName; Col2 = $btnFood; Col3 = $btnHrs; TimerLabel = $lblTimer; EditBtn = $btnEdit }
            $me = New-Object MacroRowEntry
            $me.Row = $row; $me.LblName = $lblName; $me.Col2 = $btnFood; $me.Col3 = $btnHrs; $me.TimerLabel = $lblTimer; $me.EditBtn = $btnEdit
            $macroEntryList.Add($me)
        }
        $hostPnl.Controls.Add($row)
        $y += 39
        $rowIdx++
    }
    if ($script:Accounts.Count -eq 0) {
        $empty = New-Object CrispLabel
        $empty.BackColor = $script:C.Bg; $empty.ForeColor = $script:C.Dim; $empty.Font = $script:F.Reg12
        $empty.Text = 'No saved accounts.'
        $empty.SetBounds(0, 24, $w, 28); $empty.TextAlign = 'MiddleCenter'
        $hostPnl.Controls.Add($empty)
    }
    if ($script:macroLayout) {
        $script:macroLayout.IsBossRush = ($isBoss -or $isPixelmas)
        $script:macroLayout.TextCol3 = $isPixelmas
        $script:macroLayout.Rows = $macroEntryList.ToArray()
    }
    $hostPnl.ResumeLayout()
    Layout-MacroTable
}

function Invoke-EditAccount($a) {
    if (-not $a) { return }
    $r = Show-AccountDialog $a
    if (-not $r) { return }
    $old = $a.Name
    if ($a.Food -ne $r.Food -or $a.FoodType -ne $r.FoodType) { $script:BossNext.Remove("food/account/$old") }
    if ($a.Fps -ne $r.Fps -and $script:Bindings.ContainsKey($old)) { Write-Log "'$($r.Name)': the new Max FPS applies the next time it launches." }
    if ([bool]$a.Mute -ne $r.Mute -and $script:Bindings.ContainsKey($old)) { Write-Log "'$($r.Name)': the new mute setting applies the next time it launches." }
    foreach ($k in 'Name', 'Browser', 'Profile', 'Url', 'Rejoin', 'Delay', 'BossRush', 'NewAccount', 'Raid', 'Food', 'FoodType', 'Fps', 'Mute', 'Pixelmas', 'ElementalLimit') { $a[$k] = $r[$k] }
    if ($old -ne $r.Name) {
        foreach ($tbl in $script:Bindings, $script:Due, $script:Tries, $script:LastActivity, $script:AfkRetryAt, $script:PixelmasState, $script:ElementalActive, $script:ElementalState) { if ($tbl.ContainsKey($old)) { $tbl[$r.Name] = $tbl[$old]; $tbl.Remove($old) } }
        foreach ($kind in 'account/', 'raid/account/', 'food/account/') {
            if ($script:BossNext.ContainsKey("$kind$old")) { $script:BossNext["$kind$($r.Name)"] = $script:BossNext["$kind$old"]; $script:BossNext.Remove("$kind$old") }
        }
        foreach ($p in @($script:Pending) + @($script:StoppedLaunches)) { if ($p.Name -eq $old) { $p.Name = $r.Name } }
        foreach ($q in $script:Queue) { if ($q.Name -eq $old) { $q.Name = $r.Name } }
    }
    Save-Config
    Set-Saved $r.Name
    Rebuild-MacroRows $true
}

function Invoke-DuplicateAccount($a) {
    if (-not $a) { return }
    $copy = @{}; foreach ($k in 'Name', 'Browser', 'Profile', 'Url', 'Rejoin', 'Delay', 'BossRush', 'NewAccount', 'Raid', 'Food', 'FoodType', 'Fps', 'Mute', 'ElementalLimit') { $copy[$k] = $a[$k] }
    $base = "$($a.Name) copy"; $n = $base; $i = 2
    while (Find-Account $n) { $n = "$base $i"; $i++ }
    $copy.Name = $n
    $r = Show-AccountDialog $copy
    if ($r) { $r.Pixelmas = Test-PixelmasEnabled $a; [void]$script:Accounts.Add($r); Save-Config; Set-Saved $r.Name; Rebuild-MacroRows $true; Write-Log "Added account '$($r.Name)' (copy of '$($a.Name)')." }
}

function Invoke-RemoveAccounts($names) {
    $names = @($names | Where-Object { $_ })
    if (-not $names.Count) { return }
    $msg = if ($names.Count -eq 1) { "Remove account '$($names[0])'?`n`nIts settings are deleted, and its game is closed if it is running." }
    else { "Remove these $($names.Count) accounts?`n`n$($names -join ', ')`n`nTheir settings are deleted, and their games are closed if they are running." }
    $ans = [System.Windows.Forms.MessageBox]::Show($msg, 'Multi Roblox', 'YesNo', 'Question', 'Button2')
    if ($ans -ne 'Yes') { return }
    foreach ($n in $names) {
        Stop-AccountClient $n
        foreach ($tbl in $script:Tries, $script:LastActivity, $script:AfkRetryAt, $script:PixelmasState, $script:ElementalActive, $script:ElementalState) { $tbl.Remove($n) }
        foreach ($kind in 'account/', 'raid/account/', 'food/account/') { $script:BossNext.Remove("$kind$n") }
        $a = Find-Account $n; if ($a) { $script:Accounts.Remove($a) }
    }
    Save-Config
    Update-AccountList
    Rebuild-MacroRows $true
}

function Invoke-AccountRowAction([int]$rowIdx, [string]$action) {
    if ($rowIdx -lt 0 -or $rowIdx -ge $script:lvAccts.Items.Count) { return }
    $name = $script:lvAccts.Items[$rowIdx].Name
    $a = Find-Account $name
    if (-not $a) { return }
    if ($action -eq 'toggle') {
        $active = $script:Bindings.ContainsKey($a.Name) -or $script:Due.ContainsKey($a.Name) -or
                  @($script:Queue | Where-Object { $_.Name -eq $a.Name }).Count -gt 0 -or
                  @($script:Pending | Where-Object { $_.Name -eq $a.Name }).Count -gt 0
        if ($active) { Stop-AccountClient $a.Name }
        else {
            if (-not (Assert-Lock $true)) { return }
            $script:Tries[$a.Name] = 0
            [void](Add-ToQueue $a 0)
        }
        Update-AccountList
    } elseif ($action -eq 'edit') {
        Invoke-EditAccount $a
    } elseif ($action -eq 'more') {
        $script:MoreMenuAccount = $a.Name
        $rect = [Skin]::GetActionScreenRect($script:lvAccts, $rowIdx, 2)
        $labels = [string[]]@('Duplicate', $(if ($a.Mute) { 'Unmute' } else { 'Mute' }), 'Delete')
        $icons = [string[]]@($script:Icons['duplicate'][0], $script:Icons['mute'][0], $script:Icons['remove'][0])
        $danger = [bool[]]@($false, $false, $true)
        $onPick = [Action[int]]{ param($idx)
            $acct = Find-Account $script:MoreMenuAccount
            if (-not $acct) { return }
            if ($idx -eq 0) { Invoke-DuplicateAccount $acct }
            elseif ($idx -eq 1) {
                $acct.Mute = -not [bool]$acct.Mute; Save-Config; Update-AccountList
                Write-Log "$(if ($acct.Mute) { 'Muted' } else { 'Unmuted' }) from the next launch: $($acct.Name)."
            }
            elseif ($idx -eq 2) { Invoke-RemoveAccounts @($acct.Name) }
        }
        [DarkActionMenuPopup]::ShowAt($script:lvAccts, $rect, $labels, $icons, $danger, 144, $script:F.Semi12, $onPick)
    }
}

function New-GhostBtn($text, $icon, $primary = $false, $danger = $false) {
    $b = New-Object GhostActionButton
    $b.Text = $text; $b.Font = $script:F.Med12; $b.Height = 26
    $b.IsPrimary = $primary; $b.IsDanger = $danger
    if ($icon -and $script:Icons.ContainsKey($icon)) {
        $ic = $script:Icons[$icon]
        $b.IconData = $ic[0]; $b.IconFilled = [bool]$ic[1]
        if ($ic.Count -ge 3) { $b.IconStroke = [single]$ic[2] }
        if ($icon -eq 'stop') { $b.IconSize = 12 }
    }
    $b.Margin = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)
    $b.FitWidth()
    $b
}

# ---------------------------------------------------------------- build the window
function Build-Form {
    $form = New-Object DarkChromeForm
    $script:form = $form
    $script:WindowTitle = if ($script:IsPreview) { 'Multi Roblox Manager (Dev Preview)' } else { 'Multi Roblox Manager' }
    $form.Text = $script:WindowTitle; $form.StartPosition = 'CenterScreen'; $form.Size = New-Object System.Drawing.Size(1176, 688)
    $form.MinimumSize = New-Object System.Drawing.Size(976, 588); $form.BackColor = $script:C.Bg; $form.ForeColor = $script:C.Fg; $form.Font = $script:F.Reg12
    $script:AppIcon = New-AppIcon; $form.Icon = $script:AppIcon
    $script:LastProcCount = 0; $script:LastRamMb = 0

    # Body container (filled below the 36px titlebar)
    $shell = New-Object System.Windows.Forms.Panel
    $shell.Dock = 'Fill'; $shell.BackColor = $script:C.Bg
    $form.Controls.Add($shell)

    # Custom dark titlebar (36px, native WM_NCCALCSIZE drag/snap/resize, crisp vector 16x16 white M badge)
    $titleBar = New-Object TitleDragPanel
    $titleBar.Dock = 'Top'; $titleBar.Height = 36; $titleBar.BackColor = [System.Drawing.Color]::Black
    $titleBar.Add_Resize({ param($s, $e) $s.Invalidate() })
    $titleBar.Add_Paint({ param($s, $e)
        $pen = New-Object System.Drawing.Pen (RGB '#161616')
        $e.Graphics.DrawLine($pen, 0, ($s.Height - 1), $s.Width, ($s.Height - 1))
        $pen.Dispose()
    })
    $titleLeft = New-Object TitleDragPanel
    $titleLeft.Dock = 'Fill'; $titleLeft.BackColor = [System.Drawing.Color]::Black
    $titleLeft.Add_Paint({ param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = 'AntiAlias'
        $br = New-Object System.Drawing.SolidBrush $script:C.Accent
        $g.FillEllipse($br, 14, 10, 16, 16)
        $br.Dispose()
        [Skin]::DrawText($g, 'M', $script:F.Bold10, (New-Object System.Drawing.Rectangle(14, 10, 16, 16)), [System.Drawing.Color]::Black, [System.Drawing.ContentAlignment]::MiddleCenter, $false)
        [Skin]::DrawText($g, $script:WindowTitle, $script:F.Semi12, (New-Object System.Drawing.Rectangle(40, 0, 300, ($s.Height - 1))), $script:C.Fg, [System.Drawing.Color]::Black, [System.Drawing.ContentAlignment]::MiddleLeft, $false)
    })

    $titleRight = New-Flow; $titleRight.Dock = 'Right'; $titleRight.AutoSize = $true; $titleRight.AutoSizeMode = 'GrowAndShrink'
    $titleRight.BackColor = [System.Drawing.Color]::Black
    $script:btnInstallUpdate = New-UpdateButton
    $script:btnInstallUpdate.Add_Click({ Invoke-ManualUpdate $PSScriptRoot })
    $btnMin = New-CaptionButton 'min' 'Minimize'
    $script:btnMax = New-CaptionButton 'max' 'Maximize'
    $btnCls = New-CaptionButton 'close' 'Close'
    $btnMin.Add_Click({ $script:form.NativeMinimize() })
    $script:btnMax.Add_Click({ $script:form.ToggleMaximize() })
    $btnCls.Add_Click({ $script:form.Close() })
    $form.Add_Resize({ if ($script:btnMax) { $script:btnMax.IsMaximized = ($script:form.WindowState -eq 'Maximized'); $script:btnMax.Invalidate() } })
    $form.Add_SizeChanged({ if ($script:btnMax) { $script:btnMax.IsMaximized = ($script:form.WindowState -eq 'Maximized'); $script:btnMax.Invalidate() } })
    $script:btnRaidLink = New-GhostBtn '' 'telegram'
    $script:btnRaidLink.IconSize = 13
    $script:btnRaidLink.TabStop = $false
    $script:btnRaidLink.Margin = New-Object System.Windows.Forms.Padding(0, 5, 4, 0)
    $script:btnRaidLink.Visible = $false
    $script:btnRaidLink.Add_Click({ Switch-RaidLinkWindow })
    Update-RaidLinkUi
    $script:btnPauseMacros = New-GhostBtn '' 'pause'
    $script:btnPauseMacros.IconSize = 12
    $script:btnPauseMacros.TabStop = $false
    $script:btnPauseMacros.Margin = New-Object System.Windows.Forms.Padding(0, 5, 6, 0)
    $script:btnPauseMacros.Add_Click({ Set-MacrosPaused (-not $script:Cfg.MacrosPaused) })
    Update-PauseUi
    $titleRight.Controls.AddRange(@($script:btnInstallUpdate, $script:btnRaidLink, $script:btnPauseMacros, $btnMin, $script:btnMax, $btnCls))
    $titleBar.Controls.Add($titleLeft); $titleBar.Controls.Add($titleRight)
    $form.Controls.Add($titleBar)

    # ---------------- RIGHT WORKSPACE ----------------
    $workspace = New-Object System.Windows.Forms.Panel
    $workspace.Dock = 'Fill'; $workspace.BackColor = $script:C.Bg
    $shell.Controls.Add($workspace)

    # Borderless pure-black top header (48px, NO grey box contrast, NO dividing line)
    $topBar = New-Object System.Windows.Forms.Panel
    $topBar.Dock = 'Top'; $topBar.Height = 48; $topBar.BackColor = $script:C.Bg
    $topBar.Padding = New-Object System.Windows.Forms.Padding(24, 0, 24, 0)

    $topLeft = New-Object System.Windows.Forms.FlowLayoutPanel
    $topLeft.Dock = 'Left'; $topLeft.AutoSize = $true; $topLeft.WrapContents = $false; $topLeft.BackColor = $script:C.Bg
    $topLeft.Padding = New-Object System.Windows.Forms.Padding(0, 13, 0, 0)
    $script:lblPageTitle = New-Object CrispLabel
    $script:lblPageTitle.AutoFit = $true; $script:lblPageTitle.BackColor = $script:C.Bg; $script:lblPageTitle.ForeColor = $script:C.FgStrong
    $script:lblPageTitle.Font = $script:F.Semi14; $script:lblPageTitle.Height = 24; $script:lblPageTitle.Text = 'Accounts'
    $script:lblPageTitle.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:lblPageCount = New-Object CrispLabel
    $script:lblPageCount.AutoFit = $true; $script:lblPageCount.BackColor = $script:C.Bg; $script:lblPageCount.ForeColor = $script:C.Dim
    $script:lblPageCount.Font = $script:F.Reg12; $script:lblPageCount.Height = 22; $script:lblPageCount.Text = '0 saved'
    $script:lblPageCount.Margin = New-Object System.Windows.Forms.Padding(0, 2, 4, 0)
    $script:lblSaved = New-Object CrispLabel
    $script:lblSaved.AutoFit = $true; $script:lblSaved.BackColor = $script:C.Bg; $script:lblSaved.ForeColor = $script:C.Green
    $script:lblSaved.Font = $script:F.Semi12; $script:lblSaved.Height = 22; $script:lblSaved.Text = ''
    $script:lblSaved.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 0); $script:lblSaved.Visible = $false
    $topLeft.Controls.AddRange(@($script:lblPageTitle, $script:lblPageCount, $script:lblSaved))
    $topBar.Controls.Add($topLeft)

    function New-HeaderRight {
        $p = New-Object System.Windows.Forms.FlowLayoutPanel
        $p.Dock = 'Right'; $p.AutoSize = $true; $p.AutoSizeMode = 'GrowAndShrink'; $p.WrapContents = $false
        $p.BackColor = $script:C.Bg; $p.Padding = New-Object System.Windows.Forms.Padding(0, 11, 0, 0); $p.Visible = $false
        $p
    }

    # Accounts header actions
    $hdrAccts = New-HeaderRight
    $bAdd = New-GhostBtn 'Add account' 'add' $false $false
    $script:btnAcctStopAll = New-GhostBtn 'Stop all' 'stop' $false $false; $script:btnAcctStopAll.Enabled = $false
    $bLaunchAll = New-GhostBtn 'Launch all' 'launch-all' $true $false
    $bLaunchAll.Margin = New-Object System.Windows.Forms.Padding(10, 0, 0, 0)
    $hdrAccts.Controls.AddRange(@($bAdd, $script:btnAcctStopAll, $bLaunchAll))

    # Clients header actions
    $hdrClients = New-HeaderRight
    $script:cmbScreen = New-Object System.Windows.Forms.ComboBox; $script:cmbScreen.DropDownStyle = 'DropDownList'
    Update-Screens
    $script:pickScreen = New-ChoiceButton @{
        Combo = $script:cmbScreen
        OnPick = { param($btn, $idx)
            if ($script:prevHeadBar) {
                $script:prevHeadBar.ScreenText = if ($script:cmbScreen.SelectedItem) { [string]$script:cmbScreen.SelectedItem } else { '' }
                $script:prevHeadBar.Invalidate()
            }
        }
    } $false
    $script:pickScreen.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
    Update-Choice $script:pickScreen
    $script:pickScreen.Add_Click({ param($s, $e)
        Update-Screens; Update-Choice $s
        Show-DarkMenu $s @($s.Tag.Combo.Items) $s.Tag.Combo.SelectedIndex
    })
    $bTile = New-GhostBtn 'Tile' 'tile' $false $false
    $script:btnClientClose = New-GhostBtn 'Close' $null $false $false; $script:btnClientClose.Enabled = $false
    $script:btnClientCloseAll = New-GhostBtn 'Close all' $null $false $true; $script:btnClientCloseAll.Enabled = $false
    $hdrClients.Controls.AddRange(@($script:pickScreen, $bTile, $script:btnClientClose, $script:btnClientCloseAll))

    # Macro APL header actions
    $hdrApl = New-HeaderRight
    # Faint on purpose: only somebody who looks for the raid bot needs it
    $bRaidGuide = New-IconButton 'help' 'Raid rewards on Telegram: how to set it up'
    $bRaidGuide.Size = New-Object System.Drawing.Size(26, 26); $bRaidGuide.Margin = New-Object System.Windows.Forms.Padding(0)
    $bRaidGuide.ForeColor = RGB '#4a4e56'
    $bRaidGuide.Add_Click({ Show-RaidGuide })
    $hdrApl.Controls.Add($bRaidGuide)
    $script:btnAplActive = New-GhostBtn 'Active' $null $false $false
    $script:btnAplActive.DotMode = 1; $script:btnAplActive.FitWidth()
    $script:btnAplActive.Add_Click({ Set-ActiveMacro 'apl' })
    $hdrApl.Controls.Add($script:btnAplActive)

    # Log header actions (text-only ghost buttons, matching prototype)
    $hdrLogs = New-HeaderRight
    $script:btnCopyLog = New-GhostBtn 'Copy' $null $false $false
    $script:btnClearLog = New-GhostBtn 'Clear' $null $false $false
    $hdrLogs.Controls.AddRange(@($script:btnCopyLog, $script:btnClearLog))

    # Settings header actions (empty)
    $hdrSettings = New-HeaderRight

    $script:HeaderActions = @{
        accounts  = $hdrAccts
        clients   = $hdrClients
        macro_apl = $hdrApl
        logs      = $hdrLogs
        settings  = $hdrSettings
    }
    $topBar.Controls.AddRange(@($hdrAccts, $hdrClients, $hdrApl, $hdrLogs, $hdrSettings))

    # Page host (per-page padding matches prototype)
    $pageHost = New-Object System.Windows.Forms.Panel
    $pageHost.Dock = 'Fill'; $pageHost.BackColor = $script:C.Bg
    $workspace.Controls.Add($pageHost)
    $workspace.Controls.Add($topBar)

    # ---------------- LEFT SIDEBAR ----------------
    $sidebar = New-Object BorderPanel
    $sidebar.Dock = 'Left'; $sidebar.Width = 228; $sidebar.BackColor = $script:C.Panel
    $sidebar.RightLine = RGB '#1a1a1a'
    $script:sidebarPanel = $sidebar

    $sbNav = New-Object SidebarNavHostPanel
    $sbNav.Dock = 'Fill'; $sbNav.BackColor = $script:C.Panel
    $sbNav.HeaderFont = $script:F.Semi11; $sbNav.SubFont = $script:F.Reg11
    $sbNav.MacroCount = $script:MacroGames.Count
    $sbNav.ActiveMacroCount = if ($script:Cfg.ActiveMacro) { 1 } else { 0 }
    $script:sidebarNavHost = $sbNav

    $script:btnCollapse = New-Object GhostActionButton
    $script:btnCollapse.IconData = $script:Icons['panel'][0]; $script:btnCollapse.IconFilled = $false
    $script:btnCollapse.IconSize = 14; $script:btnCollapse.IconStroke = 1.8
    $script:btnCollapse.Size = New-Object System.Drawing.Size(24, 24)
    $script:btnCollapse.AccessibleName = 'Collapse sidebar'
    $script:Tips.SetToolTip($script:btnCollapse, 'Collapse sidebar')
    $script:btnCollapse.Add_MouseDown({ if ($script:Tips) { $script:Tips.Hide($script:btnCollapse) } })
    $script:btnCollapse.Add_Click({ Set-SidebarCollapsed (-not $script:SidebarCollapsed) })

    function New-NavBtn($id, $label, $iconKey, [bool]$isMacro = $false, [bool]$greenBadge = $false) {
        $ic = $script:Icons[$iconKey]
        $b = New-Object SidebarNavButton
        $b.LabelText = $label; $b.IconData = $ic[0]; $b.IconFilled = [bool]$ic[1]
        $b.Font = $script:F.Med12; $b.BadgeFont = $script:F.Reg12
        $b.Tag = $id; $b.IsMacro = $isMacro; $b.GreenBadge = $greenBadge
        $b.AccessibleName = $label
        if ($script:SidebarCollapsed) { $script:Tips.SetToolTip($b, $label) }
        $b.Add_Click({ param($s, $e) Set-ActivePage ([string]$s.Tag) })
        $script:NavButtons[$id] = $b
        $b
    }

    $nbAccts    = New-NavBtn 'accounts' 'Accounts' 'users' $false $false
    $nbClients  = New-NavBtn 'clients' 'Clients & Windows' 'monitor' $false $true
    $nbLogs     = New-NavBtn 'logs' 'Log' 'terminal' $false $false
    $nbSettings = New-NavBtn 'settings' 'Settings' 'settings' $false $false
    $sbNav.Controls.AddRange(@($script:btnCollapse, $nbAccts, $nbClients, $nbLogs, $nbSettings))
    $macroBtnList = New-Object System.Collections.ArrayList
    foreach ($g in $script:MacroGames) {
        $nb = New-NavBtn $g.PageId $g.Name 'swords' $true $false
        $sbNav.Controls.Add($nb)
        [void]$macroBtnList.Add($nb)
    }

    # Footer: Multi-instance lock only (no telemetry rows below it)
    $sbFooter = New-Object BorderPanel
    $sbFooter.Dock = 'Bottom'; $sbFooter.Height = 52; $sbFooter.BackColor = $script:C.Panel
    $sbFooter.TopLine = RGB '#1c1c1c'; $sbFooter.TopInset = 10
    $script:sidebarFooter = $sbFooter
    $script:tglLock = New-LockButton
    $script:tglLock.Add_Click({ Toggle-Lock })
    $sbFooter.Controls.Add($script:tglLock)

    $script:sidebarAnim = New-Object SidebarAnimator(
        $sidebar, $sbNav, $sbFooter, $script:btnCollapse,
        ([SidebarNavButton[]]@($nbAccts, $nbClients)),
        ([SidebarNavButton[]]$macroBtnList.ToArray([SidebarNavButton])),
        ([SidebarNavButton[]]@($nbLogs, $nbSettings)),
        $script:tglLock
    )

    $sidebar.Controls.Add($sbNav)
    $sidebar.Controls.Add($sbFooter)
    $shell.Controls.Add($sidebar)

    # ---------------- PAGE 1: ACCOUNTS ----------------
    $pgAccts = New-Object System.Windows.Forms.Panel; $pgAccts.Dock = 'Fill'; $pgAccts.BackColor = $script:C.Bg
    $pgAccts.Padding = New-Object System.Windows.Forms.Padding(24, 16, 24, 16)
    $script:lvAccts = New-DarkList @(@('Account', 155), @('Browser / profile', 190), @('FPS / Delay', 120), @('Core options', 175), @('Status', 165), @('Actions', 92)) -1 38
    [Skin]::AttachProportionalColumns($script:lvAccts, ([float[]]@(0.20, 0.26, 0.16, 0.19, 0.19)), ([int[]]@(88, 112, 80, 84, 76)), 92)
    $onAcctAction = [Action[int, string]]{ param($idx, $act) Invoke-AccountRowAction $idx $act }
    [Skin]::AttachAccounts($script:lvAccts, $script:F.Reg12, $script:F.Med12, $onAcctAction)
    $hdrLvAccts = New-Object DarkListHeader($script:lvAccts)
    $hdrLvAccts.Font = $script:F.Semi11; $hdrLvAccts.RightAlignLast = $true

    $script:lblAcctsEmpty = New-Object CrispLabel
    $script:lblAcctsEmpty.BackColor = $script:C.Bg; $script:lblAcctsEmpty.Text = 'No saved accounts.'; $script:lblAcctsEmpty.ForeColor = $script:C.Dim; $script:lblAcctsEmpty.Font = $script:F.Reg12
    $script:lblAcctsEmpty.Dock = 'Fill'; $script:lblAcctsEmpty.TextAlign = 'MiddleCenter'; $script:lblAcctsEmpty.Visible = $false
    $acctScrollHolder = New-SlimScroll $script:lvAccts 0
    $acctScrollHolder.Controls.Add($script:lblAcctsEmpty); $script:lblAcctsEmpty.BringToFront()

    $pgAccts.Controls.Add($acctScrollHolder)
    $pgAccts.Controls.Add($hdrLvAccts)

    # ---------------- PAGE 2: CLIENTS & WINDOWS ----------------
    $pgClients = New-Object System.Windows.Forms.Panel; $pgClients.Dock = 'Fill'; $pgClients.BackColor = $script:C.Bg
    $pgClients.Padding = New-Object System.Windows.Forms.Padding(24, 16, 24, 16)
    $script:lvClients = New-DarkList @(@('PID', 75), @('Account', 145), @('Uptime', 85), @('RAM', 90), @('Priority', 105), @('Window', 180), @('Status', 200)) -1 38
    [Skin]::AttachProportionalColumns($script:lvClients, ([float[]]@(0.09, 0.18, 0.11, 0.11, 0.13, 0.20, 0.18)), ([int[]]@(60, 105, 70, 74, 88, 105, 90)), 0)
    [Skin]::AttachClients($script:lvClients, $script:F.Reg12, $script:F.Med12)
    $script:lvClients.Add_SelectedIndexChanged({ Update-ClientActionButtons })
    $hdrLvClients = New-Object DarkListHeader($script:lvClients)
    $hdrLvClients.Font = $script:F.Semi11

    $script:lblClientsEmpty = New-Object ClientsEmptyPanel
    $script:lblClientsEmpty.Dock = 'Fill'; $script:lblClientsEmpty.BackColor = $script:C.Bg; $script:lblClientsEmpty.Visible = $true
    $script:lblClientsEmpty.RegFont = $script:F.Reg12; $script:lblClientsEmpty.SemiFont = $script:F.Semi12
    $clientsScrollHolder = New-SlimScroll $script:lvClients 0
    $clientsScrollHolder.Controls.Add($script:lblClientsEmpty); $script:lblClientsEmpty.BringToFront()

    $previewWrap = New-Object BorderPanel
    $previewWrap.Dock = 'Bottom'; $previewWrap.Height = 270; $previewWrap.BackColor = $script:C.Bg
    $previewWrap.Padding = New-Object System.Windows.Forms.Padding(0, 18, 0, 0)
    $previewWrap.TopLine = RGB '#181818'
    $prevHead = New-Object TilePreviewHeaderPanel; $prevHead.Dock = 'Top'; $prevHead.Height = 28; $prevHead.BackColor = $script:C.Bg
    $prevHead.TitleFont = $script:F.Semi12; $prevHead.SubFont = $script:F.Reg12
    $prevHead.ScreenText = if ($script:cmbScreen.SelectedItem) { [string]$script:cmbScreen.SelectedItem } else { '' }
    $script:prevHeadBar = $prevHead
    $script:tilePreview = New-Object TilePreviewPanel
    $script:tilePreview.Dock = 'Fill'; $script:tilePreview.NameFont = $script:F.Semi12; $script:tilePreview.SubFont = $script:F.Reg12
    $previewWrap.Controls.Add($script:tilePreview); $previewWrap.Controls.Add($prevHead)

    $pgClients.Controls.Add($clientsScrollHolder)
    $pgClients.Controls.Add($hdrLvClients)
    $pgClients.Controls.Add($previewWrap)

    # ---------------- PAGE 3: ANIME PIXEL LEGEND MACRO ----------------
    $pgApl = New-Object System.Windows.Forms.Panel; $pgApl.Dock = 'Fill'; $pgApl.BackColor = $script:C.Bg
    $pgApl.Padding = New-Object System.Windows.Forms.Padding(24, 4, 24, 16)

    $subBar = New-Object BorderPanel
    $subBar.Dock = 'Top'; $subBar.Height = 40; $subBar.BackColor = $script:C.Bg
    $subBar.BottomLine = RGB '#1c1c1c'; $subBar.RightPinY = 8
    $script:tabBoss = New-Object SubTabButton
    $script:tabBoss.Text = 'Boss Rush'; $script:tabBoss.Font = $script:F.Med12; $script:tabBoss.ShowDot = $true; $script:tabBoss.IsActive = $true; $script:tabBoss.Height = 39
    $script:tabBoss.FitWidth(); $script:tabBoss.Location = New-Object System.Drawing.Point(0, 0)
    $script:tabFeed = New-Object SubTabButton
    $script:tabFeed.Text = 'Auto Feed'; $script:tabFeed.Font = $script:F.Med12; $script:tabFeed.ShowDot = $true; $script:tabFeed.IsActive = $false; $script:tabFeed.Height = 39
    $script:tabFeed.FitWidth(); $script:tabFeed.Location = New-Object System.Drawing.Point(($script:tabBoss.Width + 20), 0)
    $script:tabPixelmas = New-Object SubTabButton
    $script:tabPixelmas.Text = 'Pixelmas'; $script:tabPixelmas.Font = $script:F.Med12; $script:tabPixelmas.ShowDot = $true; $script:tabPixelmas.IsActive = $false; $script:tabPixelmas.Height = 39
    $script:tabPixelmas.FitWidth(); $script:tabPixelmas.Location = New-Object System.Drawing.Point(($script:tabFeed.Right + 20), 0)
    $script:tabRewards = New-Object SubTabButton
    $script:tabRewards.Text = 'Raid Rewards'; $script:tabRewards.Font = $script:F.Med12; $script:tabRewards.ShowDot = $true; $script:tabRewards.IsActive = $false; $script:tabRewards.Height = 39
    $script:tabRewards.FitWidth(); $script:tabRewards.Location = New-Object System.Drawing.Point(($script:tabPixelmas.Right + 20), 0)
    $script:tabMisc = New-Object SubTabButton
    $script:tabMisc.Text = 'Misc'; $script:tabMisc.Font = $script:F.Med12; $script:tabMisc.ShowDot = $true; $script:tabMisc.IsActive = $false; $script:tabMisc.Height = 39
    $script:tabMisc.FitWidth(); $script:tabMisc.Location = New-Object System.Drawing.Point(($script:tabRewards.Right + 20), 0)
    $script:tabBoss.Add_Click({ Set-AplSubTab 'bossrush' })
    $script:tabFeed.Add_Click({ Set-AplSubTab 'autofeed' })
    $script:tabPixelmas.Add_Click({ Set-AplSubTab 'pixelmas' })
    $script:tabRewards.Add_Click({ Set-AplSubTab 'rewards' })
    $script:tabMisc.Add_Click({ Set-AplSubTab 'misc' })

    $script:chkBoss = New-Toggle 'Auto 1h' ([bool]$script:Cfg.BossRush)
    $script:chkBoss.Visible = $true
    $script:chkFood = New-Toggle 'Enabled' ([bool]$script:Cfg.AutoFeed)
    $script:chkFood.Visible = $false
    $script:chkPixelmas = New-Toggle 'Auto raid' ([bool]$script:Cfg.Pixelmas)
    $script:chkPixelmas.Visible = $false
    $script:chkRaidWatch = New-Toggle 'Track raids' ([bool]$script:Cfg.RaidWatch)
    $script:chkRaidWatch.Visible = $false
    $script:btnStopAllElemental = New-GhostBtn 'Stop all' $null $false $false
    $script:btnStopAllElemental.Height = 24
    $script:btnStopAllElemental.FitWidth()
    $script:btnStopAllElemental.Visible = $false
    $script:btnStopAllElemental.Enabled = $false
    $script:btnStopAllElemental.Add_Click({
        Stop-AllElemental 'Stopped'
        Sync-ElementalWatch @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
        Update-MacroSubTabDots
        Update-MiscStatus
        Set-BossUi
        Write-Log 'Elemental Rush: stopped all accounts.'
    })
    $subBar.RightPinControls = [System.Windows.Forms.Control[]]@($script:chkBoss, $script:chkFood, $script:chkPixelmas, $script:chkRaidWatch, $script:btnStopAllElemental)
    $subBar.Controls.AddRange(@($script:tabBoss, $script:tabFeed, $script:tabPixelmas, $script:tabRewards, $script:tabMisc, $script:chkBoss, $script:chkFood, $script:chkPixelmas, $script:chkRaidWatch, $script:btnStopAllElemental))

    $script:lblBoss = New-Object CrispLabel
    $script:lblBoss.Dock = 'Top'; $script:lblBoss.Height = 22; $script:lblBoss.BackColor = $script:C.Bg
    $script:lblBoss.Padding = New-Object System.Windows.Forms.Padding(0, 2, 0, 0)
    $script:lblBoss.Font = $script:F.Semi12; $script:lblBoss.ForeColor = $script:C.Amber; $script:lblBoss.Visible = $false

    $macroHeader = New-Object BorderPanel
    $macroHeader.Dock = 'Top'; $macroHeader.Height = 33; $macroHeader.BackColor = $script:C.Bg
    $macroHeader.BottomLine = $script:C.Line
    $script:macroTableHeader = $macroHeader
    $script:macroHeaderLabels = @()
    for ($i = 0; $i -lt 4; $i++) {
        $hl = New-Object CrispLabel
        $hl.ForeColor = $script:C.HeaderText; $hl.Font = $script:F.Semi11; $hl.BackColor = $script:C.Bg
        $hl.TextAlign = if ($i -eq 3) { 'MiddleRight' } else { 'MiddleLeft' }
        $macroHeader.Controls.Add($hl)
        $script:macroHeaderLabels += $hl
    }

    $macroRows = New-Object VerticalScrollPanel
    $macroRows.Dock = 'Fill'; $macroRows.BackColor = $script:C.Bg
    $script:macroRowsHost = $macroRows

    $script:macroLayout = New-Object MacroTableLayout
    $script:macroLayout.HeaderPanel = $macroHeader
    $script:macroLayout.RowsHost = $macroRows
    $script:macroLayout.HeaderLabels = [System.Windows.Forms.Control[]]$script:macroHeaderLabels
    $script:macroLayout.IsBossRush = ($script:AplSubTab -eq 'bossrush')
    $script:macroLayout.Bind()

    $macroSpacer = New-Object System.Windows.Forms.Panel; $macroSpacer.Dock = 'Top'; $macroSpacer.Height = 12; $macroSpacer.BackColor = $script:C.Bg

    $script:pnlRewards = Build-RaidRewardsPanel
    $script:pnlMisc = Build-MiscPanel

    $pgApl.Controls.Add($script:pnlMisc)
    $pgApl.Controls.Add($script:pnlRewards)
    $pgApl.Controls.Add($macroRows)
    $pgApl.Controls.Add($macroHeader)
    $pgApl.Controls.Add($script:lblBoss)
    $pgApl.Controls.Add($macroSpacer)
    $pgApl.Controls.Add($subBar)

    # ---------------- PAGE 4: LOG ----------------
    $pgLogs = New-Object System.Windows.Forms.Panel; $pgLogs.Dock = 'Fill'; $pgLogs.BackColor = $script:C.Bg
    $pgLogs.Padding = New-Object System.Windows.Forms.Padding(24, 16, 24, 16)
    $script:lvLog = New-DarkList @(@('Time', 96), @('Source', 148), @('Message', 480)) 2 33
    [Skin]::AttachLog($script:lvLog, $script:F.Reg12, $script:F.Med12)
    $hdrLvLog = New-Object DarkListHeader($script:lvLog)
    $hdrLvLog.Font = $script:F.Semi11
    $script:lblLogEmpty = New-Object CrispLabel
    $script:lblLogEmpty.BackColor = $script:C.Bg; $script:lblLogEmpty.Text = 'No entries.'; $script:lblLogEmpty.ForeColor = $script:C.Dim; $script:lblLogEmpty.Font = $script:F.Reg12
    $script:lblLogEmpty.Dock = 'Fill'; $script:lblLogEmpty.TextAlign = 'MiddleCenter'; $script:lblLogEmpty.Visible = $false
    $logScrollHolder = New-SlimScroll $script:lvLog 0
    $logScrollHolder.Controls.Add($script:lblLogEmpty); $script:lblLogEmpty.BringToFront()
    $pgLogs.Controls.Add($logScrollHolder)
    $pgLogs.Controls.Add($hdrLvLog)

    # ---------------- PAGE 5: SETTINGS ----------------
    $pgSettings = New-Object VerticalScrollPanel; $pgSettings.Dock = 'Fill'; $pgSettings.BackColor = $script:C.Bg
    $pgSettings.Padding = New-Object System.Windows.Forms.Padding(24, 16, 24, 16)
    $sHost = New-Object SettingsHostPanel; $sHost.Dock = 'Top'; $sHost.Height = 360; $sHost.BackColor = $script:C.Bg
    $script:sHost = $sHost
    $script:sy = 0

    function Add-SettingSection($title) {
        $sec = New-Object BorderPanel
        $sec.SetBounds(0, $script:sy, 600, 26); $sec.BackColor = $script:C.Bg
        $sec.TrackedTitle = $title.ToUpperInvariant()
        $sec.TitleFont = $script:F.Semi11; $sec.TitleColor = $script:C.HeaderText; $sec.TitleTracking = 0.4; $sec.TitleHeight = 22
        $sec.BottomLine = $script:C.Line
        $sHost.Controls.Add($sec)
        $sHost.Sections.Add($sec)
        $script:sy += 26
    }
    function Add-SettingRow($labelText, $checked) {
        $row = New-Object HoverRowPanel
        $row.SetBounds(0, $script:sy, 600, 44); $row.BaseColor = $script:C.Bg; $row.HoverColor = RGB '#101114'
        $row.BorderBottomColor = RGB '#181a1e'; $row.HoverCornerRadius = 4
        $chk = New-Object SmoothToggle; $chk.Text = ''; $chk.Checked = $checked; $chk.Size = New-Object System.Drawing.Size(34, 22)
        $chk.Location = New-Object System.Drawing.Point(558, 11)
        $lbl = New-Object CrispLabel; $lbl.BackColor = $script:C.Bg; $lbl.Font = $script:F.Med12; $lbl.ForeColor = $script:C.Fg; $lbl.Text = $labelText
        $lbl.SetBounds(8, 0, 520, 43); $lbl.TextAlign = 'MiddleLeft'; $lbl.Cursor = 'Hand'; $lbl.Tag = $chk
        $lbl.Add_Click({ param($s, $e) $s.Tag.Checked = -not $s.Tag.Checked })
        $row.Controls.AddRange(@($lbl, $chk))
        $row.BindHover($lbl); $row.BindHover($chk)
        $sHost.Controls.Add($row)
        $se = New-Object SettingRowEntry
        $se.Row = $row; $se.Label = $lbl; $se.Toggle = $chk; $se.FixedLabel = $false
        $sHost.Rows.Add($se)
        $script:sy += 44
        $chk
    }

    Add-SettingSection 'App & System'
    $script:chkWin  = Add-SettingRow 'Start with Windows' (Get-Autostart)
    $script:chkTray = Add-SettingRow 'Minimize to tray' ([bool]$script:Cfg.MinTray)
    $script:chkPrio = Add-SettingRow 'Low priority' ([bool]$script:Cfg.LowPriority)

    $script:sy += 24
    Add-SettingSection 'Launching & Auto-Rejoin'
    $script:chkAuto  = Add-SettingRow 'Auto-launch accounts on start' ([bool]$script:Cfg.AutoLaunch)
    $script:chkClose = Add-SettingRow 'Close browser after launch' ([bool]$script:Cfg.CloseBrowser)

    # Single-line Rejoin after disconnect row with inline Delay box + Max tries dropdown
    $rejoinRow = New-Object HoverRowPanel
    $rejoinRow.SetBounds(0, $script:sy, 600, 46); $rejoinRow.BaseColor = $script:C.Bg; $rejoinRow.HoverColor = RGB '#101114'
    $rejoinRow.BorderBottomColor = RGB '#181a1e'; $rejoinRow.HoverCornerRadius = 4

    $script:chkRejoin = New-Object SmoothToggle; $script:chkRejoin.Text = ''; $script:chkRejoin.Checked = [bool]$script:Cfg.Rejoin
    $script:chkRejoin.Size = New-Object System.Drawing.Size(34, 22); $script:chkRejoin.Location = New-Object System.Drawing.Point(558, 12)

    $lblRejoin = New-Object CrispLabel; $lblRejoin.BackColor = $script:C.Bg; $lblRejoin.Font = $script:F.Med12; $lblRejoin.ForeColor = $script:C.Fg; $lblRejoin.Text = 'Rejoin after disconnect'
    $lblRejoin.SetBounds(8, 0, 172, 45); $lblRejoin.TextAlign = 'MiddleLeft'; $lblRejoin.Cursor = 'Hand'; $lblRejoin.Tag = $script:chkRejoin
    $lblRejoin.Add_Click({ param($s, $e) $s.Tag.Checked = -not $s.Tag.Checked })

    function New-Num($min, $max, $value, $width) {
        $n = New-Object System.Windows.Forms.NumericUpDown; $n.Minimum = $min; $n.Maximum = $max; $n.Width = $width
        $n.Value = [math]::Max($min, [math]::Min($max, $value))
        $n
    }
    $script:numDelay = New-Num 3 600 ([int]$script:Cfg.DelaySec) 56
    $script:numMax   = New-Num 1 50 ([int]$script:Cfg.MaxTries) 50

    $boxDelay = New-Object SmoothInputBox
    $boxDelay.Location = New-Object System.Drawing.Point(184, 10); $boxDelay.Size = New-Object System.Drawing.Size(56, 26)
    $boxDelay.BackColor = $script:C.Bg
    $script:txtDelayOpt = New-Object System.Windows.Forms.TextBox
    $script:txtDelayOpt.BorderStyle = 'None'; $script:txtDelayOpt.MaxLength = 3; $script:txtDelayOpt.TextAlign = 'Center'
    $script:txtDelayOpt.Font = $script:F.Med12; $script:txtDelayOpt.ForeColor = $script:C.Fg; $script:txtDelayOpt.BackColor = (RGB '#090a0c')
    $script:txtDelayOpt.Location = New-Object System.Drawing.Point(6, 5); $script:txtDelayOpt.Width = 44
    $script:txtDelayOpt.Text = [string][int]$script:numDelay.Value
    $script:txtDelayOpt.Add_KeyPress({ param($s, $e)
        if ($e.KeyChar -eq [char]13) { $e.Handled = $true; $s.Parent.Focus(); return }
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
    $script:boxRejoinDelay = $boxDelay

    $lblSec = New-Object CrispLabel; $lblSec.BackColor = $script:C.Bg; $lblSec.Font = $script:F.Reg12; $lblSec.ForeColor = $script:C.Muted; $lblSec.Text = 's'
    $lblSec.SetBounds(246, 0, 14, 45); $lblSec.TextAlign = 'MiddleLeft'
    $script:lblRejoinSec = $lblSec

    $pickMax = New-NumberChoice $script:numMax 'tries' @(1, 2, 3, 5, 10, 20, 50) $true
    $pickMax.Height = 26; $pickMax.Location = New-Object System.Drawing.Point(266, 10)
    $script:pickRejoinMax = $pickMax

    $rejoinOn = [bool]$script:Cfg.Rejoin
    $boxDelay.Enabled = $rejoinOn; $pickMax.Enabled = $rejoinOn
    $lblSec.ForeColor = if ($rejoinOn) { $script:C.Muted } else { RGB '#4a4e56' }

    $rejoinRow.Controls.AddRange(@($lblRejoin, $boxDelay, $lblSec, $pickMax, $script:chkRejoin))
    $rejoinRow.BindHover($lblRejoin); $rejoinRow.BindHover($boxDelay); $rejoinRow.BindHover($lblSec); $rejoinRow.BindHover($pickMax); $rejoinRow.BindHover($script:chkRejoin)
    $sHost.Controls.Add($rejoinRow)
    $seRejoin = New-Object SettingRowEntry
    $seRejoin.Row = $rejoinRow; $seRejoin.Label = $lblRejoin; $seRejoin.Toggle = $script:chkRejoin; $seRejoin.FixedLabel = $true
    $sHost.Rows.Add($seRejoin)
    $script:sy += 46
    $sHost.Height = $script:sy

    $pgSettings.Controls.Add($sHost)
    Layout-Settings

    $script:pages = @{
        accounts  = $pgAccts
        clients   = $pgClients
        macro_apl = $pgApl
        logs      = $pgLogs
        settings  = $pgSettings
    }
    $pageHost.Controls.AddRange(@($pgAccts, $pgClients, $pgApl, $pgLogs, $pgSettings))

    # Tooltips
    $hints = @(
        @($script:chkRejoin, 'Auto-rejoin when a client closes or disconnects'), @($script:txtDelayOpt, 'Seconds to wait before rejoining (3-600)'),
        @($pickMax, 'Rejoin tries in a row'), @($script:chkClose, 'Close the browser window once the game opens'),
        @($script:chkAuto, 'Launch all accounts when the manager starts'), @($script:chkPrio, 'Run Roblox clients at lower priority'),
        @($script:chkTray, 'Minimize to the tray'), @($script:chkWin, 'Start with Windows'), @($script:chkBoss, 'Auto Boss Rush every hour'),
        @($script:chkFood, 'Auto Feed: keep each account on its own food. Turning it on checks everyone now'),
        @($script:chkPixelmas, 'Pixelmas event: solo the Krampus raid on Blizzard. Turning it on checks everyone now'),
        @($script:chkRaidWatch, 'Track raid rewards from open games'),
        @($script:btnStopAllElemental, 'Stop Elemental Rush auto-retry on every account'))
    foreach ($h in $hints) { $script:Tips.SetToolTip($h[0], $h[1]) }

    # ---- actions
    $bAdd.Add_Click({
        $r = Show-AccountDialog $null
        if ($r) { [void]$script:Accounts.Add($r); Save-Config; Set-Saved $r.Name; Rebuild-MacroRows $true; Write-Log "Added account '$($r.Name)'." }
    })
    $script:btnAcctStopAll.Add_Click({ Invoke-StopAll })
    $bLaunchAll.Add_Click({ Start-AllAccounts $true })

    $script:btnClientClose.Add_Click({
        foreach ($it in @($script:lvClients.SelectedItems)) {
            $id = $it.Tag.Pid
            foreach ($k in @($script:Bindings.Keys)) { if ($script:Bindings[$k].Pid -eq $id) { $script:Bindings.Remove($k); $script:Due.Remove($k) } }
            try { Stop-Process -Id $id -Force -ErrorAction Stop; Write-Log "Closed client PID $id." } catch { Write-Log "Could not close PID ${id}: $($_.Exception.Message)" }
            $script:lvClients.Items.Remove($it)
        }
        Update-ClientActionButtons
        Update-AccountList
        Update-Telemetry @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
    })
    $script:btnClientCloseAll.Add_Click({ Invoke-StopAll })   # not PerformClick on Stop all: it is hidden on this page, and a hidden button ignores that
    $bTile.Add_Click({ try { [void](Invoke-Tile) } catch { Write-Log $_.Exception.Message } })

    $script:copyResetTimer = New-Object System.Windows.Forms.Timer; $script:copyResetTimer.Interval = 1200
    $script:copyResetTimer.Add_Tick({
        $script:copyResetTimer.Stop()
        if ($script:btnCopyLog -and -not $script:btnCopyLog.IsDisposed) {
            $script:btnCopyLog.Text = 'Copy'; $script:btnCopyLog.FitWidth()
        }
    })
    $script:btnCopyLog.Add_Click({
        $tab = "`t"
        $text = (@($script:LogEntries | ForEach-Object { "$($_.Time)$tab$($_.Source)$tab$($_.Message)" }) -join "`r`n")
        if ($text) { try { [System.Windows.Forms.Clipboard]::SetText($text) } catch { } }
        $script:btnCopyLog.Text = 'Copied'; $script:btnCopyLog.FitWidth()
        $script:copyResetTimer.Stop(); $script:copyResetTimer.Start()
    })
    $script:btnClearLog.Add_Click({
        $script:LogEntries.Clear()
        if ($script:lvLog) { $script:lvLog.Items.Clear() }
        if ($script:lblLogEmpty -and -not $script:lblLogEmpty.IsDisposed) { $script:lblLogEmpty.Visible = $true }
        Update-PageHeaderCounts
    })

    # Double-click anywhere on an account row except the Actions column to quick-edit
    $script:lvAccts.Add_DoubleClick({
        $pt = $script:lvAccts.PointToClient([System.Windows.Forms.Cursor]::Position)
        if ([Skin]::IsInActionsColumn($script:lvAccts, $pt.X)) { return }
        $hit = $script:lvAccts.GetItemAt($pt.X, $pt.Y)
        if (-not $hit) { return }
        Invoke-EditAccount (Find-Account $hit.Name)
    })

    # Right-click context menu on Accounts (supports multi-select)
    $script:acctMenu = $acctMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $acctMenu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
    $acctMenu.ShowImageMargin = $false; $acctMenu.Font = $script:Font; $acctMenu.Padding = New-Object System.Windows.Forms.Padding(2, 4, 2, 4)
    $miCtxLaunch = $acctMenu.Items.Add('Launch'); $miCtxLaunch.ForeColor = $script:C.Fg; $miCtxLaunch.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $miCtxLaunch.Add_Click({
        if (@($script:lvAccts.SelectedItems).Count -eq 0) { return }
        if (-not (Assert-Lock $true)) { return }
        foreach ($it in @($script:lvAccts.SelectedItems)) {
            $a = Find-Account $it.Text
            if ($a -and -not $script:Bindings.ContainsKey($a.Name)) { $script:Tries[$a.Name] = 0; [void](Add-ToQueue $a 0) }
            elseif ($a) { Write-Log "'$($a.Name)' is already running." }
        }
        Update-AccountList; Update-Telemetry
    })
    $miCtxStop = $acctMenu.Items.Add('Stop'); $miCtxStop.ForeColor = $script:C.Fg; $miCtxStop.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $miCtxStop.Add_Click({ foreach ($it in @($script:lvAccts.SelectedItems)) { Stop-AccountClient $it.Text }; Update-AccountList; Update-Telemetry })
    $miCtxEdit = $acctMenu.Items.Add('Edit account'); $miCtxEdit.ForeColor = $script:C.Fg; $miCtxEdit.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $miCtxEdit.Add_Click({ $it = $script:lvAccts.SelectedItems | Select-Object -First 1; if ($it) { Invoke-EditAccount (Find-Account $it.Text) } })
    $miCtxDup = $acctMenu.Items.Add('Duplicate'); $miCtxDup.ForeColor = $script:C.Fg; $miCtxDup.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $miCtxDup.Add_Click({ $it = $script:lvAccts.SelectedItems | Select-Object -First 1; if ($it) { Invoke-DuplicateAccount (Find-Account $it.Text) } })
    $script:muteItem = $mi = New-Object System.Windows.Forms.ToolStripMenuItem
    $mi.ForeColor = $script:C.Fg; $mi.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $mi.Add_Click({ param($s, $e) Set-SelectedMute ([bool]$s.Tag) })
    [void]$acctMenu.Items.Add($mi)
    $miCtxDel = $acctMenu.Items.Add('Remove'); $miCtxDel.ForeColor = $script:C.Red; $miCtxDel.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $miCtxDel.Add_Click({ Invoke-RemoveAccounts @($script:lvAccts.SelectedItems | ForEach-Object { $_.Text }) })
    $script:lvAccts.Add_MouseUp({ param($s, $e)
        if ($e.Button -ne 'Right') { return }
        $hit = $s.GetItemAt($e.X, $e.Y)
        if (-not $hit) { return }
        if (-not $hit.Selected) { $s.SelectedItems.Clear(); $hit.Selected = $true }   # keep a selection of several rows
        $loud = @(Get-SelectedAccounts | Where-Object { -not $_.Mute }).Count
        $script:muteItem.Tag = $loud -gt 0; $script:muteItem.Text = if ($loud) { 'Mute' } else { 'Unmute' }
        $script:acctMenu.Show($s, $e.Location)
    })

    # Right-click context menu on Clients
    $script:clientMenu = $clientMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $clientMenu.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
    $clientMenu.ShowImageMargin = $false; $clientMenu.Font = $script:Font; $clientMenu.Padding = New-Object System.Windows.Forms.Padding(2, 4, 2, 4)
    $miCloseClient = $clientMenu.Items.Add('Close client'); $miCloseClient.ForeColor = $script:C.Red
    $miCloseClient.Padding = New-Object System.Windows.Forms.Padding(8, 4, 16, 4)
    $miCloseClient.Add_Click({ $script:btnClientClose.PerformClick() })
    $script:lvClients.Add_MouseUp({ param($s, $e)
        if ($e.Button -eq 'Right' -and $s.SelectedItems.Count -gt 0) { $script:clientMenu.Show($s, $e.Location) }
    })

    # Enable hover-to-scroll on lists without needing to click first
    if (-not $script:HoverWheelInstalled) {
        [System.Windows.Forms.Application]::AddMessageFilter((New-Object HoverWheelFilter))
        $script:HoverWheelInstalled = $true
    }

    # ---- tray icon
    $script:notify = New-Object System.Windows.Forms.NotifyIcon
    $script:notify.Icon = $script:AppIcon; $script:notify.Text = $script:WindowTitle; $script:notify.Visible = (-not $script:IsPreview -and -not $script:IsSnapshot)
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miShow = $menu.Items.Add('Show'); $miExit = $menu.Items.Add('Exit')
    $script:notify.ContextMenuStrip = $menu
    $script:OpenState = 'Normal'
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
        Save-Config; Set-BossUi; Update-MacroSubTabDots; Update-BossTimers
    })
    $script:chkFood.Add_CheckedChanged({
        $script:BossLayout = $null
        if ($script:chkFood.Checked) { Reset-FeedTimers } else { $script:Boss.Abort = $true }
        Save-Config; Set-BossUi; Update-MacroSubTabDots; Update-BossTimers
    })
    $script:chkPixelmas.Add_CheckedChanged({
        $script:BossLayout = $null
        if ($script:chkPixelmas.Checked) { Reset-PixelmasTimers } else { $script:Boss.Abort = $true }
        Save-Config; Set-BossUi; Update-MacroSubTabDots; Update-BossTimers
    })
    $script:chkRaidWatch.Add_CheckedChanged({
        Save-Config; Sync-RaidViewWatchState; Update-MacroSubTabDots; Update-RaidRewardsView $true
    })
    $script:chkRejoin.Add_CheckedChanged({
        $on = [bool]$script:chkRejoin.Checked
        if ($script:boxRejoinDelay) { $script:boxRejoinDelay.Enabled = $on }
        if ($script:pickRejoinMax) { $script:pickRejoinMax.Enabled = $on }
        if ($script:lblRejoinSec) { $script:lblRejoinSec.ForeColor = if ($on) { $script:C.Muted } else { RGB '#4a4e56' } }
        Save-Config; Set-BossUi
    })
    foreach ($c in $script:chkPrio, $script:chkTray, $script:chkAuto, $script:chkClose) { $c.Add_CheckedChanged({ Save-Config; Set-BossUi }) }
    foreach ($c in $script:numDelay, $script:numMax) { $c.Add_ValueChanged({ Save-Config; Set-BossUi }) }
    $script:chkWin.Add_CheckedChanged({
        try { Set-Autostart $script:chkWin.Checked; Write-Log $(if ($script:chkWin.Checked) { 'Will start with Windows (minimized).' } else { 'Will no longer start with Windows.' }) }
        catch { Write-Log "Could not change the startup setting: $($_.Exception.Message)" }
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $timer.Add_Tick({
        if ([UiAnimator]::IsVSyncActive) { return }
        if ($script:ShowSignal -and $script:ShowSignal.WaitOne(0)) { & $script:ShowMain }
        if ($script:InTick) { return }
        $script:InTick = $true
        try { Update-Tick } catch { Write-Log "Update error: $($_.Exception.Message)" } finally { $script:InTick = $false }
    })
    $script:timer = $timer

    $elementalTimer = New-Object System.Windows.Forms.Timer
    $elementalTimer.Interval = 500
    $elementalTimer.Add_Tick({
        if ([UiAnimator]::IsVSyncActive -or $script:InTick -or $script:Boss.Running -or $script:IsPreview) { return }
        if (-not (Test-AnyElementalActive)) { $script:elementalTimer.Stop(); return }
        if (-not ('ElementalWatch' -as [type]) -or -not [ElementalWatch]::HasPending()) { return }
        $script:InTick = $true
        try {
            $procsNow = @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
            Update-ElementalSchedule $procsNow
            Update-MiscStatus
        } catch {
            Write-Log "Elemental Rush error: $($_.Exception.Message)"
        } finally {
            $script:InTick = $false
        }
    })
    $script:elementalTimer = $elementalTimer

    $form.Add_FormClosing({ param($s, $e)
        if (-not $script:IsSnapshot -and -not $script:IsPreview -and -not $script:UpdatingRestart -and $e.CloseReason -ne 'WindowsShutDown' -and ($script:Bindings.Count -gt 0 -or $script:Due.Count -gt 0)) {
            $ans = [System.Windows.Forms.MessageBox]::Show("Accounts are running. Closing the manager turns off the multi-instance lock and auto-rejoin (the Roblox clients themselves keep running).`n`nClose anyway?",
                'Multi Roblox', 'YesNo', 'Question')
            if ($ans -ne 'Yes') { $e.Cancel = $true; return }
        }
        Stop-UpdateJob
        Stop-ElementalWatch
        if ($script:elementalTimer) { $script:elementalTimer.Dispose() }
        Stop-RaidViewWatch
        Clear-RaidIconCache
        Cleanup-RaidViewSnapshot
        if ($script:copyResetTimer) { $script:copyResetTimer.Stop(); $script:copyResetTimer.Dispose() }
        [UiAnimator]::Shutdown()
        [Skin]::ClearTextCache()
        $script:Boss.Abort = $true
        $script:timer.Stop()
        if (-not $script:IsSnapshot -and -not $script:IsPreview) { Restore-FpsCap; Restore-Volume; Save-Config; Disable-Lock }
        $script:notify.Visible = $false; $script:notify.Dispose()
    })
    $form.Add_Shown({
        Layout-SidebarControls
        Update-MacroActiveUi
        Update-RaidLinkUi
        Initialize-RaidView
        Update-MacroSubTabDots
        Set-ActivePage 'accounts'
        if ($script:IsPreview) { Write-Log 'Dev preview mode: running alongside another manager (read-only config; lock, macros and auto-rejoin disabled).' }
        elseif (Enable-Lock) { Write-Log 'Multi-instance lock acquired. Add accounts below, or launch Roblox yourself.' }
        else { Write-Log 'Roblox is already running, so the lock is OFF. Click Multi-instance to close it and turn the lock on.' }
        if ($script:ConfigLinkProblem) { Write-Log $script:ConfigLinkProblem }
        if ($script:ConfigProblem) { Write-Log $script:ConfigProblem }
        if ($script:Bindings.Count) { Write-Log "Still running from before, linked again: $(@($script:Bindings.Keys | Sort-Object) -join ', ')." }
        if ($script:Cfg.MacrosPaused) { Write-Log 'Macros are still paused from last time. Click the Resume icon at the top right to continue.' }
        Update-LockUi
        try { Update-Tick } catch { Write-Log "Update error: $($_.Exception.Message)" }
        $script:timer.Start()
        if ($script:chkAuto.Checked -and $script:Accounts.Count -and -not $script:IsSnapshot -and -not $script:IsPreview) { Write-Log 'Launching all accounts on start...'; Start-AllAccounts $false }
        if ($Minimized) { $script:form.WindowState = 'Minimized' }
    })
    $form
}

function Save-FormSnapshot([string]$path) {
    $pt = $script:form.PointToScreen([System.Drawing.Point]::Empty)
    $sz = $script:form.ClientSize
    $bmp = New-Object System.Drawing.Bitmap($sz.Width, $sz.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($pt, [System.Drawing.Point]::Empty, $sz)
    $bmp.Save($path); $g.Dispose(); $bmp.Dispose()
}

function Wait-Pump([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 16
    }
}

# ---------------------------------------------------------------- main
if ($TileOnly) { [void](Invoke-Tile); return }
try {
    if ($SnapshotDir) { $Snapshot = $SnapshotDir }
    if (-not $script:IsSnapshot -and -not $script:IsPreview) {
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
    if ($SnapshotDir) {
        New-Item -ItemType Directory -Path $SnapshotDir -Force | Out-Null
        if ($script:Accounts.Count -eq 0) {
            [void]$script:Accounts.Add(@{ Name = 'Main account'; Browser = 'Chrome'; Profile = 'Default'; Url = 'https://www.roblox.com/games/start?placeId=920587237'; Rejoin = $true; Delay = 0; Fps = 60; Mute = $false; NewAccount = $false; BossRush = $true; Raid = 0; Food = 5; FoodType = 3 })
            [void]$script:Accounts.Add(@{ Name = 'Alt 1'; Browser = 'Chrome'; Profile = 'Profile 1'; Url = 'https://www.roblox.com/games/start?placeId=920587237'; Rejoin = $true; Delay = 2; Fps = 15; Mute = $true; NewAccount = $true; BossRush = $true; Raid = 2; Food = 5; FoodType = 3 })
        }
        $form.TopMost = $true
        $form.Show(); $form.Activate(); Wait-Pump 250
        Update-Tick; Wait-Pump 200
        # Add realistic sample log lines for snapshot review only if sparse
        if ($script:LogEntries.Count -lt 2) {
            Write-Log "Active macro: Anime Pixel Legend."
        }
        Set-ActivePage 'accounts'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '01_accounts.png')
        Set-ActivePage 'clients'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '02_clients.png')
        Set-ActivePage 'macro_apl'; Set-AplSubTab 'bossrush'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '03_macro_bossrush.png')
        Set-AplSubTab 'autofeed'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '04_macro_autofeed.png')
        Set-AplSubTab 'pixelmas'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '08_macro_pixelmas.png')
        Set-AplSubTab 'rewards'; Set-RaidViewMode 'summary'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '09_macro_rewards.png')
        Set-RaidViewMode 'kept'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '10_macro_rewards_kept.png')
        Set-AplSubTab 'misc'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '11_macro_misc.png')
        Set-ActivePage 'logs'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '05_log.png')
        Set-ActivePage 'settings'; Wait-Pump 420
        Save-FormSnapshot (Join-Path $SnapshotDir '06_settings.png')
        Set-ActivePage 'accounts'; Set-SidebarCollapsed $true; Wait-Pump 600
        Save-FormSnapshot (Join-Path $SnapshotDir '07_sidebar_collapsed.png')
        Set-SidebarCollapsed $false; Wait-Pump 600
        $script:SnapshotModalDir = $SnapshotDir
        [void](Show-AccountDialog $script:Accounts[0])
        $script:SnapshotModalDir = $null
        $form.TopMost = $false
        Disable-Lock; $form.Close()
    } elseif ($Snapshot) {
        if ($script:Accounts.Count -eq 0) {
            [void]$script:Accounts.Add(@{ Name = 'Main account'; Browser = 'Chrome'; Profile = 'Default'; Url = 'https://www.roblox.com/games/start?placeId=920587237'; Rejoin = $true; Delay = 0; Fps = 60; Mute = $false; NewAccount = $false; BossRush = $true; Raid = 0; Food = 5; FoodType = 3 })
            [void]$script:Accounts.Add(@{ Name = 'Alt 1'; Browser = 'Chrome'; Profile = 'Profile 1'; Url = 'https://www.roblox.com/games/start?placeId=920587237'; Rejoin = $true; Delay = 2; Fps = 15; Mute = $true; NewAccount = $true; BossRush = $true; Raid = 2; Food = 5; FoodType = 3 })
        }
        $form.Show(); [System.Windows.Forms.Application]::DoEvents()
        Update-Tick; Start-Sleep -Milliseconds 400; [System.Windows.Forms.Application]::DoEvents()
        Save-FormSnapshot $Snapshot
        Disable-Lock; $form.Close()
    } else {
        [System.Windows.Forms.Application]::Run($form)
    }
} catch {
    $msg = ($_ | Out-String)
    Set-Content -Path (Join-Path $PSScriptRoot 'error.log') -Value $msg
    [System.Windows.Forms.MessageBox]::Show("Multi Roblox Manager hit an error:`n`n$($_.Exception.Message)`n`n(details saved to error.log)", 'Multi Roblox') | Out-Null
}
