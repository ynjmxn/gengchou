[CmdletBinding()]
param(
    [string]$OutputPath = 'dist\DEPENDENCY_LICENSES.md',
    [string]$Target = 'x86_64-pc-windows-msvc'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

function Get-RelativeDisplayPath([string]$fullPath) {
    $normRoot = $repoRoot.TrimEnd('\', '/') + '\'
    if ($fullPath.StartsWith($normRoot, [StringComparison]::OrdinalIgnoreCase)) {
        return $fullPath.Substring($normRoot.Length).Replace('\', '/')
    }
    return [IO.Path]::GetFileName($fullPath)
}

function Get-TextSha256([string]$text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($text)
        $hashBytes = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

Push-Location $repoRoot
try {
    & cargo fetch --locked --target $Target
    if ($LASTEXITCODE -ne 0) {
        throw "cargo fetch failed with exit code $LASTEXITCODE."
    }

    $metaJson = & cargo metadata --locked --filter-platform $Target --format-version 1
    if ($LASTEXITCODE -ne 0) {
        throw "cargo metadata failed with exit code $LASTEXITCODE."
    }

    $meta = $metaJson | ConvertFrom-Json
    $rootId = $meta.resolve.root
    if ([string]::IsNullOrWhiteSpace($rootId)) {
        throw 'Unable to determine root package ID from cargo metadata.'
    }

    $packages = @(
        $meta.packages |
            Where-Object { $_.id -ne $rootId } |
            Sort-Object -Property @(
                @{ Expression = { $_.name.ToLowerInvariant() } },
                @{ Expression = { $_.name } },
                @{ Expression = { $_.version } }
            )
    )

    if ($packages.Count -eq 0) {
        throw "No dependency packages resolved for target $Target."
    }

    $licenseGroups = @{}
    $groupOrder = [System.Collections.Generic.List[string]]::new()
    $tableLines = [System.Collections.Generic.List[string]]::new()

    foreach ($pkg in $packages) {
        $name = [string]$pkg.name
        $version = [string]$pkg.version
        $declared = if (-not [string]::IsNullOrWhiteSpace($pkg.license)) {
            [string]$pkg.license
        }
        elseif (-not [string]::IsNullOrWhiteSpace($pkg.license_file)) {
            "See $([IO.Path]::GetFileName([string]$pkg.license_file))"
        }
        else {
            throw "Crate $name $version declares neither license nor license_file."
        }

        $tableLines.Add(
            "| [$name](https://crates.io/crates/$name/$version) | $version | $declared |"
        )

        $pkgDir = Split-Path -Parent ([string]$pkg.manifest_path)
        if (-not (Test-Path -LiteralPath $pkgDir -PathType Container)) {
            throw "Package directory not found in local Cargo cache for $name $version."
        }

        $candidateMap = @{}
        if (-not [string]::IsNullOrWhiteSpace($pkg.license_file)) {
            $explicitRel = [string]$pkg.license_file
            $explicitFull = [IO.Path]::GetFullPath((Join-Path $pkgDir $explicitRel))
            if (-not (Test-Path -LiteralPath $explicitFull -PathType Leaf)) {
                throw "Declared license_file not found for $name $version."
            }
            $label = $explicitRel.Replace('\', '/')
            $candidateMap[$label] = $explicitFull
        }

        $discovered = @(
            Get-ChildItem -LiteralPath $pkgDir -File |
                Where-Object {
                    $_.Name -match '^(?i)(LICENSE|LICENCE|COPYING|UNLICENSE|COPYRIGHT)([-._].*)?$' -and
                    $_.Extension -notin @('.png', '.jpg', '.jpeg', '.ico', '.svg', '.rs', '.py', '.sh', '.ps1')
                } |
                Sort-Object -Property @(
                    @{ Expression = { $_.Name.ToLowerInvariant() } },
                    @{ Expression = { $_.Name } }
                )
        )
        foreach ($file in $discovered) {
            if (-not $candidateMap.ContainsKey($file.Name)) {
                $candidateMap[$file.Name] = $file.FullName
            }
        }

        if ($candidateMap.Count -eq 0) {
            throw "No license text file found for $name $version."
        }

        $orderedLabels = @(
            $candidateMap.Keys |
                Sort-Object -Property @(
                    @{ Expression = { $_.ToLowerInvariant() } },
                    @{ Expression = { $_ } }
                )
        )

        foreach ($label in $orderedLabels) {
            $raw = [IO.File]::ReadAllText($candidateMap[$label], [Text.Encoding]::UTF8)
            $normalized = ($raw -replace "`r`n", "`n" -replace "`r", "`n").Trim()
            if ([string]::IsNullOrWhiteSpace($normalized)) {
                throw "Empty license text file ($label) for $name $version."
            }
            $hash = Get-TextSha256 $normalized
            if (-not $licenseGroups.ContainsKey($hash)) {
                $licenseGroups[$hash] = [pscustomobject]@{
                    Text = $normalized
                    AppliesTo = [System.Collections.Generic.List[string]]::new()
                }
                $groupOrder.Add($hash)
            }
            $licenseGroups[$hash].AppliesTo.Add("$name $version ($label)")
        }
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# Rust Dependency Licenses')
    $lines.Add('')
    $lines.Add("Generated from Cargo.lock for target $Target.")
    $lines.Add('The project source and direct provenance are covered by LICENSE and')
    $lines.Add('THIRD_PARTY_NOTICES.md; this file records licenses shipped with the')
    $lines.Add('compiled Rust dependency graph.')
    $lines.Add('')
    $lines.Add('| Crate | Version | Declared license |')
    $lines.Add('|---|---:|---|')
    foreach ($row in $tableLines) {
        $lines.Add($row)
    }
    $lines.Add('')
    $lines.Add('## License texts')

    $index = 0
    foreach ($hash in $groupOrder) {
        $index++
        $group = $licenseGroups[$hash]
        $lines.Add('')
        $lines.Add("### License text $index")
        $lines.Add('')
        $lines.Add('Applies to: ' + ($group.AppliesTo -join '; '))
        $lines.Add('')
        $lines.Add('----- BEGIN LICENSE TEXT -----')
        $lines.Add($group.Text)
        $lines.Add('----- END LICENSE TEXT -----')
    }

    $resolvedOut = if ([IO.Path]::IsPathRooted($OutputPath)) {
        [IO.Path]::GetFullPath($OutputPath)
    }
    else {
        [IO.Path]::GetFullPath((Join-Path $repoRoot $OutputPath))
    }
    $parentDir = Split-Path -Parent $resolvedOut
    if (-not [string]::IsNullOrWhiteSpace($parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($resolvedOut, ($lines -join "`n") + "`n", $utf8NoBom)

    $displayPath = Get-RelativeDisplayPath $resolvedOut
    Write-Output "Generated $displayPath ($($packages.Count) crates, $($groupOrder.Count) license texts)."
}
finally {
    Pop-Location
}
