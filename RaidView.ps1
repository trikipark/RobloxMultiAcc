# Built-in Raid Rewards view and passive watcher for Multi Roblox Manager.
# Reuses RaidReader.cs and RaidWatch.cs directly (does NOT dot-source RaidCards.ps1 or RaidRewards.ps1,
# because RaidCards.ps1 defines New-Card which collides with MultiRoblox.ps1's own New-Card).

$script:RaidReady = $false
$script:RaidProblem = ''
try {
    if (-not ('RaidWatch' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'RaidReader.cs'), (Join-Path $PSScriptRoot 'RaidWatch.cs') -ReferencedAssemblies System.Drawing
    }
    $script:RaidReady = $true
} catch {
    $script:RaidReady = $false
    $script:RaidProblem = "$_"
}

$script:RaidRarities = 'Divine', 'Secret', 'Limited', 'Mythic', 'Legendary', 'Epic', 'Rare', 'Uncommon', 'Common'
$script:RaidSpans = [ordered]@{
    h = @{ Short = '1h';  Text = 'Last hour'; Hours = 1 }
    d = @{ Short = '24h'; Text = '24 hours';  Hours = 24 }
    w = @{ Short = '7d';  Text = '7 days';    Hours = 168 }
}
$script:RaidViewState = @{
    Span          = 'd'
    Account       = ''
    View          = 'summary'
    Page          = 1
    Loaded        = $false
    FileStamp     = ''
    ConfigStamp   = ''
    LinksSig      = ''
    StatusSig     = ''
    LastRenderUtc      = [datetime]::MinValue
    LastUnreadAlertUtc = [datetime]::MinValue
    Dirty              = $true
    SnapshotTemp  = ''
    SnapshotDir   = ''
    AccountItems  = @()
    Controls           = $null
}
$script:RaidBotCfgCache = @{ Path = ''; Stamp = ''; Configured = $false }
$script:RaidIconCache = @{}

# ---- custom dark controls (matching MultiRoblox.ps1 palette and crisp typography)
if (-not ('RaidChipButton' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

public static class RaidPalette {
    public static readonly Color Bg       = Color.FromArgb(0, 0, 0);
    public static readonly Color CardBg   = Color.FromArgb(12, 12, 12);
    public static readonly Color RowHover = Color.FromArgb(14, 15, 18);
    public static readonly Color RowSel   = Color.FromArgb(20, 22, 28);
    public static readonly Color Line     = Color.FromArgb(29, 31, 36);
    public static readonly Color RowLine  = Color.FromArgb(22, 24, 28);
    public static readonly Color Strong   = Color.FromArgb(216, 220, 228);
    public static readonly Color Text     = Color.FromArgb(200, 204, 212);
    public static readonly Color Muted    = Color.FromArgb(143, 149, 160);
    public static readonly Color Label    = Color.FromArgb(132, 138, 148);
    public static readonly Color Green    = Color.FromArgb(134, 184, 156);
    public static readonly Color Amber    = Color.FromArgb(211, 177, 114);
    public static readonly Color IconBg   = Color.FromArgb(25, 18, 48);

    static readonly Color[] DivineColors = new Color[] {
        Color.FromArgb(255, 90, 110),
        Color.FromArgb(255, 210, 74),
        Color.FromArgb(95, 240, 138),
        Color.FromArgb(79, 214, 255),
        Color.FromArgb(183, 123, 255),
        Color.FromArgb(255, 150, 220)
    };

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
        Color c = RarityColor(rarity);
        return new SolidBrush(c);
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

    public static StringFormat MakeFormat() {
        var sf = new StringFormat(StringFormat.GenericTypographic);
        sf.FormatFlags = StringFormatFlags.NoWrap | StringFormatFlags.NoClip;
        sf.Trimming = StringTrimming.EllipsisCharacter;
        return sf;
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
        Size sz = TextRenderer.MeasureText(Text ?? "", Font, new Size(int.MaxValue, int.MaxValue), TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
        Width = Math.Max(36, sz.Width + padX * 2);
        Invalidate();
    }

    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : RaidPalette.Bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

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

        TextRenderer.DrawText(g, Text ?? "", Font, new Rectangle(0, 0, Width, Height), fg, fill,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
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
        g.Clear(Parent != null ? Parent.BackColor : RaidPalette.Bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;

        int n = Math.Min(Labels != null ? Labels.Length : 0, Values != null ? Values.Length : 0);
        if (n <= 0) return;

        Font lf = LabelFont ?? Font;
        Font vf = ValueFont ?? Font;
        Font cvf = CompactValueFont ?? vf;

        using (var sf = RaidPalette.MakeFormat())
        using (var lblBr = new SolidBrush(Color.FromArgb(111, 117, 130)))
        using (var valBr = new SolidBrush(RaidPalette.Strong)) {
            float[] widths = new float[n];
            Font useVf = vf;
            float gap = 38f;

            for (int attempt = 0; attempt < 3; attempt++) {
                float sum = 0f;
                for (int i = 0; i < n; i++) {
                    float lw = (float)Math.Ceiling(g.MeasureString(Labels[i] ?? "", lf, PointF.Empty, sf).Width + 1f);
                    float vw = (float)Math.Ceiling(g.MeasureString(Values[i] ?? "", useVf, PointF.Empty, sf).Width + 1f);
                    widths[i] = Math.Max(lw, vw);
                    sum += widths[i];
                }
                float total = sum + gap * (n - 1);
                if (total <= Width - 2f) break;
                if (attempt == 0) gap = 24f;
                else if (attempt == 1) { useVf = cvf; gap = 22f; }
            }

            float lh = lf.GetHeight(g);
            float vh = useVf.GetHeight(g);
            float x = 0f;
            float labelY = 4f;
            float valueY = labelY + lh + 3f;

            for (int i = 0; i < n; i++) {
                if (x >= Width - 8f) break;
                float room = Math.Max(12f, Math.Min(widths[i] + 2f, Width - x));
                g.DrawString(Labels[i] ?? "", lf, lblBr, new RectangleF(x, labelY, room, lh + 2f), sf);
                g.DrawString(Values[i] ?? "", useVf, valBr, new RectangleF(x, valueY, room, vh + 2f), sf);
                x += widths[i] + gap;
            }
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

    void DrawTracked(Graphics g, string text, Font f, Brush br, float x, float y, float track, StringFormat sf, out float endX) {
        float cur = x;
        for (int i = 0; i < text.Length; i++) {
            char c = text[i];
            if (c == ' ') {
                cur += f.Size * 0.36f;
                continue;
            }
            string ch = c.ToString();
            float cw = g.MeasureString(ch, f, PointF.Empty, sf).Width;
            g.DrawString(ch, f, br, cur, y, sf);
            cur += cw + (i < text.Length - 1 ? track : 0f);
        }
        endX = cur;
    }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : RaidPalette.Bg);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;

        Font tf = TitleFont ?? Font;
        Font mf = MetaFont ?? Font;
        tab0Rect = RectangleF.Empty; tab1Rect = RectangleF.Empty; rightRect = RectangleF.Empty;

        using (var sf = RaidPalette.MakeFormat())
        using (var activeBr = new SolidBrush(RaidPalette.Strong))
        using (var dimTabBr = new SolidBrush(Color.FromArgb(97, 103, 115)))
        using (var hovTabBr = new SolidBrush(Color.FromArgb(174, 180, 192)))
        using (var labelBr = new SolidBrush(RaidPalette.Label))
        using (var metaBr = new SolidBrush(Color.FromArgb(100, 106, 118)))
        using (var metaHovBr = new SolidBrush(RaidPalette.Strong))
        using (var pen = new Pen(RaidPalette.Line, 1f)) {
            float ty = (Height - 6f - tf.GetHeight(g)) / 2f;
            string t0 = (LeftTitle ?? "").ToUpperInvariant();

            if (SwitchMode) {
                Brush b0 = ActiveTab == 0 ? activeBr : (hoverZone == 0 ? hovTabBr : dimTabBr);
                float end0;
                DrawTracked(g, t0, tf, b0, 0f, ty, 0.5f, sf, out end0);
                tab0Rect = new RectangleF(0f, 0f, Math.Max(20f, end0 + 2f), Height);

                string t1 = (SecondTitle ?? "").ToUpperInvariant();
                if (!string.IsNullOrEmpty(t1)) {
                    float x1 = end0 + 16f;
                    Brush b1 = ActiveTab == 1 ? activeBr : (hoverZone == 1 ? hovTabBr : dimTabBr);
                    float end1;
                    DrawTracked(g, t1, tf, b1, x1, ty, 0.5f, sf, out end1);
                    tab1Rect = new RectangleF(x1 - 2f, 0f, Math.Max(20f, end1 - x1 + 4f), Height);
                }
            } else {
                float end0;
                DrawTracked(g, t0, tf, labelBr, 0f, ty, 0.5f, sf, out end0);
            }

            if (!string.IsNullOrEmpty(RightText)) {
                float rw = (float)Math.Ceiling(g.MeasureString(RightText, mf, PointF.Empty, sf).Width + 1f);
                float rx = Width - rw;
                float ry = (Height - 6f - mf.GetHeight(g)) / 2f;
                Brush rb = RightClickable ? (hoverZone == 2 ? metaHovBr : new SolidBrush(Color.FromArgb(158, 164, 176))) : metaBr;
                bool disposeRb = RightClickable && hoverZone != 2;
                try {
                    g.DrawString(RightText, mf, rb, new RectangleF(rx, ry, rw + 1f, mf.GetHeight(g) + 2f), sf);
                } finally {
                    if (disposeRb) rb.Dispose();
                }
                rightRect = new RectangleF(rx - 4f, 0f, rw + 8f, Height);
            }

            g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
        }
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
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;

        Font nf = NameFont ?? Font;
        Font subF = SubFont ?? Font;
        Font rf = RightFont ?? subF;

        using (var sf = RaidPalette.MakeFormat())
        using (var nameBr = new SolidBrush(RaidPalette.Strong))
        using (var subBr = new SolidBrush(Color.FromArgb(108, 114, 126)))
        using (var rightBr = new SolidBrush(RaidPalette.Muted)) {
            float padX = 6f;
            float rightEdge = Width - 6f;
            float rw = 0f;
            if (!string.IsNullOrEmpty(RightText)) {
                rw = Math.Min(Math.Max(50f, Width * 0.45f), (float)Math.Ceiling(g.MeasureString(RightText, rf, PointF.Empty, sf).Width + 1f));
                float rh = rf.GetHeight(g);
                g.DrawString(RightText, rf, rightBr, new RectangleF(rightEdge - rw, (Height - rh) / 2f, rw + 1f, rh + 2f), sf);
            }
            float leftRoom = Math.Max(40f, rightEdge - padX - (rw > 0f ? rw + 10f : 0f));
            float nh = nf.GetHeight(g);
            float sh = subF.GetHeight(g);
            g.DrawString(AccountName ?? "", nf, nameBr, new RectangleF(padX, 8f, leftRoom, nh + 2f), sf);
            if (!string.IsNullOrEmpty(SubText)) {
                g.DrawString(SubText, subF, subBr, new RectangleF(padX, 8f + nh + 2f, leftRoom, sh + 2f), sf);
            }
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
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;

        using (var sf = RaidPalette.MakeFormat())
        using (var strongBr = new SolidBrush(RaidPalette.Strong))
        using (var primaryBr = new SolidBrush(RaidPalette.Text))
        using (var mutedBr = new SolidBrush(RaidPalette.Muted))
        using (var labelBr = new SolidBrush(RaidPalette.Label))
        using (var rightPrimBr = new SolidBrush(RightPrimaryColor)) {
            Font pf = PrimaryFont ?? Font;
            Font subF = SubFont ?? Font;
            Font rarF = RarityFont ?? Font;
            Font rtF = RightFont ?? pf;

            float padX = 8f;
            float rightEdge = Width - 8f;
            float leftX = padX;

            if (!ShowIcon) {
                float rightW = 0f;
                if (!string.IsNullOrEmpty(RightPrimary)) {
                    rightW = Math.Min(Math.Max(60f, Width * 0.6f), (float)Math.Ceiling(g.MeasureString(RightPrimary, rtF, PointF.Empty, sf).Width + 1f));
                    float rh = rtF.GetHeight(g);
                    g.DrawString(RightPrimary, rtF, rightPrimBr, new RectangleF(rightEdge - rightW, (Height - rh) / 2f, rightW + 1f, rh + 2f), sf);
                }
                float leftRoom = Math.Max(40f, rightEdge - leftX - (rightW > 0f ? rightW + 14f : 0f));
                float ph = pf.GetHeight(g);
                g.DrawString(PrimaryText ?? "", pf, Clickable ? strongBr : mutedBr,
                    new RectangleF(leftX, (Height - ph) / 2f, leftRoom, ph + 2f), sf);
            } else {
                float boxSize = IconSize;
                float boxY = string.IsNullOrEmpty(StatsText) ? (Height - boxSize) / 2f : 8f;
                DrawIconBox(g, leftX, boxY, boxSize, 6f);
                leftX += boxSize + 12f;

                float r1W = 0f, r2W = 0f;
                if (!string.IsNullOrEmpty(RightPrimary))
                    r1W = Math.Min(180f, (float)Math.Ceiling(g.MeasureString(RightPrimary, rtF, PointF.Empty, sf).Width + 1f));
                if (!string.IsNullOrEmpty(RightSecondary))
                    r2W = Math.Min(220f, (float)Math.Ceiling(g.MeasureString(RightSecondary, subF, PointF.Empty, sf).Width + 1f));

                float line1Mid = string.IsNullOrEmpty(StatsText) ? 16.5f : 17f;
                float line2Mid = string.IsNullOrEmpty(StatsText) ? 33.5f : 34f;
                float line3Mid = 50f;

                if (r1W > 0f) {
                    float h = rtF.GetHeight(g);
                    g.DrawString(RightPrimary, rtF, rightPrimBr, new RectangleF(rightEdge - r1W, line1Mid - h / 2f, r1W + 1f, h + 2f), sf);
                }
                if (r2W > 0f) {
                    float h = subF.GetHeight(g);
                    g.DrawString(RightSecondary, subF, labelBr, new RectangleF(rightEdge - r2W, line2Mid - h / 2f, r2W + 1f, h + 2f), sf);
                }

                float nameRoom = Math.Max(40f, rightEdge - leftX - (r1W > 0f ? r1W + 12f : 0f));
                float nh = pf.GetHeight(g);
                g.DrawString(PrimaryText ?? "", pf, primaryBr, new RectangleF(leftX, line1Mid - nh / 2f, nameRoom, nh + 2f), sf);

                float metaX = leftX;
                float metaLimit = rightEdge - (r2W > 0f ? r2W + 12f : 0f);
                if (!string.IsNullOrEmpty(Rarity)) {
                    string rText = Rarity.ToUpperInvariant();
                    float total = 0f;
                    float[] widths = new float[rText.Length];
                    for (int i = 0; i < rText.Length; i++) {
                        widths[i] = g.MeasureString(rText[i].ToString(), rarF, PointF.Empty, sf).Width + 0.5f;
                        total += widths[i];
                    }
                    if (metaX + total <= metaLimit + 2f) {
                        using (var rBr = RaidPalette.RarityBrush(Rarity, metaX, total)) {
                            float rh = rarF.GetHeight(g);
                            float curX = metaX;
                            for (int i = 0; i < rText.Length; i++) {
                                g.DrawString(rText[i].ToString(), rarF, rBr, curX, line2Mid - rh / 2f, sf);
                                curX += widths[i];
                            }
                        }
                        metaX += total;
                    }
                }
                if (!string.IsNullOrEmpty(SubText) && metaX < metaLimit - 12f) {
                    string sep = string.IsNullOrEmpty(Rarity) ? SubText : "  \u00B7  " + SubText;
                    float sh = subF.GetHeight(g);
                    g.DrawString(sep, subF, mutedBr, new RectangleF(metaX, line2Mid - sh / 2f, Math.Max(10f, metaLimit - metaX), sh + 2f), sf);
                }

                if (!string.IsNullOrEmpty(StatsText)) {
                    float stH = subF.GetHeight(g);
                    float stRoom = Math.Max(40f, rightEdge - leftX);
                    g.DrawString(StatsText, subF, mutedBr, new RectangleF(leftX, line3Mid - stH / 2f, stRoom, stH + 2f), sf);
                }
            }
        }

        if (ShowBottomBorder) {
            using (var pen = new Pen(RaidPalette.RowLine, 1f))
                g.DrawLine(pen, 0, Height - 1, Width, Height - 1);
        }
    }

    void DrawIconBox(Graphics g, float x, float y, float size, float radius) {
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
    readonly Timer watch = new Timer();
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

# ---- pure helpers (testable offline without UI)
function Get-RaidViewFolder {
    if ($script:RaidViewState.SnapshotDir) { return [string]$script:RaidViewState.SnapshotDir }
    if ($script:IsPreview) { return $PSScriptRoot }
    if ($script:ConfigPath) { return Split-Path -Parent $script:ConfigPath }
    return $PSScriptRoot
}

function Get-RaidRewardsFilePath {
    return Join-Path (Get-RaidViewFolder) 'raid-rewards.txt'
}

function Get-RaidViewSum([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA1]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
}

function Get-RaidBotMutexName([string]$folder) {
    $norm = [IO.Path]::GetFullPath($folder).TrimEnd('\', '/').ToLowerInvariant()
    $hash = (Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($norm))).Substring(0, 16)
    return "Local\MultiRoblox-RaidBotWatch-$hash"
}

function Test-RaidBotActive([string]$folder = '') {
    if (-not $folder) { $folder = Get-RaidViewFolder }
    $m = $null
    try {
        $m = [Threading.Mutex]::OpenExisting((Get-RaidBotMutexName $folder))
        return $true
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch {
        return $false
    } finally {
        if ($m) { $m.Dispose() }
    }
}

function Get-RaidBotConfigPath([string]$root = '') {
    if (-not $root) { $root = $PSScriptRoot }
    return Join-Path $root 'config.raidbot.json'
}

function Get-RaidBotLockMutexName([string]$configPath) {
    $hash = Get-RaidViewSum ([Text.Encoding]::UTF8.GetBytes($configPath.ToLowerInvariant()))
    return "RaidBot-$hash"
}

function Test-RaidBotConfigured([string]$configPath = '') {
    if (-not $configPath) { $configPath = Get-RaidBotConfigPath }
    $stamp = Get-RaidLogStamp $configPath
    if ($script:RaidBotCfgCache.Path -eq $configPath -and $script:RaidBotCfgCache.Stamp -eq $stamp) {
        return [bool]$script:RaidBotCfgCache.Configured
    }
    $ok = $false
    if ($stamp) {
        try {
            $j = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $hasToken = ("$($j.Token)" -match '(?<![\w:-])\d{6,}:[A-Za-z0-9_-]{30,}')
            $hasAdmin = ("$($j.Admin)".Trim() -match '^\d+$')
            $ok = [bool]($hasToken -and $hasAdmin)
        } catch {
            $ok = $false
        }
    }
    $script:RaidBotCfgCache.Path = $configPath
    $script:RaidBotCfgCache.Stamp = $stamp
    $script:RaidBotCfgCache.Configured = $ok
    return $ok
}

function Test-RaidBotRunning([string]$configPath = '') {
    if (-not $configPath) { $configPath = Get-RaidBotConfigPath }
    $m = $null
    try {
        $m = [Threading.Mutex]::OpenExisting((Get-RaidBotLockMutexName $configPath))
        return $true
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch {
        return $false
    } finally {
        if ($m) { $m.Dispose() }
    }
}

function Format-RaidViewCount($number) {
    return ([long]$number).ToString('N0', [Globalization.CultureInfo]::InvariantCulture)
}

function Format-RaidViewGrade($item) {
    if ($item -and $item.Grade) { return "$($item.Grade) $($item.Quality)%" }
    return ''
}

function Sort-RaidViewItems($items) {
    return @($items | Sort-Object {
        $place = [array]::IndexOf($script:RaidRarities, [string]$_.Rarity)
        if ($place -lt 0) { -1 } else { $place }
    }, { -$_.Count }, Name)
}

function Get-RaidViewPicturePath([string]$folder, [string]$name, [string]$rarity, [bool]$preferDark = $false) {
    if (-not $folder -or -not $name -or -not $script:RaidReady) { return '' }
    $order = if ($preferDark) { @($true, $false) } else { @($false, $true) }
    $picDir = Join-Path $folder 'raid-pictures'
    foreach ($dark in $order) {
        $p = Join-Path $picDir ([RaidWatch]::PictureName($name, $rarity, $dark))
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return ''
}

function Get-RaidViewIcon([string]$path) {
    if (-not $path) { return $null }
    if ($script:RaidIconCache.ContainsKey($path)) { return $script:RaidIconCache[$path] }
    try {
        $bytes = [IO.File]::ReadAllBytes($path)
        $ms = New-Object IO.MemoryStream(, $bytes)
        try {
            $tmp = [Drawing.Image]::FromStream($ms)
            try {
                $bmp = New-Object Drawing.Bitmap($tmp)
                $script:RaidIconCache[$path] = $bmp
                return $bmp
            } finally { $tmp.Dispose() }
        } finally { $ms.Dispose() }
    } catch {
        return $null
    }
}

function Clear-RaidIconCache {
    foreach ($k in @($script:RaidIconCache.Keys)) {
        try { if ($script:RaidIconCache[$k]) { $script:RaidIconCache[$k].Dispose() } } catch { }
    }
    $script:RaidIconCache.Clear()
}

function Save-RaidViewUnreadPopup($drop, [string]$folder) {
    if (-not $drop -or -not $drop.Popup -or -not $folder) { return }
    $dir = Join-Path $folder 'raid-unread'
    [void](New-Item -ItemType Directory -Path $dir -Force)
    if (@(Get-ChildItem -LiteralPath $dir -Filter '*.png' -ErrorAction SilentlyContinue).Count -lt 30) {
        $name = "$($drop.Reward.At.ToString('yyyyMMdd-HHmmss'))-$($drop.Reward.Problem).png"
        [IO.File]::WriteAllBytes((Join-Path $dir $name), $drop.Popup)
    }
}

function Get-RaidViewAlertLevel {
    $lvl = if ($script:Cfg -and $script:Cfg.RaidAlerts) { "$($script:Cfg.RaidAlerts)" } else { 'best' }
    if ($lvl -in 'best', 'mythic', 'off') { return $lvl }
    return 'best'
}

function Get-RaidViewAlertLabel([string]$level = '') {
    if (-not $level) { $level = Get-RaidViewAlertLevel }
    return @{ best = 'Alerts: the best'; mythic = 'Alerts: all Mythics'; off = 'Alerts: off' }[$level]
}

function Step-RaidViewAlertLevel {
    $next = switch (Get-RaidViewAlertLevel) {
        'best'   { 'mythic' }
        'mythic' { 'off' }
        default  { 'best' }
    }
    if (-not $script:Cfg) { $script:Cfg = @{} }
    $script:Cfg.RaidAlerts = $next
    if (Get-Command Save-Config -ErrorAction SilentlyContinue) { Save-Config }
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Test-RaidViewRareDrop($reward, [string]$level = '') {
    if (-not $level) { $level = Get-RaidViewAlertLevel }
    if (-not $reward -or $level -eq 'off' -or $reward.Salvaged) { return $false }
    $place = [array]::IndexOf($script:RaidRarities, [string]$reward.Rarity)
    $mythic = [array]::IndexOf($script:RaidRarities, 'Mythic')
    return $place -ge 0 -and $place -lt ($mythic + [int]($level -eq 'mythic' -or $reward.Grade -like 'S*'))
}

function Format-RaidViewDropAlert($drop) {
    $reward = $drop.Reward
    $unread = $reward.Problem -in 'name', 'rarity'
    $grade = Format-RaidViewGrade $reward
    $lines = @(
        if ($unread) { "$($reward.Account) got something I could not read." }
        else {
            "$($reward.Account) got $($reward.Item) ($($reward.Rarity))$(if ($grade) { ", $grade" })"
            if ($reward.Stats) { $reward.Stats }
        }
        if ($reward.Boss) { "$($reward.Boss)$(if ($reward.Level) { ", $($reward.Level)" })" }
    )
    return ($lines -join "`n")
}

function Send-RaidViewDesktopAlert($drop, [bool]$isUnread = $false) {
    $reward = $drop.Reward
    $msg = Format-RaidViewDropAlert $drop
    if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
        $flat = ($msg -replace '\r?\n', ' · ')
        Write-Log "Raid ($($reward.Account)): $flat"
    }
    if ($script:notify -and -not $script:IsSnapshot -and $script:notify.Visible) {
        try {
            $title = if ($isUnread) { 'Raid drop (unreadable)' } else { "Rare drop · $($reward.Account)" }
            $script:notify.ShowBalloonTip(6000, $title, $msg, [System.Windows.Forms.ToolTipIcon]::Info)
        } catch { }
    }
}

function Get-RaidUnreadPopupPath($drop, [string]$folder) {
    if (-not $drop -or -not $folder -or -not $drop.Problem) { return '' }
    $p = Join-Path (Join-Path $folder 'raid-unread') "$($drop.At.ToString('yyyyMMdd-HHmmss'))-$($drop.Problem).png"
    if (Test-Path -LiteralPath $p) { return $p }
    return ''
}

function Get-RaidViewSnapshot([datetime]$nowUtc, [string]$span = 'd', [string]$account = '') {
    if (-not $script:RaidSpans.Contains($span)) { $span = 'd' }
    $spanInfo = $script:RaidSpans[$span]
    $since = $nowUtc.AddHours(-$spanInfo.Hours)
    $names = @([RaidLog]::Accounts($nowUtc.AddDays(-7)))
    if ($account -and ($names -notcontains $account)) { $account = '' }

    $sum = [RaidLog]::Sum($since, $account)
    $kept = @([RaidLog]::Kept($since, $account))
    $allItems = @(Sort-RaidViewItems $sum.List)
    $keptItems = @($allItems | Where-Object { $_.Kept -gt 0 })
    $salvagedItems = @($allItems | Where-Object { ($_.Count - $_.Kept) -gt 0 })

    # Map each summary kept item (Item|Rarity) to its owning account(s)
    $ownersByKey = @{}
    foreach ($d in $kept) {
        $dName = if ($d.Problem -in 'name', 'rarity') { 'Could not read' } else { [string]$d.Item }
        $key = "$dName|$($d.Rarity)"
        if (-not $ownersByKey.ContainsKey($key)) { $ownersByKey[$key] = @{} }
        $acctName = if ($d.Account) { [string]$d.Account } else { 'Game without an account' }
        $ownersByKey[$key][$acctName] = [int]$ownersByKey[$key][$acctName] + 1
    }
    foreach ($item in $keptItems) {
        $key = "$($item.Name)|$($item.Rarity)"
        $ownerStr = ''
        if ($ownersByKey.ContainsKey($key)) {
            $map = $ownersByKey[$key]
            $acctList = @($map.Keys | Sort-Object)
            if ($acctList.Count -eq 1) {
                $ownerStr = $acctList[0]
            } else {
                $hasMulti = (@($acctList | Where-Object { $map[$_] -gt 1 }).Count -gt 0)
                if ($hasMulti) {
                    $ownerStr = (@($acctList | ForEach-Object { "$_ x$($map[$_])" }) -join ', ')
                } else {
                    $ownerStr = ($acctList -join ', ')
                }
            }
        }
        $item | Add-Member -NotePropertyName KeptAccounts -NotePropertyValue $ownerStr -Force
    }

    $allAccountSummaries = @(foreach ($one in $names) {
        $s = [RaidLog]::Sum($since, $one)
        if ($s.Raids -gt 0) { [pscustomobject]@{ Name = $one; Sum = $s } }
    })
    $accountSummaries = if (-not $account) { $allAccountSummaries } else { @() }

    $notes = New-Object Collections.ArrayList
    $words = [Globalization.CultureInfo]::InvariantCulture
    $first = [RaidLog]::Sum([datetime]::MinValue, '').First
    $startedText = ''
    if ($sum.Raids -gt 0 -and $first -gt $since.AddMinutes(5)) {
        $startedText = "Counting started $($first.ToLocalTime().ToString('MMM d, HH:mm', $words))"
    }
    if ($script:RaidReady -and [RaidWatch]::Running) {
        if (-not [RaidWatch]::Open) {
            [void]$notes.Add([pscustomobject]@{ Text = 'No Roblox game is open right now.'; IsWarn = $true })
        }
        foreach ($t in @([RaidWatch]::Trouble())) {
            [void]$notes.Add([pscustomobject]@{ Text = "Can't see $t."; IsWarn = $true })
        }
    }

    return [pscustomobject]@{
        Span                = $span
        SpanText            = $spanInfo.Text
        Account             = $account
        Accounts            = $names
        Summary             = $sum
        KeptDrops           = $kept
        KeptItems           = $keptItems
        SalvagedItems       = $salvagedItems
        AccountSummaries    = $accountSummaries
        AllAccountSummaries = $allAccountSummaries
        StartedText         = $startedText
        Notes               = @($notes)
    }
}

# ---- watcher lifecycle and disk sync
function Get-RaidLogStamp([string]$path) {
    if (Test-Path -LiteralPath $path) {
        $f = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($f) { return "$($f.LastWriteTimeUtc.Ticks)/$($f.Length)" }
    }
    return ''
}

function Sync-RaidLogFromDisk([bool]$force = $false) {
    if (-not $script:RaidReady) { return $false }
    $file = Get-RaidRewardsFilePath
    $stamp = Get-RaidLogStamp $file
    if (-not $force -and $script:RaidViewState.Loaded -and $stamp -eq $script:RaidViewState.FileStamp) { return $false }
    try {
        [RaidLog]::Load($file, [datetime]::UtcNow.AddDays(-[RaidLog]::Days))
        $script:RaidViewState.FileStamp = $stamp
        $script:RaidViewState.Loaded = $true
        $script:RaidViewState.Dirty = $true
        return $true
    } catch {
        return $false
    }
}

function Sync-RaidWatchLinks {
    if (-not $script:RaidReady) { return }
    if ($script:IsPreview -and $script:ConfigPath -and (Test-Path -LiteralPath $script:ConfigPath)) {
        $cfgStamp = Get-RaidLogStamp $script:ConfigPath
        if ($cfgStamp -ne $script:RaidViewState.ConfigStamp) {
            try {
                $cfgJson = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($cfgJson -and $cfgJson.ClientLinks -and (Get-Command Restore-ClientLinks -ErrorAction SilentlyContinue)) {
                    Restore-ClientLinks $cfgJson.ClientLinks @(Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue)
                }
                $script:RaidViewState.ConfigStamp = $cfgStamp
            } catch {
                # daily may be writing config.json right now; retry next tick
            }
        }
    }
    if (-not $script:Bindings) { return }
    $pairs = @(foreach ($name in @($script:Bindings.Keys | Sort-Object)) {
        $b = $script:Bindings[$name]
        if ($b -and $b.Key) { [pscustomobject]@{ Key = [string]$b.Key; Name = [string]$name } }
    })
    $sig = (@($pairs | ForEach-Object { "$($_.Key)=$($_.Name)" }) -join '|')
    if ($sig -eq $script:RaidViewState.LinksSig) { return }
    $script:RaidViewState.LinksSig = $sig
    $keys = [string[]]@($pairs | ForEach-Object { $_.Key })
    $names = [string[]]@($pairs | ForEach-Object { $_.Name })
    [RaidWatch]::Link($keys, $names)
}

function Get-RaidViewStatusInfo {
    if (-not $script:RaidReady) { return [pscustomobject]@{ Text = 'Reader unavailable'; IsWarn = $true; IsOn = $false } }
    $botOn = if ($script:IsSnapshot) { $false } else { Test-RaidBotActive }
    if ($script:IsSnapshot) { return [pscustomobject]@{ Text = 'Watching 2 games'; IsWarn = $false; IsOn = $true } }
    if ($botOn) { return [pscustomobject]@{ Text = 'Watching via Raid Bot'; IsWarn = $false; IsOn = $true } }
    if ([RaidWatch]::Running) {
        $trouble = @([RaidWatch]::Trouble())
        $open = [RaidWatch]::Open
        if ($trouble.Count -gt 0) {
            return [pscustomobject]@{ Text = "Can't see $($trouble[0])"; IsWarn = $true; IsOn = $true }
        }
        $label = if ($open -eq 1) { 'Watching 1 game' } else { "Watching $open games" }
        return [pscustomobject]@{ Text = $label; IsWarn = $false; IsOn = ($open -gt 0) }
    }
    return [pscustomobject]@{ Text = 'Tracking off'; IsWarn = $false; IsOn = $false }
}

function Sync-RaidViewWatchState {
    if (-not $script:RaidReady -or $script:IsSnapshot) { return }
    $want = [bool]($script:chkRaidWatch -and $script:chkRaidWatch.Checked)
    $botOn = Test-RaidBotActive
    if ($want -and -not $botOn) {
        if (-not $script:RaidViewState.Loaded) { [void](Sync-RaidLogFromDisk $true) }
        Sync-RaidWatchLinks
        if (-not [RaidWatch]::Running) {
            [void](Sync-RaidLogFromDisk $false)
            [RaidWatch]::Start((Get-RaidViewFolder))
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log 'Raid rewards: watching open games.' }
            $script:RaidViewState.Dirty = $true
        }
    } else {
        if ([RaidWatch]::Running) {
            [RaidWatch]::Stop()
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
                Write-Log $(if ($botOn) { 'Raid rewards: Raid Bot is running, switching to read-only sync.' } else { 'Raid rewards: stopped watching.' })
            }
            $script:RaidViewState.Dirty = $true
        }
        [void](Sync-RaidLogFromDisk $false)
    }
}

function Stop-RaidViewWatch {
    if ($script:RaidReady -and [RaidWatch]::Running) {
        try { [RaidWatch]::Stop() } catch { }
    }
}

function Seed-RaidViewSnapshot {
    if (-not $script:RaidReady) { return }
    Cleanup-RaidViewSnapshot
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("RaidSnap-" + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $script:RaidViewState.SnapshotTemp = $tmp
    $script:RaidViewState.SnapshotDir = $tmp

    $file = Join-Path $tmp 'raid-rewards.txt'
    $now = [datetime]::UtcNow
    [RaidLog]::Load($file, $now.AddDays(-8))
    $samples = @(
        @{ Min = 98; Acct = 'Alt 1';        Boss = 'Arsenal Horror'; Level = 'Abyss'; Item = 'Steel Fang';              Rarity = 'Epic';      Salvaged = $true;  Salvage = 60;  Gems = 1980; Loot = '2 Large XP Scrolls'; Stats = ''; Grade = ''; Quality = -1 },
        @{ Min = 74; Acct = 'Main account'; Boss = 'Owl Empress';    Level = 'Abyss'; Item = 'Obsidian Crest';          Rarity = 'Mythic';    Salvaged = $false; Salvage = 0;   Gems = 2350; Loot = '6 Large XP Scrolls'; Stats = '+29% Skill DMG  ·  +11% Cooldown'; Grade = 'A'; Quality = 84 },
        @{ Min = 52; Acct = 'Alt 1';        Boss = 'Siege Golem';    Level = 'Abyss'; Item = 'Crimson Core';            Rarity = 'Legendary'; Salvaged = $true;  Salvage = 150; Gems = 2100; Loot = '3 Large XP Scrolls'; Stats = ''; Grade = ''; Quality = -1 },
        @{ Min = 33; Acct = 'Main account'; Boss = 'Arsenal Horror'; Level = 'Abyss'; Item = 'Crimson Core';            Rarity = 'Legendary'; Salvaged = $true;  Salvage = 150; Gems = 2100; Loot = '4 Large XP Scrolls'; Stats = ''; Grade = ''; Quality = -1 },
        @{ Min = 19; Acct = 'Alt 1';        Boss = 'Siege Golem';    Level = 'Abyss'; Item = 'Frostbite Katana';        Rarity = 'Mythic';    Salvaged = $false; Salvage = 0;   Gems = 2150; Loot = '4 Large XP Scrolls'; Stats = '+36% DMG  ·  +18% Attack Speed'; Grade = 'S'; Quality = 92 },
        @{ Min = 4;  Acct = 'Main account'; Boss = 'Siege Golem';    Level = 'Abyss'; Item = 'Mask of the Owl Empress'; Rarity = 'Secret';    Salvaged = $false; Salvage = 0;   Gems = 2400; Loot = '5 Large XP Scrolls'; Stats = '+48% DMG  ·  +14% Crit Rate  ·  +22% Boss DMG'; Grade = 'S'; Quality = 96 }
    )
    foreach ($s in $samples) {
        $r = New-Object RaidReward -Property @{
            At = $now.AddMinutes(-$s.Min); Account = $s.Acct; Boss = $s.Boss; Level = $s.Level; Seconds = 28
            Item = $s.Item; Rarity = $s.Rarity; Salvaged = $s.Salvaged; Salvage = $s.Salvage; Gems = $s.Gems
            Loot = $s.Loot; Stats = $s.Stats; Grade = $s.Grade; Quality = $s.Quality
        }
        [RaidLog]::Add($r)
    }
    $script:RaidViewState.Loaded = $true
    $script:RaidViewState.Dirty = $true
}

function Cleanup-RaidViewSnapshot {
    $dir = [string]$script:RaidViewState.SnapshotTemp
    $script:RaidViewState.SnapshotTemp = ''
    $script:RaidViewState.SnapshotDir = ''
    if ($dir -and (Test-Path -LiteralPath $dir)) {
        try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Initialize-RaidView {
    if ($script:IsSnapshot) {
        Seed-RaidViewSnapshot
        return
    }
    if (-not $script:RaidReady) { return }
    [void](Sync-RaidLogFromDisk $true)
    Sync-RaidViewWatchState
}

function Update-RaidViewTick {
    if (-not $script:RaidReady -or $script:IsSnapshot) { return }
    Sync-RaidViewWatchState
    if ([RaidWatch]::Running) {
        Sync-RaidWatchLinks
        while ($note = [RaidWatch]::NextNote()) {
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "Raid rewards: $note" }
        }
        while ($drop = [RaidWatch]::Next()) {
            $nowUtc = [datetime]::UtcNow
            $script:RaidViewState.Dirty = $true
            $script:RaidViewState.FileStamp = Get-RaidLogStamp (Get-RaidRewardsFilePath)
            if ($drop.Reward.Problem) {
                try { Save-RaidViewUnreadPopup $drop (Get-RaidViewFolder) } catch { }
            }
            if (Test-RaidViewRareDrop $drop.Reward) {
                Send-RaidViewDesktopAlert $drop $false
            } elseif ($drop.Reward.Problem -in 'name', 'rarity' -and (Get-RaidViewAlertLevel) -ne 'off' -and ($nowUtc - $script:RaidViewState.LastUnreadAlertUtc).TotalMinutes -ge 30) {
                $script:RaidViewState.LastUnreadAlertUtc = $nowUtc
                Send-RaidViewDesktopAlert $drop $true
            }
        }
    }
    if (Get-Command Update-MacroSubTabDots -ErrorAction SilentlyContinue) { Update-MacroSubTabDots }
    $st = Get-RaidViewStatusInfo
    $stSig = "$($st.Text)|$($st.IsWarn)|$($st.IsOn)"
    $statusChanged = ($stSig -ne $script:RaidViewState.StatusSig)
    if ($script:ActivePage -eq 'macro_apl' -and $script:AplSubTab -eq 'rewards') {
        $age = ([datetime]::UtcNow - $script:RaidViewState.LastRenderUtc).TotalSeconds
        if ($script:RaidViewState.Dirty -or $statusChanged -or $age -ge 30) {
            Update-RaidRewardsView $false
        }
    }
}

# ---- view controls & rendering
function Set-RaidViewMode([string]$mode) {
    if ($mode -notin 'summary', 'kept') { $mode = 'summary' }
    $script:RaidViewState.View = $mode
    $script:RaidViewState.Page = 1
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Set-RaidViewSpan([string]$span) {
    if (-not $script:RaidSpans.Contains($span)) { return }
    $script:RaidViewState.Span = $span
    $script:RaidViewState.Page = 1
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Set-RaidViewAccount([string]$account) {
    $script:RaidViewState.Account = $account
    $script:RaidViewState.Page = 1
    $script:RaidViewState.Dirty = $true
    Update-RaidRewardsView $true
}

function Layout-RaidRewardsPanel {
    $c = $script:RaidViewState.Controls
    if (-not $c -or $c.Root.IsDisposed) { return }

    # Merged Hero bar: right-aligned flat dropdowns & icon actions, left-aligned typographic stats
    $hb = $c.HeroBar
    $hw = $hb.ClientSize.Width
    $cy = 22
    $btnR = $c.BtnRefresh
    $btnA = $c.BtnAlerts
    $pickAc = $c.PickAcct
    $pickSp = $c.PickSpan
    $btnR.Location = New-Object System.Drawing.Point(($hw - $btnR.Width), $cy)
    $btnA.Location = New-Object System.Drawing.Point(($btnR.Left - $btnA.Width - 2), $cy)
    $pickAc.Location = New-Object System.Drawing.Point(($btnA.Left - $pickAc.Width - 6), $cy)
    $pickSp.Location = New-Object System.Drawing.Point(($pickAc.Left - $pickSp.Width - 4), $cy)
    $statsW = [math]::Max(180, $pickSp.Left - 20)
    $c.HeroStats.SetBounds(0, 10, $statsW, 52)

    # Two-column Native Ledger body
    $bp = $c.BodyPanel
    $bw = $bp.ClientSize.Width
    $bh = $bp.ClientSize.Height
    $gap = if ($bw -lt 740) { 22 } else { 34 }
    $leftW = [math]::Max(260, [int](($bw - $gap) * 0.63))
    $rightW = [math]::Max(190, $bw - $gap - $leftW)
    if ($leftW + $gap + $rightW -gt $bw) { $leftW = [math]::Max(200, $bw - $gap - $rightW) }
    $c.LeftCol.SetBounds(0, 0, $leftW, $bh)
    $c.RightCol.SetBounds(($leftW + $gap), 0, $rightW, $bh)

    # Left column scroll content width
    $lHost = $c.LeftScrollHost
    $lw = [math]::Max(200, $(if ($lHost) { $lHost.ClientSize.Width } else { $c.LeftScroll.ClientSize.Width }) - 12)
    $lInner = $c.LeftContent
    if ($lInner.Width -ne $lw) {
        $lInner.Width = $lw
        foreach ($ctrl in $lInner.Controls) {
            if ($ctrl.Tag -eq 'fullwidth') { $ctrl.Width = $lw }
        }
        if ($c.PageBar -and $c.PageBar.Parent -eq $lInner) { $c.PageBar.Width = $lw }
    }
    if ($lHost) { $lHost.Bar.Sync() }

    # Right column scroll content width
    $rHost = $c.RightScrollHost
    $rw = [math]::Max(150, $(if ($rHost) { $rHost.ClientSize.Width } else { $c.RightScroll.ClientSize.Width }) - 10)
    $rInner = $c.RightContent
    if ($rInner.Width -ne $rw) {
        $rInner.Width = $rw
        foreach ($ctrl in $rInner.Controls) {
            if ($ctrl.Tag -eq 'fullwidth') { $ctrl.Width = $rw }
        }
    }
    if ($rHost) { $rHost.Bar.Sync() }

    # Footer bar layout
    $fb = $c.FooterBar
    $fw = $fb.ClientSize.Width
    $lblSt = $c.LblStatus
    $lblStart = $c.LblStarted
    $startW = if ($lblStart.Text) { [math]::Min([int]($fw * 0.48), [Skin]::MeasureWidth([string]$lblStart.Text, $lblStart.Font) + 4) } else { 0 }
    if ($startW -gt 0) {
        $lblStart.SetBounds(($fw - $startW), 1, $startW, 30)
        $lblStart.Visible = $true
        $lblSt.SetBounds(0, 1, [math]::Max(80, $lblStart.Left - 12), 30)
    } else {
        $lblStart.Visible = $false
        $lblSt.SetBounds(0, 1, [math]::Max(80, $fw), 30)
    }
}

function Build-RaidRewardsPanel {
    $root = New-Object System.Windows.Forms.Panel
    $root.Dock = 'Fill'
    $root.BackColor = $script:C.Bg
    $root.Visible = $false

    # Hero fonts matching MultiRoblox.ps1 typography
    $heroValFont = if ($script:HasBundledInter -and $script:FontFamMap.ContainsKey('Inter Medium')) {
        New-Object System.Drawing.Font($script:FontFamMap['Inter Medium'], 23, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    } else {
        New-Object System.Drawing.Font('Segoe UI', 23, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    }
    $heroValSmFont = if ($script:HasBundledInter -and $script:FontFamMap.ContainsKey('Inter Medium')) {
        New-Object System.Drawing.Font($script:FontFamMap['Inter Medium'], 19, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    } else {
        New-Object System.Drawing.Font('Segoe UI', 19, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    }
    $heroLblFont = if ($script:HasBundledInter -and $script:FontFamMap.ContainsKey('Inter Medium')) {
        New-Object System.Drawing.Font($script:FontFamMap['Inter Medium'], 12, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    } else {
        New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    }

    # 1. Merged Hero bar (borderless: stats on left, compact flat controls on right)
    $heroBar = New-Object System.Windows.Forms.Panel
    $heroBar.Dock = 'Top'
    $heroBar.Height = 72
    $heroBar.BackColor = $script:C.Bg

    $heroStats = New-Object RaidHeroStats
    $heroStats.Labels = [string[]]@('Raids won', 'Gems', 'Kept', 'Scrolls')
    $heroStats.Values = [string[]]@('0', '0', '0', [string][char]0x2014)
    $heroStats.LabelFont = $heroLblFont
    $heroStats.ValueFont = $heroValFont
    $heroStats.CompactValueFont = $heroValSmFont
    $heroBar.Controls.Add($heroStats)

    $spanKeys = @('h', 'd', 'w')
    $pickSpan = New-ChoiceButton @{
        Items = @('Last hour', 'Last 24h', 'Last 7d')
        Index = 1
        OnPick = { param($btn, $idx)
            $k = @('h', 'd', 'w')[$idx]
            if ($k) { Set-RaidViewSpan $k }
        }
    } $false
    $pickSpan.Height = 26
    Update-Choice $pickSpan
    $pickSpan.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })
    $heroBar.Controls.Add($pickSpan)

    $pickAcct = New-ChoiceButton @{
        Items = @('All accounts')
        Index = 0
        OnPick = { param($btn, $idx)
            $sel = if ($idx -le 0) { '' } else { [string]$script:RaidViewState.AccountItems[$idx] }
            Set-RaidViewAccount $sel
        }
    } $false
    $pickAcct.Height = 26
    Update-Choice $pickAcct
    $pickAcct.Add_Click({ param($s, $e) Show-DarkMenu $s $s.Tag.Items ([int]$s.Tag.Index) })
    $heroBar.Controls.Add($pickAcct)

    $btnAlerts = New-GhostBtn '' 'bell'
    $btnAlerts.IconSize = 13
    $btnAlerts.TabStop = $false
    $btnAlerts.DotMode = 1
    $btnAlerts.FitWidth()
    $btnAlerts.Add_Click({ Step-RaidViewAlertLevel })
    $heroBar.Controls.Add($btnAlerts)

    $btnRefresh = New-GhostBtn '' 'refresh'
    $btnRefresh.IconSize = 13
    $btnRefresh.TabStop = $false
    $btnRefresh.FitWidth()
    $btnRefresh.Add_Click({
        if (-not $script:IsSnapshot -and $script:RaidReady -and -not [RaidWatch]::Running) {
            [void](Sync-RaidLogFromDisk $true)
        }
        $script:RaidViewState.Dirty = $true
        Update-RaidRewardsView $true
    })
    if ($script:Tips) { $script:Tips.SetToolTip($btnRefresh, 'Refresh raid rewards') }
    $heroBar.Controls.Add($btnRefresh)

    # 2. Two-column Native Ledger body (Kept / Kept log left, Accounts right)
    $bodyPanel = New-Object System.Windows.Forms.Panel
    $bodyPanel.Dock = 'Fill'
    $bodyPanel.BackColor = $script:C.Bg

    $leftCol = New-Object System.Windows.Forms.Panel
    $leftCol.BackColor = $script:C.Bg

    $leftHdr = New-Object RaidColHeader
    $leftHdr.Dock = 'Top'
    $leftHdr.Height = 28
    $leftHdr.SwitchMode = $true
    $leftHdr.ActiveTab = 0
    $leftHdr.LeftTitle = 'Kept'
    $leftHdr.SecondTitle = 'Kept log (0)'
    $leftHdr.RightText = 'Click a row for stats'
    $leftHdr.TitleFont = $script:F.Semi11
    $leftHdr.MetaFont = $script:F.Reg11
    $leftHdr.OnPickTab = [Action[int]]{ param($idx) Set-RaidViewMode $(if ($idx -eq 1) { 'kept' } else { 'summary' }) }

    $leftScroll = New-Object VerticalScrollPanel
    $leftScroll.BackColor = $script:C.Bg
    $leftContent = New-Object System.Windows.Forms.Panel
    $leftContent.Location = New-Object System.Drawing.Point(0, 0)
    $leftContent.Size = New-Object System.Drawing.Size(400, 100)
    $leftContent.BackColor = $script:C.Bg
    $leftScroll.Controls.Add($leftContent)
    $leftScrollHost = New-Object RaidScrollHost($leftScroll)

    $leftCol.Controls.Add($leftScrollHost)
    $leftCol.Controls.Add($leftHdr)

    $rightCol = New-Object System.Windows.Forms.Panel
    $rightCol.BackColor = $script:C.Bg

    $rightHdr = New-Object RaidColHeader
    $rightHdr.Dock = 'Top'
    $rightHdr.Height = 28
    $rightHdr.SwitchMode = $false
    $rightHdr.LeftTitle = 'Accounts'
    $rightHdr.RightText = 'Click to filter'
    $rightHdr.TitleFont = $script:F.Semi11
    $rightHdr.MetaFont = $script:F.Reg11
    $rightHdr.OnRightClick = [Action]{ Set-RaidViewAccount '' }

    $rightScroll = New-Object VerticalScrollPanel
    $rightScroll.BackColor = $script:C.Bg
    $rightContent = New-Object System.Windows.Forms.Panel
    $rightContent.Location = New-Object System.Drawing.Point(0, 0)
    $rightContent.Size = New-Object System.Drawing.Size(260, 100)
    $rightContent.BackColor = $script:C.Bg
    $rightScroll.Controls.Add($rightContent)
    $rightScrollHost = New-Object RaidScrollHost($rightScroll)

    $rightCol.Controls.Add($rightScrollHost)
    $rightCol.Controls.Add($rightHdr)

    $bodyPanel.Controls.Add($leftCol)
    $bodyPanel.Controls.Add($rightCol)

    # 3. Quiet footer bar
    $footerBar = New-Object BorderPanel
    $footerBar.Dock = 'Bottom'
    $footerBar.Height = 32
    $footerBar.BackColor = $script:C.Bg
    $footerBar.TopLine = RGB '#14161a'

    $lblStatus = New-Object CrispLabel
    $lblStatus.Font = $script:F.Reg11
    $lblStatus.ForeColor = $script:C.Muted
    $lblStatus.BackColor = $script:C.Bg
    $lblStatus.TextAlign = 'MiddleLeft'
    $lblStatus.AutoEllipsis = $true
    $lblStatus.Text = 'Tracking off'
    $footerBar.Controls.Add($lblStatus)

    $lblStarted = New-Object CrispLabel
    $lblStarted.Font = $script:F.Reg11
    $lblStarted.ForeColor = RGB '#686e79'
    $lblStarted.BackColor = $script:C.Bg
    $lblStarted.TextAlign = 'MiddleRight'
    $lblStarted.AutoEllipsis = $true
    $lblStarted.Text = ''
    $footerBar.Controls.Add($lblStarted)

    # Dock order: Fill first, then Bottom, then Top
    $root.Controls.Add($bodyPanel)
    $root.Controls.Add($footerBar)
    $root.Controls.Add($heroBar)

    $script:RaidViewState.Controls = @{
        Root            = $root
        HeroBar         = $heroBar
        HeroStats       = $heroStats
        PickSpan        = $pickSpan
        PickAcct        = $pickAcct
        BtnAlerts       = $btnAlerts
        BtnRefresh      = $btnRefresh
        BodyPanel       = $bodyPanel
        LeftCol         = $leftCol
        LeftHdr         = $leftHdr
        LeftScrollHost  = $leftScrollHost
        LeftScroll      = $leftScroll
        LeftContent     = $leftContent
        RightCol        = $rightCol
        RightHdr        = $rightHdr
        RightScrollHost = $rightScrollHost
        RightScroll     = $rightScroll
        RightContent    = $rightContent
        FooterBar       = $footerBar
        LblStatus       = $lblStatus
        LblStarted      = $lblStarted
        PageBar         = $null
    }

    $root.Add_Resize({ Layout-RaidRewardsPanel })
    $bodyPanel.Add_Resize({ Layout-RaidRewardsPanel })
    $leftScroll.Add_Resize({ Layout-RaidRewardsPanel })
    $rightScroll.Add_Resize({ Layout-RaidRewardsPanel })
    Layout-RaidRewardsPanel
    return $root
}

function Add-RaidSectionHeader($parent, [string]$title, [int]$y, [int]$width, [string]$meta = '') {
    $hdr = New-Object RaidColHeader
    $hdr.SetBounds(0, $y, $width, 26)
    $hdr.SwitchMode = $false
    $hdr.LeftTitle = $title
    $hdr.RightText = $meta
    $hdr.TitleFont = $script:F.Semi11
    $hdr.MetaFont = $script:F.Reg11
    $hdr.Tag = 'fullwidth'
    $parent.Controls.Add($hdr)
    return ($y + 26)
}

function Add-RaidNoteLine($parent, [string]$text, [bool]$isWarn, [int]$y, [int]$width) {
    $lbl = New-Object CrispLabel
    $lbl.SetBounds(2, $y, ($width - 4), 22)
    $lbl.BackColor = $script:C.Bg
    $lbl.Font = $script:F.Reg12
    $lbl.ForeColor = if ($isWarn) { $script:C.Amber } else { $script:C.Muted }
    $lbl.TextAlign = 'MiddleLeft'
    $lbl.AutoEllipsis = $true
    $lbl.UseMnemonic = $false
    $lbl.Text = $text
    $lbl.Tag = 'fullwidth'
    $parent.Controls.Add($lbl)
    return ($y + 24)
}

function Update-RaidRewardsView([bool]$force = $false) {
    $c = $script:RaidViewState.Controls
    if (-not $c -or $c.Root.IsDisposed) { return }

    if (-not $script:RaidReady) {
        $c.LblStatus.Text = 'Reader unavailable'
        $c.LblStatus.ForeColor = $script:C.Amber
        $inner = $c.LeftContent
        $inner.SuspendLayout()
        foreach ($old in @($inner.Controls)) { $old.Dispose() }
        $inner.Controls.Clear()
        $w = [math]::Max(200, $(if ($c.LeftScrollHost) { $c.LeftScrollHost.ClientSize.Width } else { $c.LeftScroll.ClientSize.Width }) - 12)
        [void](Add-RaidNoteLine $inner "Could not load the raid reader: $($script:RaidProblem)" $true 8 $w)
        $inner.Height = 40
        $inner.ResumeLayout()
        Layout-RaidRewardsPanel
        return
    }

    $nowUtc = [datetime]::UtcNow
    $snap = Get-RaidViewSnapshot $nowUtc $script:RaidViewState.Span $script:RaidViewState.Account
    $script:RaidViewState.Span = $snap.Span
    $script:RaidViewState.Account = $snap.Account

    # Span dropdown
    $spanIdx = [array]::IndexOf(@('h', 'd', 'w'), $snap.Span)
    if ($spanIdx -lt 0) { $spanIdx = 1 }
    $c.PickSpan.Tag.Index = $spanIdx
    Update-Choice $c.PickSpan

    # Account dropdown
    $acctLabels = @('All accounts') + @($snap.Accounts)
    $script:RaidViewState.AccountItems = $acctLabels
    $acctIdx = if (-not $snap.Account) { 0 } else { [array]::IndexOf($acctLabels, $snap.Account) }
    if ($acctIdx -lt 0) { $acctIdx = 0 }
    $c.PickAcct.Tag.Items = $acctLabels
    $c.PickAcct.Tag.Index = $acctIdx
    Update-Choice $c.PickAcct

    # Alerts icon button (bell + green dot when active, crossed bell when off)
    $alertLvl = Get-RaidViewAlertLevel
    $alertIconKey = if ($alertLvl -eq 'off') { 'bell-off' } else { 'bell' }
    $c.BtnAlerts.IconData = $script:Icons[$alertIconKey][0]
    $c.BtnAlerts.IconStroke = [single]$script:Icons[$alertIconKey][2]
    $c.BtnAlerts.DotMode = if ($alertLvl -eq 'off') { 0 } else { 1 }
    $c.BtnAlerts.FitWidth()
    $c.BtnAlerts.Invalidate()
    if ($script:Tips) { $script:Tips.SetToolTip($c.BtnAlerts, "$(Get-RaidViewAlertLabel $alertLvl) — click to change") }

    # Hero typographic stats (zero boxes, zero lines)
    $lootKeys = @($snap.Summary.Loot.Keys)
    $lootLabel = 'Loot'
    $lootVal = [string][char]0x2014
    if ($lootKeys.Count -eq 1) {
        $lk = $lootKeys[0]
        $lootLabel = if ($lk -match 'Scrolls$') { 'Scrolls' } elseif ($lk.Length -le 14) { $lk } else { 'Loot' }
        $lootVal = Format-RaidViewCount $snap.Summary.Loot[$lk]
    } elseif ($lootKeys.Count -gt 1) {
        [long]$totalLoot = 0
        foreach ($lk in $lootKeys) { $totalLoot += [long]$snap.Summary.Loot[$lk] }
        $lootLabel = 'Loot'
        $lootVal = Format-RaidViewCount $totalLoot
    }
    $c.HeroStats.Labels = [string[]]@('Raids won', 'Gems', 'Kept', $lootLabel)
    $c.HeroStats.Values = [string[]]@((Format-RaidViewCount $snap.Summary.Raids), (Format-RaidViewCount $snap.Summary.Gems), (Format-RaidViewCount $snap.Summary.Kept), $lootVal)
    $c.HeroStats.Invalidate()

    # Column headers
    $isKeptMode = ($script:RaidViewState.View -eq 'kept')
    $c.LeftHdr.ActiveTab = if ($isKeptMode) { 1 } else { 0 }
    $c.LeftHdr.SecondTitle = "Kept log ($($snap.KeptDrops.Count))"
    $c.LeftHdr.RightText = if ($isKeptMode) { 'Newest first' } else { 'Click a row for stats' }
    $c.LeftHdr.Invalidate()

    $c.RightHdr.RightText = if ($snap.Account) { 'Clear filter' } else { 'Click to filter' }
    $c.RightHdr.RightClickable = [bool]$snap.Account
    $c.RightHdr.Invalidate()

    # Footer bar
    $st = Get-RaidViewStatusInfo
    $dotChar = [string][char]0x00B7
    $updatedAt = $nowUtc.ToLocalTime().ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    $c.LblStatus.Text = "$($st.Text)  $dotChar  Updated $updatedAt"
    $c.LblStatus.ForeColor = if ($st.IsWarn) { $script:C.Amber } elseif ($st.IsOn) { $script:C.Green } else { $script:C.Muted }
    $c.LblStarted.Text = if ($snap.StartedText) { "$($snap.StartedText)  $dotChar  8-day retention" } else { '8-day retention' }
    $script:RaidViewState.StatusSig = "$($st.Text)|$($st.IsWarn)|$($st.IsOn)"

    # Rebuild LEFT column (Kept / Salvaged or Kept log)
    $lInner = $c.LeftContent
    $c.PageBar = $null
    $lInner.SuspendLayout()
    foreach ($old in @($lInner.Controls)) { $old.Dispose() }
    $lInner.Controls.Clear()

    $lw = [math]::Max(200, $(if ($c.LeftScrollHost) { $c.LeftScrollHost.ClientSize.Width } else { $c.LeftScroll.ClientSize.Width }) - 12)
    $lInner.Width = $lw
    $y = 4
    $folder = Get-RaidViewFolder
    $words = [Globalization.CultureInfo]::InvariantCulture
    $dash = [string][char]0x2014

    if (-not $script:IsSnapshot -and -not ($script:chkRaidWatch -and $script:chkRaidWatch.Checked) -and -not (Test-RaidBotActive)) {
        $y = Add-RaidNoteLine $lInner 'Tracking is off. Turn on Track raids above (keep games un-minimized).' $false $y $lw
        $y += 2
    }
    foreach ($n in $snap.Notes) {
        $y = Add-RaidNoteLine $lInner $n.Text ([bool]$n.IsWarn) $y $lw
    }

    if (-not $isKeptMode) {
        if ($snap.Summary.Raids -eq 0) {
            $empty = New-Object CrispLabel
            $empty.SetBounds(0, ($y + 28), $lw, 36)
            $empty.BackColor = $script:C.Bg; $empty.Font = $script:F.Reg12; $empty.ForeColor = $script:C.Dim
            $empty.TextAlign = 'MiddleCenter'; $empty.Text = "No raid rewards in the $($snap.SpanText.ToLowerInvariant()) yet."
            $empty.Tag = 'fullwidth'
            $lInner.Controls.Add($empty)
            $y += 72
        } else {
            if ($snap.KeptItems.Count -eq 0) {
                $y = Add-RaidNoteLine $lInner 'Nothing kept: everything was salvaged.' $false ($y + 4) $lw
            } else {
                for ($i = 0; $i -lt $snap.KeptItems.Count; $i++) {
                    $item = $snap.KeptItems[$i]
                    $pic = Get-RaidViewPicturePath $folder $item.Name $item.Rarity $false
                    $row = New-Object RaidItemRow
                    $row.SetBounds(0, $y, $lw, 48)
                    $row.ShowIcon = $true
                    $row.Clickable = $true
                    $row.IconSize = 32
                    $row.IconImage = Get-RaidViewIcon $pic
                    $row.PrimaryText = $item.Name
                    $row.Rarity = $item.Rarity
                    $row.SubText = [string]$item.KeptAccounts
                    $row.RightPrimary = "x$(Format-RaidViewCount $item.Kept)"
                    $row.RightPrimaryColor = $script:C.FgStrong
                    $gText = Format-RaidViewGrade $item
                    $row.RightSecondary = if ($gText) { "$(if ($item.Kept -gt 1) { 'best ' })$gText" } else { '' }
                    $row.PrimaryFont = $script:F.Med12
                    $row.SubFont = $script:F.Reg11
                    $row.RarityFont = $script:F.Semi11
                    $row.RightFont = $script:F.Med12
                    $row.ShowBottomBorder = ($i -lt ($snap.KeptItems.Count - 1))
                    $row.Tag = 'fullwidth'
                    $row.Add_Click({ Set-RaidViewMode 'kept' })
                    $lInner.Controls.Add($row)
                    $y += 48
                }
            }

            if ($lootKeys.Count -gt 1) {
                $y += 16
                $y = Add-RaidSectionHeader $lInner 'Loot' $y $lw
                for ($i = 0; $i -lt $lootKeys.Count; $i++) {
                    $lk = $lootKeys[$i]
                    $row = New-Object RaidItemRow
                    $row.SetBounds(0, $y, $lw, 32)
                    $row.ShowIcon = $false
                    $row.PrimaryText = $lk
                    $row.RightPrimary = Format-RaidViewCount $snap.Summary.Loot[$lk]
                    $row.RightPrimaryColor = $script:C.FgStrong
                    $row.PrimaryFont = $script:F.Reg12
                    $row.RightFont = $script:F.Med12
                    $row.ShowBottomBorder = ($i -lt ($lootKeys.Count - 1))
                    $row.Tag = 'fullwidth'
                    $lInner.Controls.Add($row)
                    $y += 32
                }
            }

            if ($snap.SalvagedItems.Count -gt 0) {
                [long]$salvGems = 0
                foreach ($si in $snap.SalvagedItems) { $salvGems += [long]$si.Salvage }
                $y += 18
                $y = Add-RaidSectionHeader $lInner 'Salvaged' $y $lw "+$(Format-RaidViewCount $salvGems) gems"
                for ($i = 0; $i -lt $snap.SalvagedItems.Count; $i++) {
                    $item = $snap.SalvagedItems[$i]
                    $sCount = $item.Count - $item.Kept
                    $pic = Get-RaidViewPicturePath $folder $item.Name $item.Rarity $false
                    $row = New-Object RaidItemRow
                    $row.SetBounds(0, $y, $lw, 48)
                    $row.ShowIcon = $true
                    $row.IconSize = 32
                    $row.IconImage = Get-RaidViewIcon $pic
                    $row.PrimaryText = $item.Name
                    $row.Rarity = $item.Rarity
                    $row.SubText = ''
                    $row.RightPrimary = "x$(Format-RaidViewCount $sCount)"
                    $row.RightPrimaryColor = $script:C.FgStrong
                    $row.RightSecondary = "$(Format-RaidViewCount $item.Salvage) gems"
                    $row.PrimaryFont = $script:F.Med12
                    $row.SubFont = $script:F.Reg11
                    $row.RarityFont = $script:F.Semi11
                    $row.RightFont = $script:F.Med12
                    $row.ShowBottomBorder = ($i -lt ($snap.SalvagedItems.Count - 1))
                    $row.Tag = 'fullwidth'
                    $lInner.Controls.Add($row)
                    $y += 48
                }
            }
        }
    } else {
        # Kept log view (paginated, 50 per page)
        $drops = $snap.KeptDrops
        if ($drops.Count -eq 0) {
            $empty = New-Object CrispLabel
            $empty.SetBounds(0, ($y + 28), $lw, 36)
            $empty.BackColor = $script:C.Bg; $empty.Font = $script:F.Reg12; $empty.ForeColor = $script:C.Dim
            $empty.TextAlign = 'MiddleCenter'; $empty.Text = "No kept items in the $($snap.SpanText.ToLowerInvariant())."
            $empty.Tag = 'fullwidth'
            $lInner.Controls.Add($empty)
            $y += 72
        } else {
            $perPage = 50
            $pages = [int][math]::Ceiling($drops.Count / $perPage)
            if ($script:RaidViewState.Page -gt $pages) { $script:RaidViewState.Page = $pages }
            if ($script:RaidViewState.Page -lt 1) { $script:RaidViewState.Page = 1 }
            $page = $script:RaidViewState.Page
            $slice = @($drops | Select-Object -Skip (($page - 1) * $perPage) -First $perPage)

            $localToday = $nowUtc.ToLocalTime().Date
            for ($i = 0; $i -lt $slice.Count; $i++) {
                $drop = $slice[$i]
                $local = $drop.At.ToLocalTime()
                $timeStr = $local.ToString($(if ($local.Date -eq $localToday) { 'HH:mm' } else { 'MMM d, HH:mm' }), $words)
                $what = if ($drop.Item) { $drop.Item } else { 'Could not read' }
                $metaParts = @()
                if ($drop.Account) { $metaParts += $drop.Account }
                if ($drop.Boss) {
                    $bText = if ($drop.Level) { "$($drop.Boss), $($drop.Level)" } else { $drop.Boss }
                    $metaParts += $bText
                }
                $pic = Get-RaidViewPicturePath $folder $drop.Item $drop.Rarity $false
                $unreadPng = if ($drop.Problem -in 'name', 'rarity') { Get-RaidUnreadPopupPath $drop $folder } else { '' }
                $hasStats = [bool]$drop.Stats
                $rowH = if ($hasStats) { 62 } else { 48 }

                $row = New-Object RaidItemRow
                $row.SetBounds(0, $y, $lw, $rowH)
                $row.ShowIcon = $true
                $row.IconSize = 36
                $row.IconImage = Get-RaidViewIcon $pic
                $row.PrimaryText = $what
                $row.Rarity = $drop.Rarity
                $row.SubText = ($metaParts -join " $dotChar ")
                $row.StatsText = if ($hasStats) { $drop.Stats } else { '' }
                $gText = Format-RaidViewGrade $drop
                $row.RightPrimary = if ($gText) { $gText } else { $dash }
                $row.RightPrimaryColor = if ($gText) { $script:C.FgStrong } else { $script:C.Muted }
                $row.RightSecondary = $timeStr
                $row.PrimaryFont = $script:F.Med12
                $row.SubFont = $script:F.Reg11
                $row.RarityFont = $script:F.Semi11
                $row.RightFont = $script:F.Med12
                $row.ShowBottomBorder = ($i -lt ($slice.Count - 1))
                $row.Tag = 'fullwidth'
                if ($unreadPng) {
                    $row.Clickable = $true
                    $row.Name = $unreadPng
                    if ($script:Tips) { $script:Tips.SetToolTip($row, 'Click to open the saved popup screenshot') }
                    $row.Add_Click({ param($s, $e) if ($s.Name -and (Test-Path -LiteralPath $s.Name)) { Start-Process -FilePath $s.Name } })
                }
                $lInner.Controls.Add($row)
                $y += $rowH
            }

            if ($pages -gt 1) {
                $y += 10
                $pBar = New-Object System.Windows.Forms.Panel
                $pBar.SetBounds(0, $y, $lw, 30)
                $pBar.BackColor = $script:C.Bg
                $pBar.Tag = 'fullwidth'

                $bPrev = New-Object RaidChipButton
                $bPrev.Text = 'Prev'; $bPrev.Font = $script:F.Med12; $bPrev.Enabled = ($page -gt 1)
                $bPrev.FitWidth(12); $bPrev.Location = New-Object System.Drawing.Point(0, 2)
                $bPrev.Add_Click({ $script:RaidViewState.Page--; Update-RaidRewardsView $true })

                $lPage = New-Object CrispLabel
                $lPage.Font = $script:F.Reg12; $lPage.ForeColor = $script:C.Muted; $lPage.BackColor = $script:C.Bg
                $lPage.Text = "Page $page / $pages"; $lPage.TextAlign = 'MiddleLeft'
                $lPage.SetBounds(($bPrev.Right + 12), 2, 120, 26)

                $bNext = New-Object RaidChipButton
                $bNext.Text = 'Next'; $bNext.Font = $script:F.Med12; $bNext.Enabled = ($page -lt $pages)
                $bNext.FitWidth(12); $bNext.Location = New-Object System.Drawing.Point(($lPage.Right + 4), 2)
                $bNext.Add_Click({ $script:RaidViewState.Page++; Update-RaidRewardsView $true })

                $pBar.Controls.AddRange(@($bPrev, $lPage, $bNext))
                $lInner.Controls.Add($pBar)
                $c.PageBar = $pBar
                $y += 34
            }
        }
    }

    $lInner.Height = [math]::Max(60, $y + 12)
    $lInner.ResumeLayout()

    # Rebuild RIGHT column (Accounts, always populated for 1-click switching)
    $rInner = $c.RightContent
    $rInner.SuspendLayout()
    foreach ($old in @($rInner.Controls)) { $old.Dispose() }
    $rInner.Controls.Clear()

    $rw = [math]::Max(150, $(if ($c.RightScrollHost) { $c.RightScrollHost.ClientSize.Width } else { $c.RightScroll.ClientSize.Width }) - 10)
    $rInner.Width = $rw
    $ry = 4
    $accts = @($snap.AllAccountSummaries)
    if ($accts.Count -eq 0) {
        [void](Add-RaidNoteLine $rInner 'No accounts yet.' $false ($ry + 8) $rw)
        $ry += 36
    } else {
        for ($i = 0; $i -lt $accts.Count; $i++) {
            $acc = $accts[$i]
            $raidWord = if ($acc.Sum.Raids -eq 1) { 'raid' } else { 'raids' }
            $row = New-Object RaidAccountRow
            $row.SetBounds(0, $ry, $rw, 48)
            $row.AccountName = $acc.Name
            $row.SubText = "$(Format-RaidViewCount $acc.Sum.Raids) $raidWord  $dotChar  $(Format-RaidViewCount $acc.Sum.Kept) kept"
            $row.RightText = "$(Format-RaidViewCount $acc.Sum.Gems) gems"
            $row.IsSelected = ($acc.Name -eq $snap.Account)
            $row.ShowBottomBorder = ($i -lt ($accts.Count - 1))
            $row.NameFont = $script:F.Med12
            $row.SubFont = $script:F.Reg11
            $row.RightFont = $script:F.Reg12
            $row.Tag = $acc.Name
            $row.Add_Click({
                param($s, $e)
                $clicked = [string]$s.Tag
                Set-RaidViewAccount $(if ($script:RaidViewState.Account -eq $clicked) { '' } else { $clicked })
            })
            $rInner.Controls.Add($row)
            $ry += 48
        }
    }
    $rInner.Height = [math]::Max(60, $ry + 12)
    $rInner.ResumeLayout()

    $script:RaidViewState.Dirty = $false
    $script:RaidViewState.LastRenderUtc = $nowUtc
    Layout-RaidRewardsPanel
    if ($c.LeftScrollHost) { $c.LeftScrollHost.Bar.Sync() }
    if ($c.RightScrollHost) { $c.RightScrollHost.Bar.Sync() }
}
