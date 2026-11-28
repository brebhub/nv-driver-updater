# Generates a clean multi-resolution Windows .ico (16, 32, 48, 64, 256) and a 256px preview PNG.
param(
    [string]$OutIco = (Join-Path $PSScriptRoot 'app.ico'),
    [string]$OutPreview = (Join-Path $PSScriptRoot 'icon-preview.png')
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

function New-RoundedRectPath([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc($x, $y, $d, $d, 180, 90)
    $path.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $path.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
    $path.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Render-IconBitmap([int]$size) {
    $bmp = New-Object System.Drawing.Bitmap $size, $size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)

    $s = [float]$size
    $pad = $s * 0.055
    $bw = $s - ($pad * 2)
    $rad = $s * 0.22

    # Dark slate tile background with subtle top-to-bottom gradient
    $tilePath = New-RoundedRectPath $pad $pad $bw $bw $rad
    $bgRect = New-Object System.Drawing.RectangleF $pad, $pad, $bw, $bw
    $bgBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        $bgRect,
        [System.Drawing.Color]::FromArgb(255, 28, 33, 40),
        [System.Drawing.Color]::FromArgb(255, 14, 17, 21),
        90.0
    )
    $g.FillPath($bgBrush, $tilePath)

    # Subtle NVIDIA-green glow ring / border around the tile
    $borderWidth = [Math]::Max(1.2, $s * 0.042)
    $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 118, 185, 0), $borderWidth)
    $g.DrawPath($borderPen, $tilePath)

    # Minimalist GPU chip pins (top & bottom subtle ticks on >= 32px)
    if ($size -ge 32) {
        $pinBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(145, 118, 185, 0))
        $pinW = $s * 0.055
        $pinH = $s * 0.065
        foreach ($frac in @(0.30, 0.50, 0.70)) {
            $px = ($s * $frac) - ($pinW / 2)
            $g.FillRectangle($pinBrush, $px, $pad + $borderWidth * 0.4, $pinW, $pinH)
            $g.FillRectangle($pinBrush, $px, $s - $pad - $borderWidth * 0.4 - $pinH, $pinW, $pinH)
        }
        $pinBrush.Dispose()
    }

    # Bright NVIDIA-green gradient for the central update arrow + base bar
    $greenBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        (New-Object System.Drawing.RectangleF ($s * 0.2), ($s * 0.18), ($s * 0.6), ($s * 0.65)),
        [System.Drawing.Color]::FromArgb(255, 154, 228, 22),
        [System.Drawing.Color]::FromArgb(255, 108, 176, 0),
        90.0
    )

    # Downward arrow shaft + head (clean bold polygon)
    $cx = $s * 0.50
    $shaftHalf = $s * 0.095
    $headHalf  = $s * 0.235
    $topY      = $s * 0.23
    $neckY     = $s * 0.47
    $tipY      = $s * 0.67

    $arrowPts = @(
        (New-Object System.Drawing.PointF ($cx - $shaftHalf), $topY),
        (New-Object System.Drawing.PointF ($cx + $shaftHalf), $topY),
        (New-Object System.Drawing.PointF ($cx + $shaftHalf), $neckY),
        (New-Object System.Drawing.PointF ($cx + $headHalf),  $neckY),
        (New-Object System.Drawing.PointF $cx,                $tipY),
        (New-Object System.Drawing.PointF ($cx - $headHalf),  $neckY),
        (New-Object System.Drawing.PointF ($cx - $shaftHalf), $neckY)
    )
    $g.FillPolygon($greenBrush, $arrowPts)

    # Clean horizontal tray/base bar under the arrow
    $barW = $s * 0.48
    $barH = [Math]::Max(2.0, $s * 0.078)
    $barX = $cx - ($barW / 2)
    $barY = $s * 0.725
    $barPath = New-RoundedRectPath $barX $barY $barW $barH ($barH * 0.45)
    $g.FillPath($greenBrush, $barPath)

    $barPath.Dispose()
    $greenBrush.Dispose()
    $borderPen.Dispose()
    $bgBrush.Dispose()
    $tilePath.Dispose()
    $g.Dispose()
    return $bmp
}

$sizes = @(16, 32, 48, 64, 256)
$pngBlobs = @()
foreach ($sz in $sizes) {
    $bmp = Render-IconBitmap $sz
    if ($sz -eq 256 -and $OutPreview) {
        $bmp.Save($OutPreview, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $pngBlobs += ,@($sz, $ms.ToArray())
    $ms.Dispose()
    $bmp.Dispose()
}

# Pack PNG frames into a standard Windows .ico file
$fs = [System.IO.File]::Open($OutIco, [System.IO.FileMode]::Create)
$bw = New-Object System.IO.BinaryWriter($fs)
# ICONDIR header (6 bytes)
$bw.Write([UInt16]0)                   # reserved
$bw.Write([UInt16]1)                   # type = 1 (icon)
$bw.Write([UInt16]$pngBlobs.Count)     # count

$offset = 6 + (16 * $pngBlobs.Count)
foreach ($entry in $pngBlobs) {
    $sz = [int]$entry[0]
    $bytes = [byte[]]$entry[1]
    $dim = if ($sz -ge 256) { [byte]0 } else { [byte]$sz }
    $bw.Write($dim)                    # width
    $bw.Write($dim)                    # height
    $bw.Write([byte]0)                 # color count
    $bw.Write([byte]0)                 # reserved
    $bw.Write([UInt16]1)               # planes
    $bw.Write([UInt16]32)              # bpp
    $bw.Write([UInt32]$bytes.Length)   # image size
    $bw.Write([UInt32]$offset)         # image offset
    $offset += $bytes.Length
}
foreach ($entry in $pngBlobs) {
    $bw.Write([byte[]]$entry[1])
}
$bw.Close()
$fs.Close()
"Generated $OutIco ($($pngBlobs.Count) sizes) and $OutPreview"
