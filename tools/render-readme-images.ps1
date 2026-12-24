# Renders every README preview image from the app's deterministic dump
# modes, so the documentation never depends on hand-taken screenshots.
#
#   powershell -ExecutionPolicy Bypass -File tools\render-readme-images.ps1
#
# Outputs (all PNG, written to .github/readme/):
#   detail-popup-{en,zh}-{dark,light}.png       detail popup, per language and theme
#   widget-badges-dark.png / -light.png         taskbar widget, normal state
#   widget-badges-warn-dark.png                 taskbar widget, warning takeover
#   floating-rows-dark.png / -light.png         floating window, normal state
#   tray-icons-dark.png / -light.png            four provider tray icons composed
#                                               at taskbar size on the widget's
#                                               own background colour
#
# The tray strip mirrors the app's real 26px taskbar rendering: 64px dumps are
# downscaled with high-quality bicubic interpolation and composed with 12px
# margins/gaps; the background colour is sampled from the matching widget dump
# so every image in the README shares one palette.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$exe = Join-Path $repoRoot 'target\debug\gengchou.exe'
$dumpRoot = Join-Path $repoRoot 'tmp\readme-dumps'
$outDir = Join-Path $repoRoot '.github\readme'
$scriptPath = $MyInvocation.MyCommand.Path

function Get-PathVariants([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return @() }
    $full = $path
    try { $full = [IO.Path]::GetFullPath($path) } catch { }
    $candidates = @(
        $path,
        $full,
        $path.TrimEnd('\', '/'),
        $full.TrimEnd('\', '/')
    )
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $variants = New-Object System.Collections.Generic.List[string]
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        foreach ($form in @($candidate, $candidate.Replace('\', '/'), $candidate.Replace('/', '\'))) {
            if ($seen.Add($form)) { $variants.Add($form) }
        }
    }
    return @($variants | Sort-Object { $_.Length } -Descending)
}

function ConvertTo-RedactedText([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return $text }
    $result = $text
    foreach ($variant in (Get-PathVariants $repoRoot)) {
        $result = [regex]::Replace($result, [regex]::Escape($variant), '<repo>', 'IgnoreCase')
    }
    foreach ($variant in (Get-PathVariants $scriptPath)) {
        $result = [regex]::Replace($result, [regex]::Escape($variant), '<script>', 'IgnoreCase')
    }
    $homePath = $env:USERPROFILE
    if ([string]::IsNullOrWhiteSpace($homePath)) { $homePath = [string]$HOME }
    foreach ($variant in (Get-PathVariants $homePath)) {
        $result = [regex]::Replace($result, [regex]::Escape($variant), '<home>', 'IgnoreCase')
    }
    return $result
}

function Write-RedactedHost([string]$text) {
    Write-Host (ConvertTo-RedactedText $text)
}

function Fail-Render([string]$message, [int]$code = 1) {
    if ($code -eq 0) { $code = 1 }
    [Console]::Error.WriteLine((ConvertTo-RedactedText $message))
    exit $code
}

function Read-Utf8File([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    return [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
}

function Invoke-CargoBuildLocked {
    $stdoutFile = [IO.Path]::GetTempFileName()
    $stderrFile = [IO.Path]::GetTempFileName()
    try {
        $cargo = Get-Command cargo -ErrorAction Stop | Select-Object -ExpandProperty Source
        $process = Start-Process -FilePath $cargo -ArgumentList @('build', '--locked') -WorkingDirectory $repoRoot -NoNewWindow -Wait -PassThru -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
        return @{
            ExitCode = [int]$process.ExitCode
            StdOut   = Read-Utf8File $stdoutFile
            StdErr   = Read-Utf8File $stderrFile
        }
    }
    finally {
        Remove-Item -LiteralPath $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
    }
}

Push-Location $repoRoot
try {
    $build = Invoke-CargoBuildLocked
    if (-not [string]::IsNullOrEmpty($build.StdOut)) {
        [Console]::Out.Write((ConvertTo-RedactedText $build.StdOut))
    }
    if (-not [string]::IsNullOrEmpty($build.StdErr)) {
        [Console]::Error.Write((ConvertTo-RedactedText $build.StdErr))
    }
    if ($build.ExitCode -ne 0) { Fail-Render 'cargo build failed' $build.ExitCode }

    if (Test-Path $dumpRoot) { Remove-Item -Recurse -Force $dumpRoot }
    New-Item -ItemType Directory -Force $dumpRoot | Out-Null
    New-Item -ItemType Directory -Force $outDir | Out-Null

    # GUI-subsystem binary: Start-Process -Wait is required, the shell would
    # otherwise continue before the dump files exist.
    foreach ($lang in @('en', 'zh')) {
        foreach ($theme in @('dark', 'light')) {
            Start-Process -Wait -FilePath $exe -ArgumentList '--dump-detail-popup', "$dumpRoot\popup-$lang-$theme", $lang, $theme
        }
    }
    Start-Process -Wait -FilePath $exe -ArgumentList '--dump-widget', "$dumpRoot\widget"
    Start-Process -Wait -FilePath $exe -ArgumentList '--dump-tray-icons', "$dumpRoot\tray"

    function Get-DisplayPath([string]$fullPath) {
        $prefix = $repoRoot.TrimEnd('\', '/') + '\'
        if ($fullPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            return $fullPath.Substring($prefix.Length).Replace('\', '/')
        }
        return [IO.Path]::GetFileName($fullPath)
    }

    function Convert-BmpToPng([string]$bmpPath, [string]$pngPath) {
        if (-not (Test-Path -LiteralPath $bmpPath)) { Fail-Render "missing dump: $(Get-DisplayPath $bmpPath)" }
        $img = [System.Drawing.Image]::FromFile($bmpPath)
        try { $img.Save($pngPath, [System.Drawing.Imaging.ImageFormat]::Png) }
        finally { $img.Dispose() }
        Write-RedactedHost "wrote $(Get-DisplayPath $pngPath)"
    }

    foreach ($lang in @('en', 'zh')) {
        foreach ($theme in @('dark', 'light')) {
            Convert-BmpToPng "$dumpRoot\popup-$lang-$theme\detail-popup.bmp" "$outDir\detail-popup-$lang-$theme.png"
        }
    }
    Convert-BmpToPng "$dumpRoot\widget\badges-normal-dark.bmp" "$outDir\widget-badges-dark.png"
    Convert-BmpToPng "$dumpRoot\widget\badges-normal-light.bmp" "$outDir\widget-badges-light.png"
    Convert-BmpToPng "$dumpRoot\widget\badges-warn-dark.bmp" "$outDir\widget-badges-warn-dark.png"
    Convert-BmpToPng "$dumpRoot\widget\rows-normal-dark.bmp" "$outDir\floating-rows-dark.png"
    Convert-BmpToPng "$dumpRoot\widget\rows-normal-light.bmp" "$outDir\floating-rows-light.png"

    function Read-ArgbBmp([string]$bmpPath) {
        # The tray dumps are 32bpp BGRA with real per-pixel alpha (icons have
        # no rectangular plate; the taskbar shows through). System.Drawing
        # loads such BMPs as alpha-less 32bppRgb, so copy the raw pixels into
        # an ARGB bitmap instead.
        $bytes = [IO.File]::ReadAllBytes($bmpPath)
        $size = 64
        $bmp = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $rect = New-Object System.Drawing.Rectangle(0, 0, $size, $size)
        $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::WriteOnly, $bmp.PixelFormat)
        try {
            [System.Runtime.InteropServices.Marshal]::Copy($bytes, 54, $data.Scan0, $size * $size * 4)
        }
        finally { $bmp.UnlockBits($data) }
        return $bmp
    }

    function Compose-TrayStrip([string]$theme, [string]$pngPath) {
        # Background sampled from the same theme's widget dump keeps the tray
        # strip visually continuous with the widget previews.
        $sampleBmp = [System.Drawing.Bitmap]::FromFile("$dumpRoot\widget\badges-normal-$theme.bmp")
        try { $bg = $sampleBmp.GetPixel(0, 0) } finally { $sampleBmp.Dispose() }

        $iconSize = 26
        $margin = 12
        $gap = 12
        $icons = @("claude-72-48-$theme.bmp", "codex-42-12-$theme.bmp", "ag-single-60-$theme.bmp", "grok-single-23-$theme.bmp")
        $width = $margin * 2 + $iconSize * $icons.Count + $gap * ($icons.Count - 1)
        $height = $iconSize + $margin * 2

        $canvas = New-Object System.Drawing.Bitmap($width, $height)
        $g = [System.Drawing.Graphics]::FromImage($canvas)
        try {
            $g.Clear($bg)
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $x = $margin
            foreach ($name in $icons) {
                $icon = Read-ArgbBmp "$dumpRoot\tray\$name"
                try { $g.DrawImage($icon, $x, $margin, $iconSize, $iconSize) }
                finally { $icon.Dispose() }
                $x += $iconSize + $gap
            }
        }
        finally { $g.Dispose() }
        try { $canvas.Save($pngPath, [System.Drawing.Imaging.ImageFormat]::Png) }
        finally { $canvas.Dispose() }
        Write-RedactedHost "wrote $(Get-DisplayPath $pngPath)"
    }

    Compose-TrayStrip 'dark' "$outDir\tray-icons-dark.png"
    Compose-TrayStrip 'light' "$outDir\tray-icons-light.png"

    Write-RedactedHost 'README images rendered.'
}
catch {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) { $message = 'README image render failed' }
    Fail-Render $message
}
finally {
    Pop-Location
}
