// Passive, zero-flash watcher for Elemental Rush VICTORY! / DEFEATED... modals.
// Uses its own isolated Windows.Graphics.Capture session (separate from RaidCamera in RaidReader.cs)
// and falls back to screen-DC BitBlt when WGC is unavailable. Never calls PrintWindow, never clicks,
// and never steals focus. Compatible with C# 5 (PowerShell 5.1 Add-Type).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Threading;

public class ElementalReading {
    public string Account = "";
    public string State = "";   // "", "victory", "victory_nokeys", "defeated"
    public string Reason = "";
    public bool CanSee;
    public bool NeedsAction;
    public long Hwnd;
}

public static class ElementalWatch {
    const int PollMs = 600;

    [StructLayout(LayoutKind.Sequential)] struct Box { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct Spot { public int X, Y; }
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

    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref Spot p);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int what, out Box r, int size);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out Box r);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c);
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll")] static extern bool BitBlt(IntPtr dst, int dx, int dy, int w, int h, IntPtr src, int sx, int sy, uint rop);

    [DllImport("d3d11.dll")] static extern int D3D11CreateDevice(IntPtr adapter, int driver, IntPtr software, uint flags, IntPtr levels, uint count, uint sdk, out IntPtr device, out int level, out IntPtr context);
    [DllImport("d3d11.dll")] static extern int CreateDirect3D11DeviceFromDXGIDevice(IntPtr dxgi, out IntPtr device);
    [DllImport("combase.dll")] static extern int RoGetActivationFactory(IntPtr name, ref Guid kind, out IntPtr factory);
    [DllImport("combase.dll", CharSet = CharSet.Unicode)] static extern int WindowsCreateString(string text, int length, out IntPtr made);
    [DllImport("combase.dll")] static extern int WindowsDeleteString(IntPtr made);

    // Self-contained WGC session manager (isolated from RaidCamera).
    static class Camera {
        const string Item = "79C3F95B-31F7-4EC2-A464-632EF5D30760";
        const string ItemForWindow = "3628E81B-3CAC-4C60-B7F4-23CE0E0C3356";
        const string Pools = "589B103F-6BBC-5DF5-A991-02E28B3B66D5";
        const string Session2 = "2C39AE40-7D2E-5044-804E-8B6799D4CF9E";
        const string Session3 = "F2CDD966-22AE-5EA1-9596-3A289344C3BE";
        const string Closable = "30D5A829-7FA4-4026-83BB-D75BAE4EA99E";
        const string Direct3DDevice = "A37624AB-8D5F-4650-9D3E-9EAE3D9BC670";
        const string DxgiDevice = "54EC77FA-1377-44E6-8C32-88FD5F44C84C";
        const string DxgiAccess = "A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1";
        const string Texture2D = "6F15AAF2-D208-4E89-9AB4-489535D34F9C";
        const int Bgra = 87;

        class Shot { public IntPtr Item, Pool, Session, Copy; public Size Size; public int CopyW, CopyH; public bool HasFrame; }
        static readonly Dictionary<IntPtr, Shot> Shots = new Dictionary<IntPtr, Shot>();
        static IntPtr device, context, winDevice, items, pools;
        static int failed;
        static DateTime retry = DateTime.MinValue;

        static Delegate Call(IntPtr thing, int slot, Type kind) {
            return Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(Marshal.ReadIntPtr(thing), slot * IntPtr.Size), kind);
        }
        static void Check(int result) { if (result < 0) Marshal.ThrowExceptionForHR(result, new IntPtr(-1)); }
        static IntPtr As(IntPtr thing, string kind) {
            Guid id = new Guid(kind); IntPtr r;
            return Marshal.QueryInterface(thing, ref id, out r) < 0 ? IntPtr.Zero : r;
        }
        static void Drop(ref IntPtr thing) { if (thing != IntPtr.Zero) Marshal.Release(thing); thing = IntPtr.Zero; }
        static void End(ref IntPtr thing) {
            if (thing == IntPtr.Zero) return;
            IntPtr c = As(thing, Closable);
            if (c != IntPtr.Zero) { ((Do)Call(c, 6, typeof(Do)))(c); Marshal.Release(c); }
            Drop(ref thing);
        }
        static IntPtr Factory(string name, string kind) {
            IntPtr text, r; Guid id = new Guid(kind);
            Check(WindowsCreateString(name, name.Length, out text));
            try { Check(RoGetActivationFactory(text, ref id, out r)); return r; }
            finally { WindowsDeleteString(text); }
        }
        static void Prepare() {
            if (pools != IntPtr.Zero) return;
            items = Factory("Windows.Graphics.Capture.GraphicsCaptureItem", ItemForWindow);
            int level, made = D3D11CreateDevice(IntPtr.Zero, 1, IntPtr.Zero, 0x20, IntPtr.Zero, 0, 7, out device, out level, out context);
            if (made < 0) Check(D3D11CreateDevice(IntPtr.Zero, 5, IntPtr.Zero, 0x20, IntPtr.Zero, 0, 7, out device, out level, out context));
            IntPtr dxgi = As(device, DxgiDevice), plain = IntPtr.Zero;
            try { Check(CreateDirect3D11DeviceFromDXGIDevice(dxgi, out plain)); winDevice = As(plain, Direct3DDevice); }
            finally { Drop(ref dxgi); Drop(ref plain); }
            pools = Factory("Windows.Graphics.Capture.Direct3D11CaptureFramePool", Pools);
        }
        static Shot Start(IntPtr hwnd) {
            var s = new Shot(); Guid kind = new Guid(Item);
            try {
                Check(((ForWindow)Call(items, 3, typeof(ForWindow)))(items, hwnd, ref kind, out s.Item));
                Check(((GetSize)Call(s.Item, 7, typeof(GetSize)))(s.Item, out s.Size));
                Check(((NewPool)Call(pools, 6, typeof(NewPool)))(pools, winDevice, Bgra, 1, s.Size, out s.Pool));
                Check(((NewSession)Call(s.Pool, 10, typeof(NewSession)))(s.Pool, s.Item, out s.Session));
                string[] parts = new string[] { Session2, Session3 };
                for (int i = 0; i < parts.Length; i++) {
                    IntPtr p = As(s.Session, parts[i]);
                    if (p != IntPtr.Zero) { ((Put)Call(p, 7, typeof(Put)))(p, 0); Marshal.Release(p); }
                }
                Check(((Do)Call(s.Session, 6, typeof(Do)))(s.Session));
            } catch { StopShot(s); throw; }
            Shots[hwnd] = s;
            return s;
        }
        static void StopShot(Shot s) { End(ref s.Session); End(ref s.Pool); Drop(ref s.Item); Drop(ref s.Copy); }
        static bool Next(Shot s) {
            IntPtr frame, surface = IntPtr.Zero, access = IntPtr.Zero, texture = IntPtr.Zero; Size size;
            Check(((Get)Call(s.Pool, 7, typeof(Get)))(s.Pool, out frame));
            if (frame == IntPtr.Zero) return false;
            try {
                Check(((GetSize)Call(frame, 8, typeof(GetSize)))(frame, out size));
                if (size.W == s.Size.W && size.H == s.Size.H) {
                    Check(((Get)Call(frame, 6, typeof(Get)))(frame, out surface));
                    access = As(surface, DxgiAccess);
                    Guid kind = new Guid(Texture2D);
                    Check(((GetAs)Call(access, 3, typeof(GetAs)))(access, ref kind, out texture));
                    Texture t; ((Describe)Call(texture, 10, typeof(Describe)))(texture, out t);
                    if (s.Copy == IntPtr.Zero || s.CopyW != (int)t.W || s.CopyH != (int)t.H) {
                        Drop(ref s.Copy);
                        t.Usage = 3; t.Bind = 0; t.Cpu = 0x20000; t.Misc = 0;
                        Check(((NewTexture)Call(device, 5, typeof(NewTexture)))(device, ref t, IntPtr.Zero, out s.Copy));
                        s.CopyW = (int)t.W; s.CopyH = (int)t.H;
                    }
                    ((Copy)Call(context, 47, typeof(Copy)))(context, s.Copy, texture);
                    s.HasFrame = true;
                    return true;
                }
            } finally { Drop(ref texture); Drop(ref access); Drop(ref surface); End(ref frame); }
            s.Size = size;
            if (size.W > 0 && size.H > 0) Check(((ResizePool)Call(s.Pool, 6, typeof(ResizePool)))(s.Pool, winDevice, Bgra, 1, size));
            return false;
        }

        public static int[] Take(IntPtr hwnd, Rectangle part, out string why) {
            why = "";
            if (DateTime.UtcNow < retry) { why = "camera unavailable"; return null; }
            try {
                Prepare();
                Shot s;
                bool first = !Shots.TryGetValue(hwnd, out s);
                if (first) s = Start(hwnd);
                bool got = Next(s);
                for (int wait = first ? 100 : 12; !got && wait > 0; wait--) {
                    Thread.Sleep(5);
                    got = Next(s);
                }
                failed = 0;
                // Reuse last copied frame if game pixels were unchanged since last poll (static modal stays detectable).
                if (!s.HasFrame || s.Copy == IntPtr.Zero) { why = "no picture yet"; return null; }
                int x0 = Math.Max(0, part.X), y0 = Math.Max(0, part.Y);
                int w = Math.Min(part.Width, s.CopyW - x0), h = Math.Min(part.Height, s.CopyH - y0);
                if (w < 1 || h < 1) { why = "picture too small"; return null; }
                Mapped m;
                Check(((Map)Call(context, 14, typeof(Map)))(context, s.Copy, 0, 1, 0, out m));
                try {
                    int[] px = new int[part.Width * part.Height];
                    for (int y = 0; y < h; y++) {
                        Marshal.Copy(new IntPtr(m.Data.ToInt64() + (long)(y0 + y) * m.Row + x0 * 4), px, y * part.Width, w);
                    }
                    return px;
                } finally {
                    ((Unmap)Call(context, 15, typeof(Unmap)))(context, s.Copy, 0);
                }
            } catch (Exception e) {
                Close();
                why = e.Message;
                if (++failed >= 3) retry = DateTime.UtcNow.AddMinutes(1);
                return null;
            }
        }

        public static void Keep(ICollection<IntPtr> windows) {
            var gone = new List<IntPtr>();
            foreach (IntPtr h in Shots.Keys) if (!windows.Contains(h)) gone.Add(h);
            for (int i = 0; i < gone.Count; i++) { StopShot(Shots[gone[i]]); Shots.Remove(gone[i]); }
        }
        public static void Close() {
            Keep(new IntPtr[0]);
            Drop(ref pools); Drop(ref items); Drop(ref winDevice); Drop(ref context); Drop(ref device);
        }
    }

    static bool Near(int[] px, int w, int h, double dx, double dy, int rgb, int tol) {
        int x = (int)Math.Round(dx), y = (int)Math.Round(dy);
        if (x < 0 || y < 0 || x >= w || y >= h) return false;
        int c = px[y * w + x];
        return Math.Abs(((c >> 16) & 255) - ((rgb >> 16) & 255)) <= tol
            && Math.Abs(((c >> 8) & 255) - ((rgb >> 8) & 255)) <= tol
            && Math.Abs((c & 255) - (rgb & 255)) <= tol;
    }

    static bool TitleBand(int[] px, int w, int h, bool gold, out double bx, out int by, out int bw) {
        bx = 0; by = 0; bw = 0;
        if (w < 200 || h < 150) return false;
        int left = (int)(w * 0.37), right = (int)(w * 0.63);
        int maxY = (int)(h * 0.70);
        int rows = 0;
        for (int y = 0; y < maxY; y++) {
            int rowOff = y * w;
            int cl = px[rowOff + left], cr = px[rowOff + right];
            int rl = (cl >> 16) & 255, gl = (cl >> 8) & 255, bl = cl & 255;
            int rr = (cr >> 16) & 255, gr = (cr >> 8) & 255, br = cr & 255;
            bool hitL = gold ? (rl > 190 && gl > 150 && bl < 110) : (rl > 150 && gl < 80 && bl < 100);
            bool hitR = gold ? (rr > 190 && gr > 150 && br < 110) : (rr > 150 && gr < 80 && br < 100);
            if (hitL && hitR) {
                rows++;
                if (rows == 12) {
                    int top = y - 11;
                    int sampleOff = (top + 3) * w;
                    int l = left, r = right;
                    while (l > 0) {
                        int c = px[sampleOff + l - 1];
                        int rc = (c >> 16) & 255, gc = (c >> 8) & 255, bc = c & 255;
                        if (!(gold ? (rc > 190 && gc > 150 && bc < 110) : (rc > 150 && gc < 80 && bc < 100))) break;
                        l--;
                    }
                    while (r < w - 1) {
                        int c = px[sampleOff + r + 1];
                        int rc = (c >> 16) & 255, gc = (c >> 8) & 255, bc = c & 255;
                        if (!(gold ? (rc > 190 && gc > 150 && bc < 110) : (rc > 150 && gc < 80 && bc < 100))) break;
                        r++;
                    }
                    bx = (l + r) / 2.0;
                    by = top;
                    bw = r - l + 1;
                    return true;
                }
            } else {
                rows = 0;
            }
        }
        return false;
    }

    static bool RedNotice(int[] px, int w, int h, double bx, int by, int bw) {
        int y0 = Math.Max(0, (int)Math.Round(by + 0.96 * bw));
        int y1 = Math.Min(h - 1, (int)Math.Round(by + 1.20 * bw));
        int x0 = Math.Max(0, (int)Math.Round(bx - 0.68 * bw));
        int x1 = Math.Min(w - 1, (int)Math.Round(bx + 0.68 * bw));
        if (y1 <= y0 || x1 <= x0) return false;
        double scale = bw / 342.0;
        int minPx = Math.Max(20, (int)Math.Round(scale * scale * 45.0));
        int cnt = 0;
        for (int y = y0; y <= y1; y++) {
            int rowOff = y * w;
            for (int x = x0; x <= x1; x++) {
                int c = px[rowOff + x];
                int r = (c >> 16) & 255, g = (c >> 8) & 255, bl = c & 255;
                if (r > 180 && g < 90 && bl < 95 && r > g * 2) {
                    if (++cnt >= minPx) return true;
                }
            }
        }
        return false;
    }

    static bool NoKeys(int[] px, int w, int h, double bx, int by, int bw) {
        if (RedNotice(px, w, h, bx, by, bw)) return true;
        int y0 = Math.Max(0, (int)Math.Round(by + 0.842 * bw));
        int y1 = Math.Min(h - 1, (int)Math.Round(by + 0.874 * bw));
        int lx0 = Math.Max(0, (int)Math.Round(bx - 0.62 * bw));
        int lx1 = Math.Min(w - 1, (int)Math.Round(bx - 0.48 * bw));
        int rx0 = Math.Max(0, (int)Math.Round(bx + 0.48 * bw));
        int rx1 = Math.Min(w - 1, (int)Math.Round(bx + 0.62 * bw));
        if (y1 <= y0 || lx1 <= lx0 || rx1 <= rx0) return false;
        double scale = bw / 342.0;
        int minPx = Math.Max(6, (int)Math.Round(scale * scale * 18.0));
        int leftCnt = 0, rightCnt = 0;
        for (int y = y0; y <= y1; y++) {
            int rowOff = y * w;
            for (int x = lx0; x <= lx1; x++) {
                int c = px[rowOff + x];
                int r = (c >> 16) & 255, g = (c >> 8) & 255, bl = c & 255;
                if (r > 180 && g > 140 && bl < 130 && (r - bl) > 50) leftCnt++;
            }
            for (int x = rx0; x <= rx1; x++) {
                int c = px[rowOff + x];
                int r = (c >> 16) & 255, g = (c >> 8) & 255, bl = c & 255;
                if (r > 180 && g > 140 && bl < 130 && (r - bl) > 50) rightCnt++;
            }
            if (leftCnt >= minPx && rightCnt >= minPx) return true;
        }
        return false;
    }

    // Pure detector matching ElementalRush.ahk: returns "", "victory", "victory_nokeys", or "defeated".
    public static string Detect(int[] px, int w, int h) {
        if (px == null || w < 200 || h < 150 || px.Length < w * h) return "";
        double[] retryDxs = new double[] { -0.50, -0.411, -0.32 };
        double[] bossDxs = new double[] { -0.10, 0.0, 0.10 };
        double[] infDxs = new double[] { 0.32, 0.411, 0.50 };
        double[] dys = new double[] { 0.649, 0.719 };
        for (int pass = 0; pass < 2; pass++) {
            bool gold = (pass == 0);
            double bx; int by, bw;
            if (!TitleBand(px, w, h, gold, out bx, out by, out bw) || bw < 140) continue;
            bool ok = true;
            for (int j = 0; j < dys.Length && ok; j++) {
                double y = by + dys[j] * bw;
                for (int i = 0; i < retryDxs.Length && ok; i++) ok = Near(px, w, h, bx + retryDxs[i] * bw, y, 0xD48022, 48);
                for (int i = 0; i < bossDxs.Length && ok; i++) ok = Near(px, w, h, bx + bossDxs[i] * bw, y, 0x7D54D5, 48);
                for (int i = 0; i < infDxs.Length && ok; i++) ok = Near(px, w, h, bx + infDxs[i] * bw, y, 0x329F66, 48);
            }
            if (!ok) continue;
            if (gold) return NoKeys(px, w, h, bx, by, bw) ? "victory_nokeys" : "victory";
            return "defeated";
        }
        return "";
    }

    static int[] GrabScreen(IntPtr hwnd, out int w, out int h, out string why) {
        w = 0; h = 0; why = "";
        Box c;
        if (!GetClientRect(hwnd, out c) || c.R < 200 || c.B < 150) { why = "no picture"; return null; }
        Spot corner = new Spot();
        if (!ClientToScreen(hwnd, ref corner)) { why = "no picture"; return null; }
        w = c.R; h = c.B;
        IntPtr src = GetDC(IntPtr.Zero);
        if (src == IntPtr.Zero) { why = "no picture"; return null; }
        IntPtr dst = CreateCompatibleDC(src);
        IntPtr bmp = IntPtr.Zero;
        try {
            using (var managed = new Bitmap(w, h, PixelFormat.Format32bppRgb)) {
                bmp = managed.GetHbitmap();
                IntPtr old = SelectObject(dst, bmp);
                bool ok = BitBlt(dst, 0, 0, w, h, src, corner.X, corner.Y, 0x00CC0020);
                SelectObject(dst, old);
                if (!ok) { why = "no picture"; return null; }
                using (var copy = Image.FromHbitmap(bmp)) {
                    var px = new int[w * h];
                    var d = copy.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
                    try {
                        for (int y = 0; y < h; y++) Marshal.Copy(new IntPtr(d.Scan0.ToInt64() + (long)y * d.Stride), px, y * w, w);
                    } finally {
                        copy.UnlockBits(d);
                    }
                    return px;
                }
            }
        } catch (Exception e) {
            why = e.Message;
            return null;
        } finally {
            if (bmp != IntPtr.Zero) DeleteObject(bmp);
            if (dst != IntPtr.Zero) DeleteDC(dst);
            ReleaseDC(IntPtr.Zero, src);
        }
    }

    static int[] CaptureClient(IntPtr hwnd, out int w, out int h, out string why) {
        w = 0; h = 0; why = "";
        if (!IsWindow(hwnd)) { why = "window closed"; return null; }
        if (IsIconic(hwnd)) { why = "minimized"; return null; }
        if (IsHungAppWindow(hwnd)) { why = "not responding"; return null; }
        IntPtr before = IntPtr.Zero;
        try { before = SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
        try {
            Box c;
            if (!GetClientRect(hwnd, out c) || c.R < 200 || c.B < 150) { why = "no picture"; return null; }
            w = c.R; h = c.B;
            Box all; Spot corner = new Spot();
            if (ClientToScreen(hwnd, ref corner) && DwmGetWindowAttribute(hwnd, 9, out all, 16) == 0) {
                int[] px = Camera.Take(hwnd, new Rectangle(corner.X - all.L, corner.Y - all.T, w, h), out why);
                if (px != null) return px;
            }
            return GrabScreen(hwnd, out w, out h, out why);
        } finally {
            if (before != IntPtr.Zero) SetThreadDpiAwarenessContext(before);
        }
    }

    class TargetEntry {
        public string Account = "";
        public long Hwnd;
        public string State = "";
        public string Reason = "";
        public bool CanSee;
        public bool NeedsAction;
        public bool SeenNoneSinceHandled = true;
        public DateTime CooldownUntilUtc = DateTime.MinValue;
    }

    static readonly object Gate = new object();
    static readonly Dictionary<string, TargetEntry> Targets = new Dictionary<string, TargetEntry>(StringComparer.Ordinal);
    static Thread worker;
    static volatile bool stop;
    static volatile bool anyPending;

    public static bool Running { get { return worker != null && worker.IsAlive; } }

    public static void SetTargets(string[] accounts, long[] hwnds) {
        int count = (accounts == null || hwnds == null) ? 0 : Math.Min(accounts.Length, hwnds.Length);
        bool needStart = false;
        bool needStop = false;
        lock (Gate) {
            var keep = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < count; i++) {
                string name = accounts[i];
                if (string.IsNullOrEmpty(name)) continue;
                keep.Add(name);
                TargetEntry entry;
                if (!Targets.TryGetValue(name, out entry)) {
                    entry = new TargetEntry();
                    entry.Account = name;
                    Targets[name] = entry;
                }
                if (entry.Hwnd != hwnds[i]) {
                    entry.Hwnd = hwnds[i];
                    entry.State = "";
                    entry.NeedsAction = false;
                    entry.SeenNoneSinceHandled = true;
                }
            }
            var remove = new List<string>();
            foreach (string key in Targets.Keys) if (!keep.Contains(key)) remove.Add(key);
            for (int i = 0; i < remove.Count; i++) Targets.Remove(remove[i]);

            if (Targets.Count > 0) {
                if (worker == null || !worker.IsAlive) {
                    stop = false;
                    needStart = true;
                }
            } else {
                anyPending = false;
                needStop = true;
            }
        }
        if (needStop) {
            Stop();
        } else if (needStart) {
            worker = new Thread(RunLoop);
            worker.IsBackground = true;
            worker.Priority = ThreadPriority.BelowNormal;
            worker.Name = "ElementalWatch";
            worker.Start();
        }
    }

    public static void MarkHandled(string account, int cooldownMs) {
        if (string.IsNullOrEmpty(account)) return;
        lock (Gate) {
            TargetEntry entry;
            if (Targets.TryGetValue(account, out entry)) {
                entry.SeenNoneSinceHandled = false;
                entry.NeedsAction = false;
                entry.CooldownUntilUtc = DateTime.UtcNow.AddMilliseconds(Math.Max(0, cooldownMs));
            }
            RecomputePending();
        }
    }

    public static bool HasPending() {
        return anyPending;
    }

    public static ElementalReading[] Snapshot() {
        lock (Gate) {
            var list = new ElementalReading[Targets.Count];
            int i = 0;
            foreach (TargetEntry e in Targets.Values) {
                var r = new ElementalReading();
                r.Account = e.Account;
                r.Hwnd = e.Hwnd;
                r.State = e.State;
                r.Reason = e.Reason;
                r.CanSee = e.CanSee;
                r.NeedsAction = e.NeedsAction;
                list[i++] = r;
            }
            return list;
        }
    }

    public static void Stop() {
        stop = true;
        Thread t = worker;
        if (t != null && t.IsAlive && Thread.CurrentThread != t) {
            t.Join(2500);
        }
        worker = null;
        anyPending = false;
    }

    static void RecomputePending() {
        bool found = false;
        foreach (TargetEntry e in Targets.Values) {
            if (e.NeedsAction) { found = true; break; }
        }
        anyPending = found;
    }

    static void RunLoop() {
        try {
            while (!stop) {
                var sw = System.Diagnostics.Stopwatch.StartNew();
                var snap = new List<KeyValuePair<string, long>>();
                lock (Gate) {
                    foreach (TargetEntry e in Targets.Values) snap.Add(new KeyValuePair<string, long>(e.Account, e.Hwnd));
                }
                var liveHwnds = new List<IntPtr>();
                for (int i = 0; i < snap.Count && !stop; i++) {
                    string name = snap[i].Key;
                    IntPtr hwnd = new IntPtr(snap[i].Value);
                    if (hwnd == IntPtr.Zero) {
                        lock (Gate) {
                            TargetEntry e;
                            if (Targets.TryGetValue(name, out e)) {
                                e.CanSee = false; e.Reason = "not running"; e.State = ""; e.NeedsAction = false;
                                e.SeenNoneSinceHandled = true;
                            }
                        }
                        continue;
                    }
                    liveHwnds.Add(hwnd);
                    int w, h; string why;
                    int[] px = CaptureClient(hwnd, out w, out h, out why);
                    DateTime now = DateTime.UtcNow;
                    if (px == null) {
                        lock (Gate) {
                            TargetEntry e;
                            if (Targets.TryGetValue(name, out e) && e.Hwnd == snap[i].Value) {
                                e.CanSee = false; e.Reason = why; e.NeedsAction = false;
                            }
                        }
                        continue;
                    }
                    string state = Detect(px, w, h);
                    lock (Gate) {
                        TargetEntry e;
                        if (Targets.TryGetValue(name, out e) && e.Hwnd == snap[i].Value) {
                            e.CanSee = true;
                            e.Reason = "";
                            e.State = state;
                            if (state == "") {
                                e.SeenNoneSinceHandled = true;
                                e.NeedsAction = false;
                            } else {
                                bool cooled = (now >= e.CooldownUntilUtc);
                                bool ready = cooled && (e.SeenNoneSinceHandled || now >= e.CooldownUntilUtc.AddSeconds(4));
                                e.NeedsAction = ready;
                            }
                        }
                    }
                }
                Camera.Keep(liveHwnds);
                lock (Gate) { RecomputePending(); }
                while (!stop && sw.ElapsedMilliseconds < PollMs) Thread.Sleep(40);
            }
        } finally {
            Camera.Close();
            anyPending = false;
        }
    }
}
