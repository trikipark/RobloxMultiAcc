# Test of how the games are looked at: the right picture, also of a covered window and after a new size, and without asking the window to
# draw (that made games flash white on some PCs). It opens a small window of its own behind all others and never touches Roblox.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
Add-Type -Path "$repo\RaidReader.cs", "$repo\RaidWatch.cs" -ReferencedAssemblies System.Drawing
Add-Type -ReferencedAssemblies System.Drawing, System.Windows.Forms -TypeDefinition @'
using System; using System.Drawing; using System.Runtime.InteropServices; using System.Threading; using System.Windows.Forms;
public class PretendGame : Form {
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int t, uint flags);
    public int Asked; int step; public volatile bool Still;
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams { get { CreateParams p = base.CreateParams; p.ExStyle |= 0x08000000; return p; } }   // never takes the focus
    protected override void WndProc(ref Message m) { if (m.Msg == 0xF || m.Msg == 0x14 || m.Msg == 0x317) Asked++; base.WndProc(ref m); }   // paint, wipe, print
    // Red on the left, green on the right, and a bar that moves. Like a game it draws the bar by itself, without being told to paint.
    void Draw(Graphics g, int top, int high) { int w = ClientSize.Width; g.FillRectangle(Brushes.Red, 0, top, w / 2, high); g.FillRectangle(Brushes.Lime, w / 2, top, w - w / 2, high); }
    protected override void OnPaint(PaintEventArgs e) { Draw(e.Graphics, 0, ClientSize.Height); e.Graphics.FillRectangle(Brushes.Blue, step % Math.Max(1, ClientSize.Width - 20), 250, 20, 10); }
    void MoveBar() {
        step += 7; int w = ClientSize.Width; if (w < 50) return;
        using (var b = new Bitmap(w, 10)) { using (Graphics g = Graphics.FromImage(b)) { Draw(g, 0, 10); g.FillRectangle(Brushes.Blue, step % (w - 20), 0, 20, 10); } using (Graphics g = CreateGraphics()) g.DrawImageUnscaled(b, 0, 250); }
    }
    public static PretendGame Open() {
        PretendGame f = null; var ready = new ManualResetEvent(false);
        var t = new Thread(() => {
            f = new PretendGame { Text = "Raid camera test", ShowInTaskbar = false, DoubleBuffered = true, StartPosition = FormStartPosition.Manual, Location = new Point(60, 60), ClientSize = new Size(640, 400) };
            var timer = new System.Windows.Forms.Timer { Interval = 20 }; timer.Tick += delegate { if (!f.Still) f.MoveBar(); };
            f.Shown += delegate { SetWindowPos(f.Handle, new IntPtr(1), 0, 0, 0, 0, 0x13); timer.Start(); ready.Set(); }; Application.Run(f);
        }); t.SetApartmentState(ApartmentState.STA); t.IsBackground = true; t.Start(); ready.WaitOne(10000); return f;
    }
    public void Run(Action what) { Invoke(what); }
    public void SetSize(int w, int h) { Run(delegate { ClientSize = new Size(w, h); Invalidate(); }); }
    public void Place(int x) { Run(delegate { Left = x; }); }
    public void Minimize() { Run(delegate { WindowState = FormWindowState.Minimized; }); }
    public void End() { Run(delegate { Close(); }); }
    public IntPtr Window() { IntPtr h = IntPtr.Zero; Run(delegate { h = Handle; }); return h; }
}
'@
function Assert-Same($what, $got, $expected) { if ("$got" -cne "$expected") { throw "$what`: expected [$expected] but got [$got]" } }
function Get-Dot($f, [int]$x, [int]$y) { '{0:X6}' -f ($f.Px[$y * $f.W + $x] -band 0xffffff) }
$inside = [Reflection.BindingFlags]'NonPublic,Static'
function Get-Shots { , [RaidCamera].GetField('Shots', $inside).GetValue($null) }
function Assert-Picture($what, $f, [int]$w, [int]$h) {
    if (!$f) { throw "$what`: no picture" }
    Assert-Same "$what, size" "$($f.W)x$($f.H)" "${w}x$h"
    # Windows 11 rounds the lower corners, so a bit above those
    Assert-Same "$what, corners" "$(Get-Dot $f 0 0) $(Get-Dot $f ($w - 1) 0) $(Get-Dot $f 0 ($h - 20)) $(Get-Dot $f ($w - 1) ($h - 20)) $(Get-Dot $f 20 ($h - 1))" 'FF0000 00FF00 FF0000 00FF00 FF0000'
}

$game = [PretendGame]::Open()
try {
    $window = $game.Window(); $why = ''; $w = $game.ClientSize.Width; $h = $game.ClientSize.Height
    Start-Sleep -Milliseconds 300
    $f = [RaidReader]::Take($window, [ref]$why)
    if ([RaidCamera]::Problem -or !(Get-Shots).Count) { Write-Host "SKIPPED: this Windows cannot do it ($([RaidCamera]::Problem))"; return }

    # ---- the picture, without asking the window to draw
    $game.Asked = 0
    foreach ($i in 1..10) { Assert-Picture "look $i" $f $w $h; Start-Sleep -Milliseconds 60; $f = [RaidReader]::Take($window, [ref]$why) }
    Assert-Same 'the window was never asked to draw' $game.Asked 0

    # ---- another size
    $game.SetSize(800, 500); Start-Sleep -Milliseconds 200; [void][RaidReader]::Take($window, [ref]$why); Start-Sleep -Milliseconds 100
    $game.Asked = 0; Assert-Picture 'after a new size' ([RaidReader]::Take($window, [ref]$why)) 800 500
    Assert-Same 'not asked after a new size either' $game.Asked 0

    # ---- the window is a dot bigger than Windows' picture of it
    $all = New-Object Drawing.Rectangle -1, 0, 900, 600; Start-Sleep -Milliseconds 60; $f = [RaidCamera]::Take($window, $all, [ref]$why)
    if (!$f) { throw "No picture for a window that is a bit bigger: $why" }; Assert-Same 'the size that was asked for' "$($f.W)x$($f.H)" '900x600'

    # ---- Windows has no new picture of a window that everybody can see: no picture then, but never the old way
    if (![RaidScreen]::Sees($window)) { throw 'The window should count as seen' }
    $game.Still = $true; Start-Sleep -Milliseconds 200; [void][RaidReader]::Take($window, [ref]$why); $game.Asked = 0; $old = [RaidReader]::OldWay
    foreach ($i in 1..5) { Assert-Same "standing still, look $i" "$([RaidReader]::Take($window, [ref]$why))$why" 'no new picture from Windows' }
    $game.Still = $false; Start-Sleep -Milliseconds 200
    foreach ($i in 1..3) { Start-Sleep -Milliseconds 60; Assert-Picture "moving again, look $i" ([RaidReader]::Take($window, [ref]$why)) 800 500 }
    Assert-Same 'never asked while it can be seen' "$($game.Asked) $([RaidReader]::OldWay - $old)" '0 0'

    # ---- outside the screen nobody sees it: the old way takes over, and every look shows what is there now
    $game.Place(-5000); Start-Sleep -Milliseconds 300; [void][RaidReader]::Take($window, [ref]$why); $dots = @{}; $game.Asked = 0
    foreach ($i in 1..4) { Start-Sleep -Milliseconds 100; $f = [RaidReader]::Take($window, [ref]$why); Assert-Picture "outside the screen, look $i" $f 800 500; $dots[(0..799 | Where-Object { (Get-Dot $f $_ 255) -eq '0000FF' } | Select-Object -First 1)] = 1 }
    if ($dots.Count -lt 3) { throw "Outside the screen the picture stands still: $($dots.Keys)" }
    if ($game.Asked -lt 1 -or [RaidReader]::OldWay -eq $old) { throw 'The old way did not take over' }
    $game.Place(60); Start-Sleep -Milliseconds 300; foreach ($i in 1..2) { [void][RaidReader]::Take($window, [ref]$why); Start-Sleep -Milliseconds 60 }; $game.Asked = 0

    # ---- the graphics driver restarts: everything is made again
    [RaidCamera]::Close(); Assert-Same 'closed' (Get-Shots).Count 0
    Assert-Picture 'after closing' ([RaidReader]::Take($window, [ref]$why)) 800 500; Assert-Same 'not asked after closing' $game.Asked 0

    # ---- a minimized window, and one that is gone
    $game.Minimize(); Start-Sleep -Milliseconds 200
    Assert-Same 'minimized' "$([RaidReader]::Take($window, [ref]$why))$why" 'minimized'
    [RaidCamera]::Keep([IntPtr[]]@($window)); Assert-Same 'still open' (Get-Shots).Count 1
    [RaidCamera]::Keep([IntPtr[]]@()); Assert-Same 'gone' (Get-Shots).Count 0
    Write-Host 'All raid camera tests passed.'
} finally { [RaidCamera]::Close(); $game.End() }
