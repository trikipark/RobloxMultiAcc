// Reads the game's "RAID CLEARED!" popup from a picture of the window. It only looks: no clicks, no keys, no focus.
// Windows hands over the picture it already has of the window (RaidCamera), so a game under other windows can be read too. A minimized
// one cannot.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

public class RaidReward {
    public DateTime At;             // UTC
    public string Account = "", Boss = "", Level = "", Item = "", Rarity = "", Note = "", Stats = "", Loot = "", Grade = "";   // Grade: S, A, B ...
    public int Seconds;             // how long the raid took
    public int Quality = -1;        // the percentage under the grade, or -1
    public bool Salvaged;
    public long Salvage, Gems;      // Gems is the raid's own reward, Salvage what the item turned into
    public string Problem = "";     // why this reading cannot be trusted; empty when it can
    public Rectangle Panel, Picture;
    public string Same { get { return string.Join("|", new string[] { Boss, Level, Item, Rarity, Note, Stats, Loot, Grade, Quality.ToString(), Seconds.ToString(), Gems.ToString() }); } }
}

public class RaidFrame {
    public int W, H; public int[] Px;
    public RaidFrame(int w, int h) { W = w; H = h; Px = new int[w * h]; }
    public static RaidFrame FromBitmap(Bitmap b) {
        var f = new RaidFrame(b.Width, b.Height);
        var d = b.LockBits(new Rectangle(0, 0, f.W, f.H), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try { for (int y = 0; y < f.H; y++) Marshal.Copy(new IntPtr(d.Scan0.ToInt64() + (long)y * d.Stride), f.Px, y * f.W, f.W); } finally { b.UnlockBits(d); }
        return f;
    }
    public Bitmap Cut(Rectangle r) {
        r.Intersect(new Rectangle(0, 0, W, H));
        if (r.Width < 1 || r.Height < 1) return null;
        var b = new Bitmap(r.Width, r.Height, PixelFormat.Format32bppRgb);
        var d = b.LockBits(new Rectangle(0, 0, r.Width, r.Height), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
        try { for (int y = 0; y < r.Height; y++) Marshal.Copy(Px, (r.Y + y) * W + r.X, new IntPtr(d.Scan0.ToInt64() + (long)y * d.Stride), r.Width); } finally { b.UnlockBits(d); }
        return b;
    }
}

// The finished picture of a window, from Windows.Graphics.Capture. PrintWindow tells the game to wipe and draw its window instead, and on
// some PCs it then flashes white every time. Windows before version 1903 does not have this. Use it from one thread only.
public static class RaidCamera {
    [StructLayout(LayoutKind.Sequential)] struct Size { public int W, H; }
    [StructLayout(LayoutKind.Sequential)] struct Texture { public uint W, H, Mips, Count, Format, Samples, Quality, Usage, Bind, Cpu, Misc; }
    [StructLayout(LayoutKind.Sequential)] struct Mapped { public IntPtr Data; public int Row, Depth; }
    delegate int Do(IntPtr me);
    delegate int Put(IntPtr me, byte on);
    delegate int Get(IntPtr me, out IntPtr thing);
    delegate int GetSize(IntPtr me, out Size size);
    delegate int GetAs(IntPtr me, ref Guid kind, out IntPtr thing);
    delegate int ForWindow(IntPtr me, IntPtr hwnd, ref Guid kind, out IntPtr item);
    delegate int NewPool(IntPtr me, IntPtr device, int format, int pictures, Size size, out IntPtr pool);
    delegate int ResizePool(IntPtr me, IntPtr device, int format, int pictures, Size size);
    delegate int NewSession(IntPtr me, IntPtr item, out IntPtr session);
    delegate int NewTexture(IntPtr me, ref Texture kind, IntPtr data, out IntPtr texture);
    delegate int Map(IntPtr me, IntPtr texture, uint part, int how, uint flags, out Mapped to);
    delegate void Describe(IntPtr me, out Texture kind);
    delegate void Unmap(IntPtr me, IntPtr texture, uint part);
    delegate void Copy(IntPtr me, IntPtr to, IntPtr from);
    [DllImport("d3d11.dll")] static extern int D3D11CreateDevice(IntPtr adapter, int driver, IntPtr software, uint flags, IntPtr levels, uint count, uint sdk, out IntPtr device, out int level, out IntPtr context);
    [DllImport("d3d11.dll")] static extern int CreateDirect3D11DeviceFromDXGIDevice(IntPtr dxgi, out IntPtr device);
    [DllImport("combase.dll")] static extern int RoGetActivationFactory(IntPtr name, ref Guid kind, out IntPtr factory);
    [DllImport("combase.dll", CharSet = CharSet.Unicode)] static extern int WindowsCreateString(string text, int length, out IntPtr made);
    [DllImport("combase.dll")] static extern int WindowsDeleteString(IntPtr made);

    const string Item = "79C3F95B-31F7-4EC2-A464-632EF5D30760", ItemForWindow = "3628E81B-3CAC-4C60-B7F4-23CE0E0C3356", Pools = "589B103F-6BBC-5DF5-A991-02E28B3B66D5",
        Session2 = "2C39AE40-7D2E-5044-804E-8B6799D4CF9E", Session3 = "F2CDD966-22AE-5EA1-9596-3A289344C3BE", Closable = "30D5A829-7FA4-4026-83BB-D75BAE4EA99E",
        Direct3DDevice = "A37624AB-8D5F-4650-9D3E-9EAE3D9BC670", DxgiDevice = "54EC77FA-1377-44E6-8C32-88FD5F44C84C", DxgiAccess = "A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1", Texture2D = "6F15AAF2-D208-4E89-9AB4-489535D34F9C";
    const int Bgra = 87;

    // One open game. Copy is its newest picture, where the processor can read it. Missed counts the looks without a new one.
    class Shot { public IntPtr Item, Pool, Session, Copy; public Size Size; public int CopyW, CopyH, Missed; }
    static readonly Dictionary<IntPtr, Shot> Shots = new Dictionary<IntPtr, Shot>();
    static IntPtr device, context, winDevice, items, pools;
    static int failed; static DateTime retry = DateTime.MinValue;
    public static string Problem = "";   // why this PC cannot do it, empty when it can

    static Delegate Call(IntPtr thing, int slot, Type kind) { return Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(Marshal.ReadIntPtr(thing), slot * IntPtr.Size), kind); }
    static void Check(int result) { if (result < 0) Marshal.ThrowExceptionForHR(result, new IntPtr(-1)); }
    static IntPtr As(IntPtr thing, string kind) { Guid id = new Guid(kind); IntPtr r; return Marshal.QueryInterface(thing, ref id, out r) < 0 ? IntPtr.Zero : r; }
    static void Drop(ref IntPtr thing) { if (thing != IntPtr.Zero) Marshal.Release(thing); thing = IntPtr.Zero; }
    static void End(ref IntPtr thing) {
        if (thing == IntPtr.Zero) return;
        IntPtr c = As(thing, Closable); if (c != IntPtr.Zero) { ((Do)Call(c, 6, typeof(Do)))(c); Marshal.Release(c); }
        Drop(ref thing);
    }
    static IntPtr Factory(string name, string kind) {
        IntPtr text, r; Guid id = new Guid(kind); Check(WindowsCreateString(name, name.Length, out text));
        try { Check(RoGetActivationFactory(text, ref id, out r)); return r; } finally { WindowsDeleteString(text); }
    }

    static void Prepare() {
        if (pools != IntPtr.Zero) return;
        items = Factory("Windows.Graphics.Capture.GraphicsCaptureItem", ItemForWindow);
        int level, made = D3D11CreateDevice(IntPtr.Zero, 1, IntPtr.Zero, 0x20, IntPtr.Zero, 0, 7, out device, out level, out context);
        if (made < 0) Check(D3D11CreateDevice(IntPtr.Zero, 5, IntPtr.Zero, 0x20, IntPtr.Zero, 0, 7, out device, out level, out context));   // without a graphics card
        IntPtr dxgi = As(device, DxgiDevice), plain = IntPtr.Zero;
        try { Check(CreateDirect3D11DeviceFromDXGIDevice(dxgi, out plain)); winDevice = As(plain, Direct3DDevice); } finally { Drop(ref dxgi); Drop(ref plain); }
        pools = Factory("Windows.Graphics.Capture.Direct3D11CaptureFramePool", Pools);
    }

    static Shot Start(IntPtr hwnd) {
        var s = new Shot(); Guid kind = new Guid(Item);
        try {
            Check(((ForWindow)Call(items, 3, typeof(ForWindow)))(items, hwnd, ref kind, out s.Item));
            Check(((GetSize)Call(s.Item, 7, typeof(GetSize)))(s.Item, out s.Size));
            // Room for one picture: Windows stops copying until it is taken, so between two looks this costs nothing.
            Check(((NewPool)Call(pools, 6, typeof(NewPool)))(pools, winDevice, Bgra, 1, s.Size, out s.Pool));
            Check(((NewSession)Call(s.Pool, 10, typeof(NewSession)))(s.Pool, s.Item, out s.Session));
            // No mouse pointer in it, and no yellow frame around the game. Windows 10 cannot leave the frame out.
            foreach (string part in new string[] { Session2, Session3 }) { IntPtr p = As(s.Session, part); if (p != IntPtr.Zero) { ((Put)Call(p, 7, typeof(Put)))(p, 0); Marshal.Release(p); } }
            Check(((Do)Call(s.Session, 6, typeof(Do)))(s.Session));
        } catch { Stop(s); throw; }
        Shots[hwnd] = s; return s;
    }
    static void Stop(Shot s) { End(ref s.Session); End(ref s.Pool); Drop(ref s.Item); Drop(ref s.Copy); }

    // Takes the picture that waits, if there is one.
    static bool Next(Shot s) {
        IntPtr frame, surface = IntPtr.Zero, access = IntPtr.Zero, texture = IntPtr.Zero; Size size;
        Check(((Get)Call(s.Pool, 7, typeof(Get)))(s.Pool, out frame));
        if (frame == IntPtr.Zero) return false;
        try {
            Check(((GetSize)Call(frame, 8, typeof(GetSize)))(frame, out size));
            if (size.W == s.Size.W && size.H == s.Size.H) {
                Check(((Get)Call(frame, 6, typeof(Get)))(frame, out surface)); access = As(surface, DxgiAccess); Guid kind = new Guid(Texture2D);
                Check(((GetAs)Call(access, 3, typeof(GetAs)))(access, ref kind, out texture));
                Texture t; ((Describe)Call(texture, 10, typeof(Describe)))(texture, out t);
                if (s.Copy == IntPtr.Zero || s.CopyW != t.W || s.CopyH != t.H) {
                    Drop(ref s.Copy); t.Usage = 3; t.Bind = 0; t.Cpu = 0x20000; t.Misc = 0;   // one that the processor may read
                    Check(((NewTexture)Call(device, 5, typeof(NewTexture)))(device, ref t, IntPtr.Zero, out s.Copy)); s.CopyW = (int)t.W; s.CopyH = (int)t.H;
                }
                ((Copy)Call(context, 47, typeof(Copy)))(context, s.Copy, texture); return true;
            }
        } finally { Drop(ref texture); Drop(ref access); Drop(ref surface); End(ref frame); }
        // The window has another size now, and the next picture will have it too.
        s.Size = size; if (size.W > 0 && size.H > 0) Check(((ResizePool)Call(s.Pool, 6, typeof(ResizePool)))(s.Pool, winDevice, Bgra, 1, size));
        return false;
    }

    // This part of the window's picture, or null with the reason in why.
    public static RaidFrame Take(IntPtr hwnd, Rectangle part, out string why) {
        why = "Windows gives no picture: " + Problem;
        if (DateTime.UtcNow < retry) return null;
        try {
            Prepare(); Shot s; bool first = !Shots.TryGetValue(hwnd, out s); if (first) s = Start(hwnd);
            bool got = Next(s);   // this one has waited since the last look, so a newer one is better
            for (int wait = s.Missed > 0 ? 0 : first ? 100 : 30; wait > 0; wait--) { if (Next(s)) { got = true; break; } System.Threading.Thread.Sleep(5); }
            failed = 0; Problem = "";
            // Nothing new since the last look: the screen is off, for example. An old picture could count as a second reading.
            if (!got) { s.Missed++; why = "no new picture from Windows"; return null; }
            s.Missed = 0; why = "";
            // The picture can be a dot smaller than the window says it is. What is missing stays black.
            int x0 = Math.Max(0, part.X), y0 = Math.Max(0, part.Y), w = Math.Min(part.Width, s.CopyW - x0), h = Math.Min(part.Height, s.CopyH - y0);
            if (w < 1 || h < 1) { why = "the picture is too small"; return null; }
            Mapped m; Check(((Map)Call(context, 14, typeof(Map)))(context, s.Copy, 0, 1, 0, out m));
            try {
                var f = new RaidFrame(part.Width, part.Height);
                for (int y = 0; y < h; y++) Marshal.Copy(new IntPtr(m.Data.ToInt64() + (long)(y0 + y) * m.Row + x0 * 4), f.Px, y * f.W, w);
                return f;
            } finally { ((Unmap)Call(context, 15, typeof(Unmap)))(context, s.Copy, 0); }
        } catch (Exception e) {   // no such thing in this Windows, or the graphics driver has restarted
            Close(); why = "Windows gives no picture: " + e.Message; if (++failed >= 3) { Problem = e.Message; retry = DateTime.UtcNow.AddMinutes(1); }
            return null;
        }
    }

    // Stops looking at every window that is not one of these.
    public static void Keep(ICollection<IntPtr> windows) {
        var gone = new List<IntPtr>(); foreach (IntPtr h in Shots.Keys) if (!windows.Contains(h)) gone.Add(h);
        foreach (IntPtr h in gone) { Stop(Shots[h]); Shots.Remove(h); }
    }
    public static void Close() { Keep(new IntPtr[0]); Drop(ref pools); Drop(ref items); Drop(ref winDevice); Drop(ref context); Drop(ref device); }
}

// Whether anybody can see a window now. PrintWindow may only be used on one that nobody sees.
public static class RaidScreen {
    delegate uint Changed(IntPtr mine, uint kind, IntPtr setting);
    [StructLayout(LayoutKind.Sequential)] struct Listener { public Changed Call; public IntPtr Mine; }
    [DllImport("powrprof.dll")] static extern uint PowerSettingRegisterNotification(ref Guid setting, uint flags, ref Listener who, out IntPtr handle);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint otherwise);
    [DllImport("user32.dll")] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr d);
    static Listener listener; static bool listening; static volatile bool off;

    // Windows tells once at the start and then at every change whether the screen is off (0), on (1) or dimmed (2).
    static void Listen() {
        if (listening) return;
        listening = true; listener.Call = delegate(IntPtr mine, uint kind, IntPtr setting) { if (setting != IntPtr.Zero && kind == 0x8013) off = Marshal.ReadInt32(setting, 20) == 0; return 0; };
        Guid display = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47"); IntPtr handle; PowerSettingRegisterNotification(ref display, 2, ref listener, out handle);
    }
    public static bool Off { get { Listen(); return off; } }
    static bool Locked { get { IntPtr d = OpenInputDesktop(0, false, 1); if (d == IntPtr.Zero) return true; CloseDesktop(d); return false; } }
    public static bool Sees(IntPtr window) { return !Off && MonitorFromWindow(window, 0) != IntPtr.Zero && !Locked; }
}

public static class RaidReader {
    [StructLayout(LayoutKind.Sequential)] struct Box { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct Spot { public int X, Y; }
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref Spot p);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int what, out Box r, int size);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out Box r);
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c);

    public static int OldWay;   // how many pictures came from PrintWindow

    // The picture of a window's inside, or null with the reason in why, such as "minimized" or "not responding".
    public static RaidFrame Take(IntPtr hwnd, out string why) {
        why = "";
        if (IsIconic(hwnd)) { why = "minimized"; return null; }
        if (IsHungAppWindow(hwnd)) { why = "not responding"; return null; }   // PrintWindow could wait for it forever
        IntPtr before = IntPtr.Zero;
        try { before = SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
        try {
            Box c;
            if (!GetClientRect(hwnd, out c) || c.R < 200 || c.B < 150) { why = "no picture"; return null; }
            Box all; var corner = new Spot();   // the inside begins below the title bar
            if (ClientToScreen(hwnd, ref corner) && DwmGetWindowAttribute(hwnd, 9, out all, 16) == 0) {
                RaidFrame f = RaidCamera.Take(hwnd, new Rectangle(corner.X - all.L, corner.Y - all.T, c.R, c.B), out why); if (f != null) return f;
            }
            // PrintWindow makes the game flash white on some PCs, so never while somebody can see it. Windows before 1903 has nothing else.
            if (RaidScreen.Sees(hwnd) && Environment.OSVersion.Version.Build >= 18362) { if (why == "") why = "no picture"; return null; }
            OldWay++; why = "";
            using (var b = new Bitmap(c.R, c.B, PixelFormat.Format32bppRgb)) {
                bool ok;
                using (var g = Graphics.FromImage(b)) {
                    IntPtr dc = g.GetHdc();
                    try { ok = PrintWindow(hwnd, dc, 3); } finally { g.ReleaseHdc(dc); }   // only the inside, with what the graphics card drew
                }
                if (!ok) { why = "no picture"; return null; }
                return RaidFrame.FromBitmap(b);
            }
        } finally { if (before != IntPtr.Zero) SetThreadDpiAwarenessContext(before); }
    }

    // ---- lettering. The game's font is 7 dots high; every letter stands in a cell 8 dots wide.
    static readonly Dictionary<char, string[]> Font = MakeFont();
    static Dictionary<char, string[]> MakeFont() {
        var font = new Dictionary<char, string[]>();
        foreach (string line in new string[] {
            "A 0011100 0110110 1100011 1100011 1111111 1100011 1100011", "B 1111110 1100011 1100011 1111110 1100011 1100011 1111110",
            "C 0011110 0110011 1100000 1100000 1100000 0110011 0011110", "D 1111100 1100110 1100011 1100011 1100011 1100110 1111100",
            "E 1111111 1100000 1100000 1111110 1100000 1100000 1111111", "F 1111111 1100000 1100000 1111110 1100000 1100000 1100000",
            "G 0011111 0110000 1100000 1100111 1100011 0110011 0011111", "H 1100011 1100011 1100011 1111111 1100011 1100011 1100011",
            "I 111111 001100 001100 001100 001100 001100 111111", "J 0000011 0000011 0000011 0000011 0000011 1100011 0111110",
            "K 1100011 1100110 1101100 1111000 1111100 1101110 1100111", "L 110000 110000 110000 110000 110000 110000 111111",
            "M 1100011 1110111 1111111 1111111 1101011 1100011 1100011", "N 1100011 1110011 1111011 1111111 1101111 1100111 1100011",
            "O 0111110 1100011 1100011 1100011 1100011 1100011 0111110", "P 1111110 1100011 1100011 1100011 1111110 1100000 1100000",
            "Q 0111110 1100011 1100011 1100011 1101111 1100110 0111101", "R 1111110 1100011 1100011 1100111 1111100 1101110 1100111",
            "S 0111100 1100110 1100000 0111110 0000011 1100011 0111110", "T 111111 001100 001100 001100 001100 001100 001100",
            "U 1100011 1100011 1100011 1100011 1100011 1100011 0111110", "V 1100011 1100011 1100011 1110111 0111110 0011100 0001000",
            "W 1100011 1100011 1101011 1111111 1111111 1110111 1100011", "X 1100011 1110111 0111110 0011100 0111110 1110111 1100011",
            "Y 110011 110011 110011 011110 001100 001100 001100", "Z 1111111 0000111 0001110 0011100 0111000 1110000 1111111",
            "0 0011100 0100110 1100011 1100011 1100011 0110010 0011100", "1 001100 011100 001100 001100 001100 001100 111111",
            "2 0111110 1100011 0000111 0011110 0111100 1110000 1111111", "3 0111111 0000110 0001100 0011110 0000011 1100011 0111110",
            "4 0001110 0011110 0110110 1100110 1111111 0000110 0000110", "5 1111110 1100000 1111110 0000011 0000011 1100011 0111110",
            "6 0011110 0110000 1100000 1111110 1100011 1100011 0111110", "7 1111111 1100011 0000110 0001100 0011000 0011000 0011000",
            "8 0111100 1100010 1110010 0111100 1001111 1000011 0111110", "9 0111110 1100011 1100011 0111111 0000011 0000110 0111100",
            "+ 000000 001100 001100 111111 001100 001100 000000", "- 000000 000000 000000 111111 000000 000000 000000",
            ". 00 00 00 00 00 11 11", "% 1100001 1100010 0000100 0001000 0010000 0100011 1000011",
            ": 00 11 11 00 11 11 00", "! 11 11 11 11 11 00 11", "' 11 11 01 00 00 00 00" }) {
            string[] part = line.Split(' '); var rows = new string[7]; Array.Copy(part, 1, rows, 0, 7); font[part[0][0]] = rows;
        }
        return font;
    }

    static int Bright(int c) { return Math.Max((c >> 16) & 255, Math.Max((c >> 8) & 255, c & 255)); }
    static bool Gold(int c) { int r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255; return r > 190 && g > 150 && b < 110; }

    class Blob { public int X, W, Top, Bottom; public double L, R; }   // Bottom is the first row below it

    // One line of lettering between these rows. Two spaces stand for a wide gap, ? for something that is no letter.
    // whiteOnGold is for the banner, where the letters are white and what is behind them is bright too.
    public static string ReadLine(RaidFrame f, int x0, int x1, int y0, int y1, bool whiteOnGold) {
        x0 = Math.Max(0, x0); y0 = Math.Max(0, y0); x1 = Math.Min(f.W, x1); y1 = Math.Min(f.H, y1);
        int w = x1 - x0, h = y1 - y0;
        if (w < 8 || h < 5) return "";
        var v = new double[w, h]; int peak = 0; const int Dark = 18;   // the outline around every letter
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            int c = f.Px[(y0 + y) * f.W + x0 + x], b = whiteOnGold ? c & 255 : Bright(c);
            v[x, y] = b; if (b > peak) peak = b;
        }
        if (peak < 140) return "";
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) v[x, y] = Math.Max(0, Math.Min(1, (v[x, y] - Dark) / (peak - Dark)));
        return ReadLight(v, Kind.Any);
    }

    enum Kind { Any, Letters, Numbers }
    // Lettering as how much of every pixel is lit, 0 to 1.
    static string ReadLight(double[,] v, Kind kind) {
        int w = v.GetLength(0), h = v.GetLength(1);
        var blobs = new List<Blob>(); Blob now = null;
        for (int x = 0; x <= w; x++) {
            int top = -1, bottom = -1;
            if (x < w) for (int y = 0; y < h; y++) if (v[x, y] > .5) { if (top < 0) top = y; bottom = y + 1; }
            if (top >= 0) {
                if (now == null) { now = new Blob { X = x, Top = top, Bottom = bottom }; }
                now.W = x - now.X + 1; now.Top = Math.Min(now.Top, top); now.Bottom = Math.Max(now.Bottom, bottom);
            } else if (now != null) { blobs.Add(now); now = null; }
        }
        // A line can hold an icon and lettering of two sizes, so the icons cut it into parts and each part is read by itself.
        var high = new List<int>(); foreach (Blob b in blobs) if (b.Bottom - b.Top > 4) high.Add(b.Bottom - b.Top);
        if (high.Count == 0) return "";
        high.Sort(); int usual = high[high.Count / 2];
        var text = new StringBuilder(); var part = new List<Blob>();
        foreach (Blob b in blobs) {
            if (b.Bottom - b.Top <= usual * 1.35 || b.W <= usual * 1.4) { part.Add(b); continue; }
            text.Append(ReadPart(v, part, kind)).Append("  ?  "); part.Clear();
        }
        text.Append(ReadPart(v, part, kind));
        return Regex.Replace(text.ToString().Trim(), @"\s{3,}", "  ");
    }

    static string ReadPart(double[,] v, List<Blob> blobs, Kind kind) {
        // Commas and hyphens are higher or lower than the letters, so the height most of them share counts.
        int best = 0, lineTop = 0, lineBottom = 0;
        foreach (Blob a in blobs) {
            int votes = 0;
            foreach (Blob b in blobs) if (Math.Abs(a.Top - b.Top) <= 1 && Math.Abs(a.Bottom - b.Bottom) <= 1) votes += a.Top == b.Top && a.Bottom == b.Bottom ? 3 : 2;
            if (a.Bottom - a.Top > 5 && votes > best) { best = votes; lineTop = a.Top; lineBottom = a.Bottom; }
        }
        if (best == 0) return "";
        // Letters rarely start exactly at a pixel. How bright the pixels at an edge are tells how much of them the letter covers.
        var tops = new List<double>(); var bottoms = new List<double>();
        foreach (Blob b in blobs) {
            b.L = b.X + 1 - Edge(v, b.X, b.Top, b.Bottom, true) - Edge(v, b.X - 1, b.Top, b.Bottom, true);
            b.R = b.X + b.W - 1 + Edge(v, b.X + b.W - 1, b.Top, b.Bottom, true) + Edge(v, b.X + b.W, b.Top, b.Bottom, true);
            if (Math.Abs(b.Top - lineTop) > 1 || Math.Abs(b.Bottom - lineBottom) > 1) continue;
            tops.Add(b.Top + 1 - Edge(v, b.Top, b.X, b.X + b.W, false) - Edge(v, b.Top - 1, b.X, b.X + b.W, false));
            bottoms.Add(b.Bottom - 1 + Edge(v, b.Bottom - 1, b.X, b.X + b.W, false) + Edge(v, b.Bottom, b.X, b.X + b.W, false));
        }
        tops.Sort(); bottoms.Sort(); double exactTop = tops[tops.Count / 2], exactBottom = bottoms[bottoms.Count / 2];
        var steps = new List<double>(); int tall = lineBottom - lineTop;
        for (int i = 1; i < blobs.Count; i++) {
            Blob a = blobs[i - 1], b = blobs[i];
            if (Math.Abs(a.Top - lineTop) <= 1 && Math.Abs(b.Top - lineTop) <= 1 && a.W > tall * .5 && b.W > tall * .5 && b.X - a.X < tall * 1.7) steps.Add(b.L - a.L);
        }
        double dot = (exactBottom - exactTop) / 7.0;
        if (steps.Count > 0) { steps.Sort(); double sum = 0; int from = steps.Count / 4, to = steps.Count - from; for (int i = from; i < to; i++) sum += steps[i]; dot = sum / (to - from) / 8; }
        var text = new StringBuilder(); var word = new List<Guess>(); double end = -1;
        for (int n = 0; n < blobs.Count; n++) {
            Blob b = blobs[n];
            if (end >= 0) { double gap = (b.L - end) / dot; if (gap > 6.2) { Finish(word, text, kind); text.Append(gap > 15 ? "  " : " "); } }
            int cells = Math.Max(1, (int)Math.Round((b.R - b.L + dot) / (8 * dot)));
            if (cells == 1) {
                Guess one = ReadGlyph(v, b.L, b.R, exactTop, exactBottom, b, dot);
                // The thin line of a percent sign can break it into pieces: read everything in its cell as one.
                int last = n; while (one.Unclear && last + 1 < blobs.Count && blobs[last + 1].R - b.L < 8.4 * dot) last++;
                if (last > n) {
                    var all = new Blob { X = b.X, W = blobs[last].X + blobs[last].W - b.X, Top = b.Top, Bottom = b.Bottom, L = b.L, R = blobs[last].R };
                    one = ReadGlyph(v, all.L, all.R, exactTop, exactBottom, all, dot); n = last; b = all;
                }
                word.Add(one);
            } else for (int i = 0; i < cells; i++) {   // letters that touch
                double from = b.L + i * 8 * dot, to = i == cells - 1 ? b.R : from + 7 * dot;
                word.Add(ReadGlyph(v, from, Math.Max(from + dot, to), exactTop, exactBottom, b, dot));
            }
            end = b.R;
        }
        Finish(word, text, kind);
        return text.ToString();
    }

    // The brightest spot in one column (or row) of a letter, 0 when it is next to the picture's edge.
    static double Edge(double[,] v, int at, int from, int to, bool column) {
        if (at < 0 || at >= v.GetLength(column ? 0 : 1)) return 0;
        double most = 0; for (int i = from; i < to; i++) most = Math.Max(most, column ? v[at, i] : v[i, at]);
        return most;
    }

    // The letter and the number (or sign) a shape looks most like, and how far off each is.
    class Guess { public char Letter = '?', Digit = '?'; public double LetterOff = .5, DigitOff = .5; public bool Unclear { get { return Math.Min(LetterOff, DigitOff) > .2; } } }

    static Guess ReadGlyph(double[,] v, double x, double right, double top, double bottom, Blob blob, double dot) {
        double w = right - x, wide = w / dot; var guess = new Guess();
        if (wide < 4 && blob.Top >= top + (bottom - top) * .5 && blob.Bottom > bottom + .45 * dot) { guess.Digit = ','; guess.DigitOff = 0; return guess; }
        foreach (KeyValuePair<char, string[]> pair in Font) {
            int columns = pair.Value[0].Length; char sign = pair.Key;
            if (Math.Abs(wide - columns) > 1.8) continue;
            double off = 0;
            for (int r = 0; r < 7; r++) for (int c = 0; c < columns; c++) {
                double lit = Cover(v, x + w * c / columns, x + w * (c + 1) / columns, top + (bottom - top) * r / 7.0, top + (bottom - top) * (r + 1) / 7.0);
                off += Math.Abs(lit - (pair.Value[r][c] - '0'));
            }
            off = off / (7 * columns) + Math.Abs(wide - columns) * .015;
            if (off > .42) continue;
            bool letter = sign >= 'A' && sign <= 'Z', both = "-:!'".IndexOf(sign) >= 0;
            if ((letter || both) && off < guess.LetterOff) { guess.LetterOff = off; guess.Letter = sign; }
            if (!letter && off < guess.DigitOff) { guess.DigitOff = off; guess.Digit = sign; }
        }
        return guess;
    }

    // S and 5, O and 0 or B and 8 are hard to tell apart alone. A whole word is either a word or a number.
    static void Finish(List<Guess> word, StringBuilder text, Kind kind) {
        double letters = 0, digits = 0; foreach (Guess g in word) { letters += g.LetterOff; digits += g.DigitOff; }
        bool isWord = kind == Kind.Letters || (kind == Kind.Any && letters <= digits);
        foreach (Guess g in word) text.Append(isWord ? g.Letter : g.Digit);
        word.Clear();
    }

    // How much of this part of the picture is lit, 0 to 1.
    static double Cover(double[,] v, double x0, double x1, double y0, double y1) {
        double sum = 0, all = 0; int w = v.GetLength(0), h = v.GetLength(1);
        for (int y = Math.Max(0, (int)y0); y < y1 && y < h; y++) for (int x = Math.Max(0, (int)x0); x < x1 && x < w; x++) {
            double part = (Math.Min(x + 1, x1) - Math.Max(x, x0)) * (Math.Min(y + 1, y1) - Math.Max(y, y0));
            sum += part * v[x, y]; all += part;
        }
        return all > 0 ? sum / all : 0;
    }

    // ---- the grade and the percentage in the corner of a kept item's picture, both in the grade's own color
    static Rectangle Part(Rectangle r, double x0, double y0, double x1, double y1) {
        int l = r.X + (int)Math.Round(r.Width * x0), t = r.Y + (int)Math.Round(r.Height * y0);
        return new Rectangle(l, t, r.X + (int)Math.Round(r.Width * x1) - l, r.Y + (int)Math.Round(r.Height * y1) - t);
    }
    static Rectangle GradePart(Rectangle picture) { return Part(picture, .72, .075, .995, .255); }
    static Rectangle QualityPart(Rectangle picture) { return Part(picture, .52, .285, .995, .455); }

    // The most common bright color there, 0 when there is none.
    static int MainColor(RaidFrame f, Rectangle r) {
        var count = new Dictionary<int, int>(); int best = 0, most = 0;
        for (int y = r.Top; y < r.Bottom; y++) for (int x = r.Left; x < r.Right; x++) {
            int c = f.Px[y * f.W + x] & 0xffffff; if (Bright(c) < 170) continue;
            int key = c & 0xf0f0f0, n; count.TryGetValue(key, out n); count[key] = ++n; if (n > most) { most = n; best = c; }
        }
        return most >= 6 ? best : 0;
    }
    // How much of a pixel this color covers. Other colors count as nothing, however bright they are.
    static double Tint(int c, int color) {
        double r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255, R = (color >> 16) & 255, G = (color >> 8) & 255, B = color & 255;
        double part = (r * R + g * G + b * B) / (R * R + G * G + B * B), off = Math.Abs(r - part * R) + Math.Abs(g - part * G) + Math.Abs(b - part * B);
        return off > 75 ? 0 : Math.Max(0, Math.Min(1, (part - .07) / .93));
    }
    static string ReadTint(RaidFrame f, Rectangle r, int color, Kind kind) {
        var v = new double[r.Width, r.Height];
        for (int y = 0; y < r.Height; y++) for (int x = 0; x < r.Width; x++) v[x, y] = Tint(f.Px[(r.Y + y) * f.W + r.X + x], color);
        return ReadLight(v, kind);
    }
    static void ReadGrade(RaidFrame f, RaidReward got) {
        Rectangle whole = new Rectangle(0, 0, f.W, f.H); if (got.Picture.Width < 30 || !whole.Contains(got.Picture)) return;
        int color = MainColor(f, GradePart(got.Picture)); if (color == 0) return;
        string grade = ReadTint(f, GradePart(got.Picture), color, Kind.Letters), quality = ReadTint(f, QualityPart(got.Picture), color, Kind.Numbers);
        // The artwork behind it can leave a dot in front. An unclear digit must not turn 92% into 9%.
        Match m = Regex.Match(quality, @"(?:^|[^\d?])(\d{1,3})%$");
        if (m.Success && int.Parse(m.Groups[1].Value) <= 100) got.Quality = int.Parse(m.Groups[1].Value);
        if (Regex.IsMatch(grade, @"^[SABCDEF]{1,3}$") && got.Quality >= 0) got.Grade = grade;
        if (got.Grade == "") got.Quality = -1;   // half of it is worth nothing
    }

    // The item's picture without its frame, and without the grade: what is under the lettering is filled in from around it.
    public static Bitmap ItemPicture(RaidFrame f, RaidReward got) {
        int edge = Math.Max(1, (int)Math.Round(got.Picture.Width * .085)); Rectangle inside = Rectangle.Inflate(got.Picture, -edge, -edge);
        Bitmap cut = f.Cut(inside); int color = got.Salvaged || cut == null ? 0 : MainColor(f, GradePart(got.Picture));
        if (color == 0) return cut;
        RaidFrame p = RaidFrame.FromBitmap(cut); cut.Dispose(); var hole = new bool[p.Px.Length]; int left = 0, reach = Math.Max(1, (int)Math.Round(got.Picture.Width / 60.0));
        foreach (Rectangle part in new Rectangle[] { GradePart(got.Picture), QualityPart(got.Picture) })
            for (int y = part.Top; y < part.Bottom; y++) for (int x = part.Left; x < part.Right; x++) {
                if (Tint(f.Px[y * f.W + x], color) < .4) continue;
                for (int dy = -reach; dy <= reach; dy++) for (int dx = -reach; dx <= reach; dx++) {   // with its outline
                    int px = x + dx - inside.X, py = y + dy - inside.Y;
                    if (px >= 0 && py >= 0 && px < p.W && py < p.H && !hole[py * p.W + px]) { hole[py * p.W + px] = true; left++; }
                }
            }
        while (left > 0 && left < p.Px.Length) {   // from the rim inwards
            var fill = new List<int[]>();
            for (int i = 0; i < hole.Length; i++) {
                if (!hole[i]) continue;
                int r = 0, g = 0, b = 0, n = 0;
                for (int d = 0; d < 9; d++) {
                    int x = i % p.W + d % 3 - 1, y = i / p.W + d / 3 - 1; if (x < 0 || y < 0 || x >= p.W || y >= p.H || hole[y * p.W + x]) continue;
                    int c = p.Px[y * p.W + x]; r += (c >> 16) & 255; g += (c >> 8) & 255; b += c & 255; n++;
                }
                if (n > 0) fill.Add(new int[] { i, (r / n) << 16 | (g / n) << 8 | b / n });
            }
            foreach (int[] one in fill) { p.Px[one[0]] = one[1]; hole[one[0]] = false; left--; }
        }
        return p.Cut(new Rectangle(0, 0, p.W, p.H));
    }

    // ---- the popup. Everything is placed from its gold banner, which is 331 wide in a window of 944 x 599.
    static bool FindBanner(RaidFrame f, out double middle, out int top, out double k) {
        middle = 0; top = 0; k = 0;
        int left = (int)(f.W * .37), right = (int)(f.W * .63), run = 0;
        for (int y = 0; y < f.H * .6; y++) {
            run = Gold(f.Px[y * f.W + left]) && Gold(f.Px[y * f.W + right]) ? run + 1 : 0;
            if (run < 12) continue;
            top = y - 11; int row = (top + 3) * f.W;
            while (left > 0 && Gold(f.Px[row + left - 1])) left--;
            while (right < f.W - 1 && Gold(f.Px[row + right + 1])) right++;
            middle = (left + right) / 2.0; k = (right - left + 1) / 331.0;
            return k > .5 && k < 4;
        }
        return false;
    }

    public static readonly string[] Rarities = { "Divine", "Secret", "Limited", "Mythic", "Legendary", "Epic", "Rare", "Uncommon", "Common" };

    // The popup's lines from top to bottom, for tests and for looking into a problem.
    public static List<string> Lines(RaidFrame f) { var lines = new List<string>(); Parse(f, lines); return lines; }

    // What the popup says, or null when there is none.
    public static RaidReward Read(RaidFrame f) { return Parse(f, null); }

    static RaidReward Parse(RaidFrame f, List<string> log) {
        double cx, k; int top;
        if (!FindBanner(f, out cx, out top, out k)) return null;
        string title = ReadLine(f, (int)(cx - 150 * k), (int)(cx + 150 * k), top + (int)(5 * k), top + (int)(33 * k), true);
        if (log != null) log.Add("title: " + title);
        if (!Near(title.Replace(" ", ""), "RAIDCLEARED!", 3)) return null;
        var got = new RaidReward(); var after = new List<string>(); var before = new List<string>(); bool pictured = false;
        int x0 = Math.Max(0, (int)(cx - 224 * k)), x1 = Math.Min(f.W, (int)(cx + 224 * k)), start = -1, y0 = top + (int)(47 * k), y1 = Math.Min(f.H, top + (int)(420 * k));
        got.Panel = new Rectangle((int)(cx - 236 * k), top - (int)(2 * k), (int)(472 * k), (int)(398 * k));
        for (int y = y0; y <= y1; y++) {
            int lit = 0;
            if (y < y1) for (int x = x0; x < x1; x++) if (Bright(f.Px[y * f.W + x]) > 150) lit++;
            // The buttons are wide and solid. Nothing below them belongs to the reward.
            if (lit > (x1 - x0) * .6) break;
            if (lit > 0) { if (start < 0) start = y; continue; }
            if (start < 0) continue;
            int high = y - start; int from = start; start = -1;
            if (high < 5 * k || (high > 40 * k && pictured)) continue;   // a button
            if (high > 60 * k && !pictured) {
                pictured = true; int l = f.W, r = 0;
                for (int x = x0; x < x1; x++) if (Bright(f.Px[(from + high / 2) * f.W + x]) > 150) { l = Math.Min(l, x); r = Math.Max(r, x); }
                got.Picture = new Rectangle(l, from, r - l + 1, high);
                if (log != null) log.Add("picture: " + got.Picture);
                continue;
            }
            string text = ReadLine(f, x0, x1, from - 1, y + 1, false);
            if (log != null) log.Add(text);
            (pictured ? after : before).Add(text);
        }
        Match m;
        foreach (string line in before) {
            if ((m = Regex.Match(line, @"^\S{6} \S\S (\d+)[:?](\d\d)$")).Success) got.Seconds = int.Parse(m.Groups[1].Value) * 60 + int.Parse(m.Groups[2].Value);
            else if ((m = Regex.Match(line, @"^(.+?)\s+-\s+(.+)$")).Success && got.Boss == "") { got.Boss = Nice(Settle(m.Groups[1].Value)); got.Level = Nice(Settle(m.Groups[2].Value)); }
        }
        var name = new List<string>(); var stats = new List<string>(); var loot = new List<string>();
        foreach (string line in after.Count > 0 ? after : before) {
            string rarity = got.Rarity == "" ? RarityOf(line) : "";
            if (rarity != "") {
                got.Rarity = rarity;
                string rest = Regex.Replace(line, @"^\S+\s*-?\s*", "");
                m = Regex.Match(rest, @"^(\S{4} \S{8} \S{3}) ([\d,]+) \S{3,4}$");
                if (m.Success && Near(m.Groups[1].Value, "AUTO SALVAGED FOR", 5) && Number(m.Groups[2].Value) > 0) { got.Salvaged = true; got.Salvage = Number(m.Groups[2].Value); }
                else { got.Note = Nice(rest); if (rest.Contains("SALVAGED")) { got.Salvaged = true; got.Problem = "salvage"; } }
            } else if (line.StartsWith("AUTO RAID")) { }
            else if (Regex.IsMatch(line, @"\+[\d.,]+ [G?][E?][M?][S?](\s|$)") || (loot.Count > 0 && line.Contains("+"))) {
                foreach (Match one in Regex.Matches(line, @"\+([\d.,]+) ([A-Z0-9' ?-]+?)(?=\s{2}|\s*\?|\s*\+|$)")) {
                    long count = Number(one.Groups[1].Value); string what = Settle(one.Groups[2].Value);
                    if (what == "GEMS") got.Gems += count; else if (count > 0) loot.Add(count + " " + Nice(what));
                }
            } else if (pictured && got.Rarity == "") name.Add(line);
            else if (line.StartsWith("+") || line.StartsWith("?")) foreach (string one in Regex.Split(line, @"\s{2,}")) if (one.IndexOf(' ') > 0) stats.Add(Stat(one));
        }
        got.Item = Nice(Settle(string.Join(" ", name.ToArray())));
        got.Stats = string.Join(", ", stats.ToArray());
        got.Loot = string.Join(", ", loot.ToArray());
        if (pictured && !got.Salvaged) ReadGrade(f, got);
        if (pictured && (got.Item == "" || got.Item.Contains("?"))) got.Problem = "name";
        else if (pictured && got.Rarity == "") got.Problem = "rarity";
        else if (got.Boss == "" || got.Boss.Contains("?")) got.Problem = "boss";
        else if (got.Gems == 0) got.Problem = "gems";
        else if (!pictured && log == null) got.Problem = "";   // a raid without an item
        return got;
    }

    static string RarityOf(string line) {
        string word = line.Split(' ')[0], found = "";
        foreach (string one in Rarities) if (Fits(word, one.ToUpperInvariant())) { if (found != "") return ""; found = one; }
        return found;
    }

    // Names that were read without a doubt before. They fill in a letter that is unclear this time.
    static readonly HashSet<string> Known = new HashSet<string> { "GEMS", "LARGE XP SCROLLS", "ABYSS", "SIEGE GOLEM", "OWL EMPRESS", "ARSENAL HORROR" };
    public static void Learn(string name) { name = name.ToUpperInvariant().Trim(); if (name != "" && name.IndexOf('?') < 0) lock (Known) Known.Add(name); }
    static string Settle(string text) {
        text = Regex.Replace(text.Trim(), @"\s+", " ");
        if (text.IndexOf('?') < 0) return text;
        string found = null;
        lock (Known) foreach (string one in Known) if (Fits(text, one)) { if (found != null) return text; found = one; }
        return found ?? text;
    }
    // The same letters, with at most two in five unclear.
    static bool Fits(string text, string name) {
        if (text.Length != name.Length) return false;
        int unclear = 0; for (int i = 0; i < text.Length; i++) if (text[i] == '?') unclear++; else if (text[i] != name[i]) return false;
        return unclear <= name.Length * .4;
    }

    static readonly string[] StatNames = { "HP", "ATK", "Defense", "Dodge", "Crit", "Crit DMG", "ATK Speed", "Special DMG", "Energy", "Lifesteal", "Healing" };
    // +11,1? DEFENSE -> +11.1% Defense. Only a percent sign can follow a number there, and it is thin enough to break into pieces.
    static string Stat(string text) {
        int cut = text.IndexOf(' '); string name = text.Substring(cut + 1), number = Regex.Replace(text.Substring(0, cut), @"(?<=\d),(?=\d(\D|$))", ".");
        number = Regex.Replace(number, @"^(\+\d+(?:\.\d)?)[?'%][?'%.]*$", "$1%");
        foreach (string one in StatNames) if (Near(name, one.ToUpperInvariant(), one.Length > 3 ? 1 : 0)) return number + " " + one;
        return number + " " + Nice(name);
    }

    static long Number(string text) {
        long n; return Regex.IsMatch(text, @"^\d{1,3}([.,]\d{3})*$|^\d+$") && long.TryParse(text.Replace(",", "").Replace(".", ""), out n) ? n : 0;
    }

    // The same length, and at most this many letters different.
    static bool Near(string a, string b, int most) {
        if (a.Length != b.Length) return false;
        int off = 0; for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) off++;
        return off <= most;
    }

    // MASK OF THE OWL EMPRESS -> Mask of the Owl Empress, the way the price list writes names.
    public static string Nice(string text) {
        string[] words = Regex.Replace(text.Trim(), @"\s+", " ").ToLowerInvariant().Split(' ');
        for (int i = 0; i < words.Length; i++) {
            if (words[i].Length == 0 || (i > 0 && Array.IndexOf(new string[] { "of", "the", "and", "in", "for", "to", "a" }, words[i]) >= 0)) continue;
            words[i] = words[i] == "xp" || words[i] == "hp" || words[i] == "atk" ? words[i].ToUpperInvariant() : char.ToUpperInvariant(words[i][0]) + words[i].Substring(1);
        }
        return string.Join(" ", words);
    }
}
