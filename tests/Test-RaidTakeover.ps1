# Test of the one list that the manager and Raid Link share, with the real programs: a pretend game shows real popups, both run as
# processes of their own, and one is closed while the other goes on. Takes about a minute. It never touches Roblox, Telegram or your saved
# rewards: the game is a small window outside the screen with another process name, and the mailbox is in this test.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path ([IO.Path]::GetTempPath()) "RaidTakeover-$([guid]::NewGuid().ToString('N'))"; $app = "$work\app"; $link = "$app\raid-link"
[void](New-Item -ItemType Directory -Path $link)
$utf8 = New-Object Text.UTF8Encoding $false; $running = New-Object Collections.ArrayList
function Assert-Same($what, $got, $expected) { if ("$got" -cne "$expected") { throw "$what`: expected [$expected] but got [$got]" } }
function Wait-For([string]$what, [scriptblock]$test, [int]$seconds = 20) {
    $until = [datetime]::UtcNow.AddSeconds($seconds)
    while (!(& $test)) { if ([datetime]::UtcNow -gt $until) { throw "waited too long: $what" }; Start-Sleep -Milliseconds 100 }
}

Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.IO; using System.Net; using System.Text; using System.Threading;
public class PretendMailbox {
    readonly HttpListener web = new HttpListener(); public readonly List<string> Got = new List<string>(); public readonly int Port;
    public PretendMailbox() {
        var probe = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0); probe.Start(); Port = ((IPEndPoint)probe.LocalEndpoint).Port; probe.Stop();
        web.Prefixes.Add("http://localhost:" + Port + "/"); web.Start(); new Thread(Run) { IsBackground = true }.Start();
    }
    void Run() {
        try { while (true) {
            HttpListenerContext c = web.GetContext(); string body; using (var r = new StreamReader(c.Request.InputStream, Encoding.UTF8)) body = r.ReadToEnd();
            lock (Got) Got.Add(body);
            byte[] answer = Encoding.UTF8.GetBytes("{\"linked\":true,\"now\":" + DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + "}"); c.Response.OutputStream.Write(answer, 0, answer.Length); c.Response.Close();
        } } catch (Exception) { }
    }
    public string[] All() { lock (Got) return Got.ToArray(); }
    public void Close() { web.Close(); }
}
'@

# ---- the pretend game: shows the picture that show.txt names, where the game puts its popup
$gameName = "RaidTestGame$PID"
Add-Type -OutputAssembly "$work\$gameName.exe" -OutputType WindowsApplication -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System; using System.Drawing; using System.IO; using System.Windows.Forms;
public class PretendGame : Form {
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    string now = ""; Image popup; int beat;
    protected override bool ShowWithoutActivation { get { return true; } }
    PretendGame(string file) {
        FormBorderStyle = FormBorderStyle.None; StartPosition = FormStartPosition.Manual; Location = new Point(-5000, 0); ClientSize = new Size(944, 599); BackColor = Color.FromArgb(20, 24, 48); DoubleBuffered = true; Text = "Pretend game";
        var t = new Timer { Interval = 50 }; t.Tick += delegate {
            string want = now; try { using (var r = new StreamReader(new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))) want = r.ReadToEnd(); } catch (IOException) { }
            if (want != now) { now = want; popup = want == "" ? null : Image.FromFile(want); }
            beat++; Invalidate();
        }; t.Start();
    }
    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.FillRectangle(Brushes.Gray, beat % 200, 590, 5, 5);
        if (popup != null) e.Graphics.DrawImage(popup, 234, 86, 476, 408);
    }
    [STAThread] static void Main(string[] a) { SetProcessDPIAware(); Application.Run(new PretendGame(a[0])); }
}
'@

# ---- the two programs, each from the folder of a pretend manager. Only the name of the game is another one.
foreach ($one in 'RaidLink.ps1', 'RaidView.ps1', 'RaidReader.cs', 'RaidWatch.cs') { Copy-Item -LiteralPath "$repo\$one" -Destination $app }
[IO.File]::WriteAllText("$app\MultiRoblox.ps1", '')
$types = "Add-Type -Path '$app\RaidReader.cs', '$app\RaidWatch.cs' -ReferencedAssemblies System.Drawing, System.Core; [RaidWatch]::GameName = '$gameName'"
[IO.File]::WriteAllText("$work\link.ps1", @"
$types
. '$app\RaidLink.ps1' -SendSeconds 2 -Quiet
function Find-ManagerFolder { return '$app' }   # never a real manager that is open on this PC: the pretend raids would go into its list
exit (Start-RaidLink)
"@, $utf8)
[IO.File]::WriteAllText("$work\manager.ps1", @"
$types
`$script:ConfigPath = '$app\config.json'; `$script:Cfg = @{ RaidAlerts = 'mythic' }; `$script:chkRaidWatch = @{ Checked = `$true }
`$script:Bindings = @{ alpha = @{ Key = (Get-Content '$app\config.json' -Raw | ConvertFrom-Json).ClientLinks.alpha } }
function Write-Log([string]`$text) { [IO.File]::AppendAllText('$work\manager.log', "`$text``r``n") }
. '$app\RaidView.ps1'
Initialize-RaidView
while (`$true) {
    Update-RaidViewTick
    [IO.File]::WriteAllText('$work\manager.new', "`$((Get-RaidViewStatusInfo).Text)|`$([RaidLog]::Sum([datetime]::UtcNow.AddDays(-7), '').Raids)"); Move-Item '$work\manager.new' '$work\manager.txt' -Force
    Start-Sleep -Milliseconds 1000
}
"@, $utf8)
function Start-Program([string]$file) {
    $p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$file`"" -WindowStyle Hidden -PassThru; [void]$p.Handle; [void]$running.Add($p); return $p
}
function Stop-Program($p) { if (!$p.HasExited) { $p.Kill(); [void]$p.WaitForExit(5000) } }
function Get-List { return , @(if (Test-Path "$app\raid-rewards.txt") { Get-Content -LiteralPath "$app\raid-rewards.txt" -Encoding UTF8 }) }
function Get-Mail { return , @(foreach ($body in $mailbox.All()) { $mail = ($body | ConvertFrom-Json).mail; if ($mail) { $mail | ConvertFrom-Json } }) }
function Get-MailLines { return , @(foreach ($mail in (Get-Mail)) { $mail.lines }) }
function Get-ManagerState { try { return [IO.File]::ReadAllText("$work\manager.txt") } catch { return '' } }
function Show-Popup([string]$name) { [IO.File]::WriteAllText("$work\show.txt", $(if ($name) { "$PSScriptRoot\raid-popups\$name.png" } else { '' })) }
# Shows a popup as long as the game does, and waits until the list has it. The watcher looks once a second, so a shorter break than
# this could look like one long popup. In the game there are more than seven seconds between two.
function Invoke-Raid([string]$name, [int]$count) {
    $shown = [Diagnostics.Stopwatch]::StartNew(); Show-Popup $name
    Wait-For "$name in the list" { (Get-List).Count -ge $count } 5
    while ($shown.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 100 }
    Show-Popup ''; Start-Sleep -Milliseconds 3000; Assert-Same "$name is in the list once" (Get-List).Count $count
}
function New-Line([string]$item, [double]$hoursAgo) { return "$([datetime]::UtcNow.AddHours(-$hoursAgo).ToString('yyyy-MM-ddTHH:mm:ssZ'))`talpha`tSiege Golem`tAbyss`t26`t$item`tLegendary`tsalvaged`t150`t1950`t`t`t`t`t`t-1" }

$mailbox = New-Object PretendMailbox
try {
    Show-Popup ''
    $game = Start-Process "$work\$gameName.exe" -ArgumentList "`"$work\show.txt`"" -PassThru; [void]$running.Add($game)
    Wait-For 'the game' { $game.Refresh(); $game.MainWindowHandle -ne [IntPtr]::Zero }
    [IO.File]::WriteAllText("$app\config.json", "{`"ClientLinks`":{`"alpha`":`"client/$($game.Id)/$($game.StartTime.ToUniversalTime().Ticks)`"}}", $utf8)
    [IO.File]::WriteAllText("$app\raid-link.json", "{`"Address`":`"http://localhost:$($mailbox.Port)`",`"JoinKey`":`"join`",`"Bot`":`"pretend_bot`"}", $utf8)
    [IO.File]::WriteAllText("$link\config.raidlink.json", '{"Key":"key","Linked":true}', $utf8)
    [IO.File]::WriteAllLines("$app\raid-rewards.txt", [string[]]@((New-Line 'Only the manager' 3)), $utf8)

    # ---- only the manager runs
    $manager = Start-Program "$work\manager.ps1"; Wait-For 'the manager watches' { (Get-ManagerState) -eq 'Watching 1 game|1' }
    Invoke-Raid 'popup01' 2

    # ---- Raid Link starts, with the list it had of its own before: it takes over, and the manager follows
    $same = "$([datetime]::Parse(((Get-List)[1] -split "`t")[0]).ToUniversalTime().AddSeconds(1).ToString('yyyy-MM-ddTHH:mm:ssZ'))$((Get-List)[1].Substring(20))"
    [IO.File]::WriteAllLines("$link\raid-rewards.txt", [string[]]@((New-Line 'Only Raid Link' 2), $same), $utf8)
    $sender = Start-Program "$work\link.ps1"; Wait-For 'Raid Link watches' { (Get-ManagerState) -eq 'Watching via Raid Link|3' }
    Wait-For 'what the bot did not have' { (Get-MailLines).Count -ge 1 }
    Assert-Same 'only that is sent' (@((Get-MailLines) | ForEach-Object { ($_ -split "`t")[5] }) -join ',') 'Only the manager'
    Invoke-Raid 'popup04' 4
    Wait-For 'the manager shows it too' { (Get-ManagerState) -eq 'Watching via Raid Link|4' }
    Assert-Same 'and tells about it' ((Get-Content "$work\manager.log" -Raw) -match 'Raid \(alpha\): alpha got Frostbite Katana \(Mythic\)') 'True'
    Wait-For 'the bot gets it' { (Get-MailLines).Count -ge 2 }
    Assert-Same 'with its popup' @((Get-Mail)[-1].popups).Count 1

    # ---- Raid Link is closed in the middle of a popup: the manager goes on, and does not count that popup again
    Show-Popup 'popup02'; Wait-For 'popup02 in the list' { (Get-List).Count -ge 5 } 5
    Stop-Program $sender; $gone = [Diagnostics.Stopwatch]::StartNew()
    Wait-For 'the manager takes over' { (Get-ManagerState) -like 'Watching 1 game|*' } 6; $took = $gone.ElapsedMilliseconds
    Start-Sleep -Milliseconds 2500; Show-Popup ''; Start-Sleep -Milliseconds 3000
    Assert-Same 'popup02 is in the list once' (Get-List).Count 5
    Invoke-Raid 'popup05' 6

    # ---- Raid Link starts again: it sends what it missed, and goes on when the manager is closed
    $sender = Start-Program "$work\link.ps1"; Wait-For 'the missed raids' { (Get-MailLines).Count -ge 4 }
    Wait-For 'Raid Link watches again' { (Get-ManagerState) -eq 'Watching via Raid Link|6' }
    Stop-Program $manager
    Invoke-Raid 'popup12' 7
    $lock = (Get-Content "$app\RaidLink.ps1" -Raw) -match 'RaidLink-\$'; Assert-Same 'the name of its lock' $lock 'True'
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes("$link\config.raidlink.json".ToLowerInvariant()))).Replace('-', '')
    $stop = [Threading.EventWaitHandle]::OpenExisting("RaidLink-$hash-stop"); [void]$stop.Set(); $stop.Dispose()
    if (!$sender.WaitForExit(20000)) { throw 'Raid Link did not stop' }

    # ---- in the end the bot has every raid of the list exactly once
    $lines = Get-List; $mail = Get-MailLines; $had = @($lines | Where-Object { ($_ -split "`t")[5] -eq 'Only Raid Link' -or $_ -ceq $same })
    Assert-Same 'what it had before' $had.Count 2
    Assert-Same 'the bot has the same' ((@($mail) + $had | Sort-Object) -join "`n") ((@($lines) | Sort-Object) -join "`n")
    Assert-Same 'the accounts' (@($lines | ForEach-Object { ($_ -split "`t")[1] } | Select-Object -Unique) -join ',') 'alpha'
    "Raid takeover: all tests passed. The manager took over after $([Math]::Round($took / 1000, 1)) s."
} catch {
    "manager: $(Get-ManagerState)"; "list:"; Get-List | ForEach-Object { "  $($_ -replace "`t", ' | ')" }; 'sent:'; Get-MailLines | ForEach-Object { "  $($_ -replace "`t", ' | ')" }
    if (Test-Path "$work\manager.log") { Get-Content "$work\manager.log" }
    throw
} finally {
    foreach ($p in $running) { try { Stop-Program $p } catch { } }
    $mailbox.Close(); Start-Sleep -Milliseconds 300
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
