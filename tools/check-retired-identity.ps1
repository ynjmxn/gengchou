[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptPath = $MyInvocation.MyCommand.Path
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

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

function Stop-Check([string]$message) {
    [Console]::Error.WriteLine((ConvertTo-RedactedText $message))
    exit 1
}

function Invoke-GitCapture {
    param([Parameter(Mandatory = $true)][string[]]$GitArgs)

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & git @GitArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }

    $stdout = New-Object System.Collections.Generic.List[string]
    $stderr = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $stderr.Add([string]$item)
        }
        else {
            $stdout.Add([string]$item)
        }
    }
    return @{
        Code   = $code
        StdOut = @($stdout)
        StdErr = @($stderr)
    }
}

try {
    $retiredTokens = @(
        ('AI' + 'UsageMonitor'),
        ('AI Usage' + ' Monitor'),
        ('ai-usage-' + 'monitor'),
        ('AI' + 'UM_')
    )
    $grepPattern = ($retiredTokens | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $retiredPublisherPattern = [regex]::Escape(('yin' + 'jianxxx'))

    $publisherScan = Invoke-GitCapture -GitArgs @('grep', '--untracked', '-n', '-i', '-E', $retiredPublisherPattern, '--', '.')
    $retiredPublisherExitCode = $publisherScan.Code
    if ($retiredPublisherExitCode -notin @(0, 1)) {
        Stop-Check "Retired publisher identity scan failed with exit code $retiredPublisherExitCode."
    }
    $retiredPublisherResults = @()
    if ($retiredPublisherExitCode -eq 0) {
        $retiredPublisherResults = @($publisherScan.StdOut)
    }
    if ($retiredPublisherResults.Count -ne 0) {
        $locations = @(
            foreach ($hit in $retiredPublisherResults) {
                if ($hit -match '^(?<path>.*?):(?<line>\d+):') {
                    "$($Matches.path.Replace('\', '/')):$($Matches.line) (retired-publisher)"
                }
                else {
                    'unparseable-hit (retired-publisher)'
                }
            }
        )
        $details = $locations -join [Environment]::NewLine
        Stop-Check "Retired publisher identity remains in the current tree:`n$details"
    }

    $identityScan = Invoke-GitCapture -GitArgs @('grep', '--untracked', '-n', '-E', $grepPattern, '--', '.')
    $grepExitCode = $identityScan.Code
    if ($grepExitCode -notin @(0, 1)) {
        Stop-Check "git grep failed with exit code $grepExitCode."
    }
    $grepResults = @()
    if ($grepExitCode -eq 0) {
        $grepResults = @($identityScan.StdOut)
    }

    $chineseHeadingText = [Text.Encoding]::UTF8.GetString(
        [Convert]::FromBase64String('IyMg6Ie06LCi5LiO6K645Y+v6K+B')
    )
    $englishHeadings = @(Select-String -LiteralPath 'README.md' -Pattern '^## Acknowledgements & license$' -Encoding UTF8)
    $chineseHeadings = @(Select-String -LiteralPath 'README.zh-CN.md' -Pattern ('^' + [regex]::Escape($chineseHeadingText) + '$') -Encoding UTF8)
    if ($englishHeadings.Count -ne 1 -or $chineseHeadings.Count -ne 1) {
        Stop-Check 'Each README must contain exactly one acknowledgements heading.'
    }
    $englishLastHeading = Select-String -LiteralPath 'README.md' -Pattern '^## ' -Encoding UTF8 |
        Select-Object -Last 1
    $chineseLastHeading = Select-String -LiteralPath 'README.zh-CN.md' -Pattern '^## ' -Encoding UTF8 |
        Select-Object -Last 1
    if (
        $englishHeadings[0].LineNumber -ne $englishLastHeading.LineNumber -or
        $chineseHeadings[0].LineNumber -ne $chineseLastHeading.LineNumber
    ) {
        Stop-Check 'The acknowledgements section must be the final level-two README section.'
    }
    $readmeSectionLines = @{
        'README.md' = $englishHeadings[0].LineNumber
        'README.zh-CN.md' = $chineseHeadings[0].LineNumber
    }
    $readmeHits = @{
        'README.md' = 0
        'README.zh-CN.md' = 0
    }
    $violations = [System.Collections.Generic.List[string]]::new()

    $fileScan = Invoke-GitCapture -GitArgs @('ls-files', '--cached', '--others', '--exclude-standard')
    if ($fileScan.Code -ne 0) {
        Stop-Check "git ls-files failed with exit code $($fileScan.Code)."
    }
    $filePaths = @($fileScan.StdOut)
    foreach ($filePath in $filePaths) {
        if ($filePath -match $grepPattern) {
            $violations.Add("$($filePath.Replace('\', '/')) (retired-identity-filename)")
        }
    }

    foreach ($result in $grepResults) {
        if ($result -notmatch '^(?<path>.*?):(?<line>\d+):') {
            $violations.Add('unparseable-hit (retired-identity)')
            continue
        }

        $path = $Matches.path.Replace('\', '/')
        $lineNumber = [int]$Matches.line

        if ($readmeSectionLines.ContainsKey($path)) {
            if ($lineNumber -gt $readmeSectionLines[$path]) {
                $readmeHits[$path]++
                continue
            }
        }

        $violations.Add("${path}:${lineNumber} (retired-identity)")
    }

    foreach ($path in $readmeHits.Keys) {
        if ($readmeHits[$path] -ne 1) {
            $violations.Add(
                "$path must contain exactly one retired-name history line in its acknowledgements section; found $($readmeHits[$path])."
            )
        }
    }

    if ($violations.Count -ne 0) {
        $details = $violations -join [Environment]::NewLine
        Stop-Check "Retired identity allowlist check failed:`n$details"
    }

    Write-Output "Retired identity and publisher checks passed ($($grepResults.Count) historical lines)."
    exit 0
}
catch {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) { $message = 'Retired identity check failed.' }
    Stop-Check $message
}
