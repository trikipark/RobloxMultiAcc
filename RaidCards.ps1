# Draws the raid bot's cards in the manager's colors, font and rows. RaidBot.ps1 loads this file.
Add-Type -AssemblyName System.Drawing
if (!('SmallPng' -as [type])) { try { Add-Type -Path "$PSScriptRoot\SmallPng.cs" -ReferencedAssemblies System.Drawing } catch { } }   # without it the pictures are only bigger

$script:CardWidth = 360; $script:CardEdge = 20
$script:CardColors = @{}
@{ Back = '#000000'; Line = '#1d1f24'; RowLine = '#181a1e'; Strong = '#d4d8e0'; Text = '#c8ccd4'; Muted = '#8f95a0'; Label = '#848a94'; Amber = '#d3b172' }.GetEnumerator() |
    ForEach-Object { $script:CardColors[$_.Key] = [Drawing.ColorTranslator]::FromHtml($_.Value) }

# The game's rarities, best first, in its own colors. Divine is a rainbow there too.
$script:Rarities = 'Divine', 'Secret', 'Limited', 'Mythic', 'Legendary', 'Epic', 'Rare', 'Uncommon', 'Common'
$script:RarityColors = @{
    Divine = '#ff5a6e', '#ffd24a', '#5ff08a', '#4fd6ff', '#b77bff', '#ff96dc'
    Secret = '#c9b0ff'; Limited = '#3cebc8'; Mythic = '#ff466e'; Legendary = '#ffc42e'; Epic = '#c460ff'; Rare = '#4aa0ff'; Uncommon = '#7bd66b'; Common = '#b4b6c2'
}

$script:CardFontFiles = New-Object Drawing.Text.PrivateFontCollection
Get-ChildItem -Path "$PSScriptRoot\fonts\*.ttf" -ErrorAction SilentlyContinue | ForEach-Object { $script:CardFontFiles.AddFontFile($_.FullName) }
function New-CardFont([string]$family, [string]$spare, [float]$size) {
    $found = $script:CardFontFiles.Families | Where-Object { $_.Name -eq $family } | Select-Object -First 1
    if (!$found) { $found = New-Object Drawing.FontFamily $spare }
    return New-Object Drawing.Font($found, $size, [Drawing.FontStyle]::Regular, [Drawing.GraphicsUnit]::Pixel)
}
$script:CardFonts = @{
    Title = New-CardFont 'Inter SemiBold' 'Segoe UI Semibold' 15
    Label = New-CardFont 'Inter SemiBold' 'Segoe UI Semibold' 12
    Row   = New-CardFont 'Inter Medium' 'Segoe UI' 14
    Age   = New-CardFont 'Inter Medium' 'Segoe UI' 13
    Small = New-CardFont 'Inter Medium' 'Segoe UI' 12
    Sign  = New-CardFont 'Inter Medium' 'Segoe UI' 11
}
$script:CardFormat = New-Object Drawing.StringFormat([Drawing.StringFormat]::GenericTypographic)
$script:CardFormat.FormatFlags = [Drawing.StringFormatFlags]'NoWrap, NoClip'
$script:CardFormat.Trimming = [Drawing.StringTrimming]::EllipsisCharacter

# A card of this height as PNG bytes. $draw gets the drawing surface. The upload to Telegram
# is slow (about 100 KB a second), so the file has to be small: about 1100 to 1300 pixels across, as many as a phone shows.
function New-Card([int]$height, [scriptblock]$draw, [int]$across = $script:CardWidth) {
    $scale = if ($across -gt 400) { 2 } else { 3 }
    $picture = New-Object Drawing.Bitmap(($across * $scale), ($height * $scale), [Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [Drawing.Graphics]::FromImage($picture)
    $file = New-Object IO.MemoryStream
    try {
        $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAlias'
        $g.Clear($script:CardColors.Back); $g.ScaleTransform($scale, $scale)
        & $draw $g
        $bytes = try { [SmallPng]::Write($picture, 256) } catch { $picture.Save($file, [Drawing.Imaging.ImageFormat]::Png); $file.ToArray() }
        return , $bytes
    } finally { $file.Dispose(); $g.Dispose(); $picture.Dispose() }
}

# Writes one line of text centered on $middle and returns its width. With -Right, $x is where the text ends.
function Add-CardText($g, [string]$text, [string]$font, [string]$color, [float]$x, [float]$middle, [float]$room = 320, [switch]$Right) {
    $useFont = $script:CardFonts[$font]
    $width = [Math]::Min($room, [Math]::Ceiling($g.MeasureString($text, $useFont, [Drawing.PointF]::Empty, $script:CardFormat).Width + 0.5))
    $left = if ($Right) { $x - $width } else { $x }
    $height = $useFont.GetHeight($g)
    $brush = New-Object Drawing.SolidBrush $script:CardColors[$color]
    $g.DrawString($text, $useFont, $brush, (New-Object Drawing.RectangleF($left, ($middle - $height / 2), $width, ($height + 2))), $script:CardFormat)
    $brush.Dispose()
    return $width
}

function Add-CardLine($g, [float]$y, [string]$color, [float]$x = $script:CardEdge, [float]$long = $script:CardWidth - 2 * $script:CardEdge) {
    $brush = New-Object Drawing.SolidBrush $script:CardColors[$color]
    $g.FillRectangle($brush, $x, $y, $long, [float]1)
    $brush.Dispose()
}

# Two texts on one line: the right one in full, the left one shortened if it would touch it.
function Add-CardPair($g, [float]$middle, [string]$left, [string]$leftFont, [string]$leftColor, [string]$right, [string]$rightFont, [string]$rightColor, [float]$end = 340) {
    $used = Add-CardText $g $right $rightFont $rightColor $end $middle 220 -Right
    [void](Add-CardText $g $left $leftFont $leftColor $script:CardEdge $middle ($end - $script:CardEdge - $used - 16))
}

function New-RarityBrush([string]$rarity, [float]$x, [float]$width) {
    $colors = @($script:RarityColors[$rarity] | Where-Object { $_ } | ForEach-Object { [Drawing.ColorTranslator]::FromHtml($_) })
    if (!$colors.Count) { return New-Object Drawing.SolidBrush $script:CardColors.Label }
    if ($colors.Count -eq 1) { return New-Object Drawing.SolidBrush $colors[0] }
    $brush = New-Object Drawing.Drawing2D.LinearGradientBrush((New-Object Drawing.PointF(($x - 1), 0)), (New-Object Drawing.PointF(($x + $width + 1), 0)), $colors[0], $colors[-1])
    $blend = New-Object Drawing.Drawing2D.ColorBlend $colors.Count
    $blend.Colors = [Drawing.Color[]]$colors
    $blend.Positions = [float[]]@(0..($colors.Count - 1) | ForEach-Object { $_ / ($colors.Count - 1) })
    $brush.InterpolationColors = $blend
    return $brush
}

# The rarity in capitals, a little spaced out, in the game's color.
function Add-CardRarity($g, [string]$rarity, [float]$x, [float]$middle) {
    $font = $script:CardFonts.Label; $letters = @($rarity.ToUpperInvariant().ToCharArray() | ForEach-Object { [string]$_ })
    $widths = @($letters | ForEach-Object { $g.MeasureString($_, $font, [Drawing.PointF]::Empty, $script:CardFormat).Width + 0.6 })
    $brush = New-RarityBrush $rarity $x ($widths | Measure-Object -Sum).Sum
    foreach ($i in 0..($letters.Count - 1)) {
        $g.DrawString($letters[$i], $font, $brush, [float]$x, [float]($middle - $font.GetHeight($g) / 2), $script:CardFormat)
        $x += $widths[$i]
    }
    $brush.Dispose()
}

function New-RoundBox([float]$x, [float]$y, [float]$width, [float]$height, [float]$radius) {
    $path = New-Object Drawing.Drawing2D.GraphicsPath; $d = 2 * $radius; $right = $x + $width - $d; $bottom = $y + $height - $d
    $path.AddArc($x, $y, $d, $d, 180, 90); $path.AddArc($right, $y, $d, $d, 270, 90)
    $path.AddArc($right, $bottom, $d, $d, 0, 90); $path.AddArc($x, $bottom, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

# The item's picture from the game in a box with a border in its rarity's color. Without a picture the box stays empty.
function Add-CardPicture($g, [string]$path, [string]$rarity, [float]$x, [float]$y, [float]$size, [float]$radius) {
    $box = New-RoundBox ($x + 0.75) ($y + 0.75) ($size - 1.5) ($size - 1.5) $radius
    $back = New-Object Drawing.SolidBrush ([Drawing.ColorTranslator]::FromHtml('#191230'))
    $edge = New-RarityBrush $rarity $x $size; $pen = New-Object Drawing.Pen($edge, 1.5)
    $file = $null; $image = $null; $state = $g.Save()
    try {
        $g.FillPath($back, $box)
        if ($path) {
            try {
                $file = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($path)); $image = [Drawing.Image]::FromStream($file)
                $g.SetClip($box, [Drawing.Drawing2D.CombineMode]::Intersect); $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'
                $g.DrawImage($image, $x, $y, $size, $size)
            } catch { }   # an item without its picture is better than no card
        }
    } finally { $g.Restore($state) }
    $g.DrawPath($pen, $box)
    foreach ($thing in $image, $file, $pen, $edge, $back, $box) { if ($thing) { $thing.Dispose() } }
}

# Title on the left; on the right the time, amber when $old.
function Add-CardHeader($g, [string]$title, [string]$age, [bool]$old, [float]$end = 340) {
    Add-CardPair $g 29.5 $title 'Title' 'Strong' $age 'Age' $(if ($old) { 'Amber' } else { 'Muted' }) $end
    Add-CardLine $g 55 'Line' $script:CardEdge ($end - $script:CardEdge)
}
