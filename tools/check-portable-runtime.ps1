[CmdletBinding()]
param(
    [string]$ExecutablePath = 'target\release\gengchou.exe'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = [IO.Path]::GetFullPath([IO.Path]::Combine($PSScriptRoot, '..'))

function Get-HomePath {
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        return $env:USERPROFILE
    }
    $homeValue = [string]$HOME
    if (-not [string]::IsNullOrWhiteSpace($homeValue)) {
        return $homeValue
    }
    return $null
}

function Combine-PathText([string]$left, [string]$right) {
    if ([string]::IsNullOrWhiteSpace($left)) {
        return $right
    }
    if ([string]::IsNullOrWhiteSpace($right)) {
        return $left
    }
    return [IO.Path]::Combine($left, $right)
}

function Get-CargoRegistrySrcPath {
    $cargoHome = $env:CARGO_HOME
    if ([string]::IsNullOrWhiteSpace($cargoHome)) {
        $homePath = Get-HomePath
        if ([string]::IsNullOrWhiteSpace($homePath)) {
            return $null
        }
        $cargoHome = Combine-PathText $homePath '.cargo'
    }
    return (Combine-PathText $cargoHome 'registry\src')
}

function Get-FallbackPathVariants([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        return @()
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $variants = New-Object System.Collections.Generic.List[string]
    foreach ($form in @($path, $path.Replace('\', '/'), $path.Replace('/', '\'), $path.TrimEnd('\', '/'))) {
        if ([string]::IsNullOrWhiteSpace($form)) {
            continue
        }
        if ($seen.Add($form)) {
            $variants.Add($form)
        }
        $slashForm = $form.Replace('\', '/')
        if ($seen.Add($slashForm)) {
            $variants.Add($slashForm)
        }
        $backslashForm = $form.Replace('/', '\')
        if ($seen.Add($backslashForm)) {
            $variants.Add($backslashForm)
        }
    }
    return @($variants | Sort-Object { $_.Length } -Descending)
}

function Get-PathVariants([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        return @()
    }

    try {
        $full = $path
        try {
            $full = [IO.Path]::GetFullPath($path)
        }
        catch {
        }

        $candidates = @(
            $path,
            $full,
            $path.TrimEnd('\', '/'),
            $full.TrimEnd('\', '/')
        )
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $variants = New-Object System.Collections.Generic.List[string]
        foreach ($candidate in $candidates) {
            if ([string]::IsNullOrWhiteSpace($candidate)) {
                continue
            }
            foreach ($form in @($candidate, $candidate.Replace('\', '/'), $candidate.Replace('/', '\'))) {
                if ($seen.Add($form)) {
                    $variants.Add($form)
                }
            }
        }
        return @($variants | Sort-Object { $_.Length } -Descending)
    }
    catch {
        try {
            return @(Get-FallbackPathVariants $path)
        }
        catch {
            return @($path)
        }
    }
}

function ConvertTo-RedactedText([string]$text) {
    if ([string]::IsNullOrEmpty($text)) {
        return $text
    }

    $result = $text
    $replacements = @(
        @{ Path = $repoRoot; Token = '<repo>' },
        @{ Path = $PSCommandPath; Token = '<script>' }
    )

    try {
        $replacements += @{ Path = (Get-HomePath); Token = '<home>' }
    }
    catch {
    }

    try {
        $replacements += @{ Path = (Get-CargoRegistrySrcPath); Token = '<cargo-registry-src>' }
    }
    catch {
    }

    foreach ($replacement in $replacements) {
        try {
            foreach ($variant in (Get-PathVariants $replacement.Path)) {
                if ([string]::IsNullOrWhiteSpace($variant)) {
                    continue
                }
                $result = [regex]::Replace($result, [regex]::Escape($variant), $replacement.Token, 'IgnoreCase')
            }
        }
        catch {
        }
    }

    return $result
}

function Stop-Check([string]$message) {
    $safe = 'Portable runtime check failed.'
    try {
        $redacted = ConvertTo-RedactedText $message
        if (-not [string]::IsNullOrEmpty($redacted)) {
            $safe = $redacted
        }
    }
    catch {
        $safe = 'Portable runtime check failed.'
    }

    try {
        [Console]::Error.WriteLine($safe)
    }
    catch {
    }
    exit 1
}

function Get-DisplayPath([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) {
        return 'target\release\gengchou.exe'
    }

    $full = $path
    try {
        if (Test-Path -LiteralPath $path) {
            $full = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $path).Path)
        }
        else {
            $full = [IO.Path]::GetFullPath($path)
        }
    }
    catch {
        try {
            return [IO.Path]::GetFileName($path)
        }
        catch {
            return 'executable'
        }
    }

    $normalizedRoot = $repoRoot.TrimEnd('\', '/')
    if ($full.Equals($normalizedRoot, [StringComparison]::OrdinalIgnoreCase)) {
        return '.'
    }

    $prefix = $normalizedRoot + [IO.Path]::DirectorySeparatorChar
    if ($full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($prefix.Length)
    }

    $altPrefix = $normalizedRoot + '/'
    if ($full.StartsWith($altPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($altPrefix.Length)
    }

    $leaf = [IO.Path]::GetFileName($full)
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        return 'executable'
    }
    return $leaf
}

function Get-ScanText([byte[]]$bytes) {
    # Latin-1 preserves a 1:1 byte mapping so ASCII prefixes remain searchable.
    return [Text.Encoding]::GetEncoding(28591).GetString($bytes)
}

function Count-PrefixHits([string]$haystack, [string[]]$prefixes) {
    $positions = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($prefix in $prefixes) {
        if ([string]::IsNullOrWhiteSpace($prefix)) {
            continue
        }
        $index = 0
        while ($true) {
            $found = $haystack.IndexOf($prefix, $index, [StringComparison]::OrdinalIgnoreCase)
            if ($found -lt 0) {
                break
            }
            [void]$positions.Add($found)
            $index = $found + [Math]::Max($prefix.Length, 1)
        }
    }
    return $positions.Count
}

try {
    $displayPath = Get-DisplayPath $ExecutablePath

    if (-not (Test-Path -LiteralPath $ExecutablePath -PathType Leaf)) {
        Stop-Check "Executable not found: $displayPath"
    }

    $resolvedPath = (Resolve-Path -LiteralPath $ExecutablePath).Path
    $bytes = [IO.File]::ReadAllBytes($resolvedPath)
    $ascii = [Text.Encoding]::ASCII.GetString($bytes)
    $scanText = Get-ScanText $bytes
    $utf8 = [Text.Encoding]::UTF8.GetString($bytes)

    # PE import names are stored as ASCII strings. Reject runtime DLL families that
    # make the portable executable depend on a separately installed MSVC runtime.
    $forbiddenPattern = '(?i)(?:VCRUNTIME[0-9_]*|MSVCP[0-9_]*|api-ms-win-crt-[a-z0-9-]+)\.dll'
    $forbiddenImports = @(
        [regex]::Matches($ascii, $forbiddenPattern) |
            ForEach-Object { $_.Value.ToLowerInvariant() } |
            Sort-Object -Unique
    )

    if ($forbiddenImports.Count -ne 0) {
        $details = 'External runtime imports: {0}.' -f ($forbiddenImports -join ', ')
        Stop-Check (
            "Portable runtime check failed. $details " +
            'Build the x64 MSVC target with target-feature=+crt-static.'
        )
    }

    $repoHits = [Math]::Max(
        (Count-PrefixHits $scanText (Get-PathVariants $repoRoot)),
        (Count-PrefixHits $utf8 (Get-PathVariants $repoRoot))
    )
    $homeHits = [Math]::Max(
        (Count-PrefixHits $scanText (Get-PathVariants (Get-HomePath))),
        (Count-PrefixHits $utf8 (Get-PathVariants (Get-HomePath)))
    )
    $registryHits = [Math]::Max(
        (Count-PrefixHits $scanText (Get-PathVariants (Get-CargoRegistrySrcPath))),
        (Count-PrefixHits $utf8 (Get-PathVariants (Get-CargoRegistrySrcPath)))
    )

    if (($repoHits + $homeHits + $registryHits) -ne 0) {
        Stop-Check (
            'Portable runtime check failed. Path prefix hits: repo={0}, home={1}, cargo-registry-src={2}.' -f
            $repoHits, $homeHits, $registryHits
        )
    }

    Write-Output "Portable runtime check passed: $displayPath"
    exit 0
}
catch {
    Stop-Check 'Portable runtime check failed.'
}
