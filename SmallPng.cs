using System; using System.Collections.Generic; using System.Drawing; using System.Drawing.Imaging; using System.IO; using System.IO.Compression; using System.Runtime.InteropServices;
// Writes a picture as a PNG with at most 256 colors. That is about a quarter of the size Windows makes of it.
public static class SmallPng {
    static uint[] crcs;
    static void Chunk(Stream to, string name, byte[] data, int length) {
        if (crcs == null) { var t = new uint[256]; for (uint n = 0; n < 256; n++) { uint c = n; for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1; t[n] = c; } crcs = t; }
        var head = new byte[] { (byte)(length >> 24), (byte)(length >> 16), (byte)(length >> 8), (byte)length, (byte)name[0], (byte)name[1], (byte)name[2], (byte)name[3] };
        uint crc = 0xFFFFFFFF;
        for (int i = 4; i < 8; i++) crc = crcs[(crc ^ head[i]) & 255] ^ (crc >> 8);
        for (int i = 0; i < length; i++) crc = crcs[(crc ^ data[i]) & 255] ^ (crc >> 8);
        crc ^= 0xFFFFFFFF;
        to.Write(head, 0, 8); to.Write(data, 0, length); to.Write(new byte[] { (byte)(crc >> 24), (byte)(crc >> 16), (byte)(crc >> 8), (byte)crc }, 0, 4);
    }
    class Box { public List<int> Colors; public int Shift; public long Weight; public int Range; }
    static Box MakeBox(List<int> colors, Dictionary<int, int> counts) {
        var box = new Box { Colors = colors }; int[] low = { 255, 255, 255 }, high = { 0, 0, 0 };
        foreach (int c in colors) { box.Weight += counts[c]; for (int k = 0; k < 3; k++) { int v = (c >> (8 * k)) & 255; if (v < low[k]) low[k] = v; if (v > high[k]) high[k] = v; } }
        for (int k = 0; k < 3; k++) if (high[k] - low[k] > box.Range) { box.Range = high[k] - low[k]; box.Shift = 8 * k; }
        return box;
    }
    // The colors that cover the most pixels stay exact (background, text, lines); the others are grouped.
    static List<int> Choose(Dictionary<int, int> counts, int most, int exact) {
        var all = new List<int>(counts.Keys);
        if (all.Count <= most) return all;
        all.Sort((a, b) => counts[b] != counts[a] ? counts[b].CompareTo(counts[a]) : a.CompareTo(b));
        var chosen = all.GetRange(0, exact); var boxes = new List<Box> { MakeBox(all.GetRange(exact, all.Count - exact), counts) };
        while (boxes.Count < most - exact) {
            Box widest = null; double best = 0;
            foreach (var b in boxes) { double score = b.Range * Math.Sqrt(b.Weight); if (b.Colors.Count > 1 && score > best) { best = score; widest = b; } }
            if (widest == null) break;
            int shift = widest.Shift; widest.Colors.Sort((a, b) => ((a >> shift) & 255) != ((b >> shift) & 255) ? ((a >> shift) & 255).CompareTo((b >> shift) & 255) : a.CompareTo(b));
            long half = 0; int cut = 0; while (cut < widest.Colors.Count - 1 && half * 2 < widest.Weight) half += counts[widest.Colors[cut++]];
            boxes.Remove(widest); boxes.Add(MakeBox(widest.Colors.GetRange(0, cut), counts)); boxes.Add(MakeBox(widest.Colors.GetRange(cut, widest.Colors.Count - cut), counts));
        }
        foreach (var b in boxes) { double r = 0, g = 0, u = 0; foreach (int c in b.Colors) { int n = counts[c]; r += (double)n * ((c >> 16) & 255); g += (double)n * ((c >> 8) & 255); u += (double)n * (c & 255); }
            chosen.Add(((int)Math.Round(r / b.Weight) << 16) | ((int)Math.Round(g / b.Weight) << 8) | (int)Math.Round(u / b.Weight)); }
        return chosen;
    }
    public static byte[] Write(Bitmap picture, int most) {
        int w = picture.Width, h = picture.Height; var data = picture.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb); byte[] raw; int stride;
        try { stride = data.Stride; raw = new byte[stride * h]; Marshal.Copy(data.Scan0, raw, 0, raw.Length); } finally { picture.UnlockBits(data); }
        var counts = new Dictionary<int, int>(); int last = -1, run = 0;
        for (int y = 0; y < h; y++) for (int x = 0, p = y * stride; x < w; x++, p += 3) {
            int c = raw[p] | raw[p + 1] << 8 | raw[p + 2] << 16;
            if (c == last) { run++; continue; }
            if (run > 0) { int n; counts.TryGetValue(last, out n); counts[last] = n + run; }
            last = c; run = 1;
        }
        { int n; counts.TryGetValue(last, out n); counts[last] = n + run; }
        var colors = Choose(counts, most, Math.Min(32, most / 4)); var place = new Dictionary<int, byte>();
        foreach (int c in counts.Keys) { int near = 0, gap = int.MaxValue; for (int i = 0; i < colors.Count && gap > 0; i++) { int r = ((c >> 16) & 255) - ((colors[i] >> 16) & 255), g = ((c >> 8) & 255) - ((colors[i] >> 8) & 255), b = (c & 255) - (colors[i] & 255), d = 2 * r * r + 4 * g * g + b * b; if (d < gap) { gap = d; near = i; } } place[c] = (byte)near; }
        uint s1 = 1, s2 = 0; var zipped = new MemoryStream(); zipped.WriteByte(0x78); zipped.WriteByte(0x9C);
        using (var zip = new DeflateStream(zipped, CompressionLevel.Optimal, true)) {
            var line = new byte[w + 1]; last = -1; byte at = 0;
            for (int y = 0; y < h; y++) {
                for (int x = 0, p = y * stride; x < w; x++, p += 3) { int c = raw[p] | raw[p + 1] << 8 | raw[p + 2] << 16; if (c != last) { at = place[c]; last = c; } line[x + 1] = at; }
                foreach (byte v in line) { s1 += v; if (s1 >= 65521) s1 -= 65521; s2 += s1; if (s2 >= 65521) s2 -= 65521; }
                zip.Write(line, 0, line.Length);
            }
        }
        foreach (int n in new[] { 24, 16, 8, 0 }) zipped.WriteByte((byte)((((ulong)s2 << 16) | s1) >> n));
        var file = new MemoryStream(); file.Write(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }, 0, 8);
        Chunk(file, "IHDR", new byte[] { (byte)(w >> 24), (byte)(w >> 16), (byte)(w >> 8), (byte)w, (byte)(h >> 24), (byte)(h >> 16), (byte)(h >> 8), (byte)h, 8, 3, 0, 0, 0 }, 13);
        var table = new byte[colors.Count * 3]; for (int i = 0; i < colors.Count; i++) { table[3 * i] = (byte)(colors[i] >> 16); table[3 * i + 1] = (byte)(colors[i] >> 8); table[3 * i + 2] = (byte)colors[i]; }
        Chunk(file, "PLTE", table, table.Length); Chunk(file, "IDAT", zipped.GetBuffer(), (int)zipped.Length); Chunk(file, "IEND", new byte[0], 0);
        return file.ToArray();
    }
}
