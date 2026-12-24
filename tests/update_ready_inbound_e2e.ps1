[CmdletBinding()]
param(
    [string]$BinaryPath = '',
    [string]$TimeoutSeconds = '10'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:RepoRoot = $null
$script:ScriptPath = $MyInvocation.MyCommand.Path
$script:Stage = 'initialize'
$script:Failed = $false
$script:BinaryPathForRedaction = $BinaryPath
$script:TestRoot = $null
$script:E2ERoot = $null
$script:ParsedTimeoutSeconds = 10
$e2eRoot = $null
$testRoot = $null
$readyDir = $null
$marker = $null
$lock = $null

function Get-PathVariants {
    param([string]$PathValue)

    if ([string]::IsNullOrWhiteSpace($PathValue)) {
        return @()
    }
    $full = $PathValue
    try {
        $full = [IO.Path]::GetFullPath($PathValue)
    }
    catch {
    }
    $candidates = @(
        $PathValue,
        $full,
        $PathValue.TrimEnd('\', '/'),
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
                [void]$variants.Add($form)
            }
        }
    }
    return @($variants | Sort-Object { $_.Length } -Descending)
}

function ConvertTo-RedactedText {
    param([string]$Text)

    if ([string]::IsNullOrEmpty($Text)) {
        return $Text
    }

    $result = $Text
    $pairs = @(
        @{ Path = $script:RepoRoot; Token = '<repo>' },
        @{ Path = $PSScriptRoot; Token = '<script-dir>' },
        @{ Path = $script:ScriptPath; Token = '<script>' },
        @{ Path = $script:BinaryPathForRedaction; Token = '<binary>' },
        @{ Path = $script:TestRoot; Token = '<test-root>' },
        @{ Path = $env:USERPROFILE; Token = '<home>' },
        @{ Path = $env:TEMP; Token = '<temp>' },
        @{ Path = $env:TMP; Token = '<temp>' },
        @{ Path = $env:LOCALAPPDATA; Token = '<local-app-data>' },
        @{ Path = $env:APPDATA; Token = '<app-data>' }
    )
    foreach ($pair in $pairs) {
        foreach ($variant in (Get-PathVariants -PathValue ([string]$pair.Path))) {
            $result = [regex]::Replace($result, [regex]::Escape($variant), [string]$pair.Token, 'IgnoreCase')
        }
    }
    $result = [regex]::Replace($result, '[A-Za-z]:\\[^\s]*', '<path>')
    $result = [regex]::Replace($result, '[A-Za-z]:/[^\s]*', '<path>')
    $result = [regex]::Replace($result, '\\\\[^\s]+', '<path>')
    return $result
}

function Fail-E2E {
    param([Parameter(Mandatory)][string]$Message)
    throw [System.InvalidOperationException]::new($Message)
}

function Initialize-NativeProcessEnv {
    if ('GengchouNativeEnv' -as [type]) {
        return
    }
    Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
public static class GengchouNativeEnv {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetEnvironmentVariableW(string lpName, string lpValue);

    public static bool Remove(string name) {
        return SetEnvironmentVariableW(name, null);
    }

    public static bool Set(string name, string value) {
        return SetEnvironmentVariableW(name, value);
    }
}
"@
}

function Get-ProcessEnvSnapshot {
    param([Parameter(Mandatory)][string]$Name)

    $variables = [Environment]::GetEnvironmentVariables('Process')
    $exists = $false
    $value = $null
    foreach ($key in $variables.Keys) {
        if ([StringComparer]::OrdinalIgnoreCase.Equals([string]$key, $Name)) {
            $exists = $true
            $raw = $variables[$key]
            if ($null -eq $raw) {
                $value = ''
            }
            else {
                $value = [string]$raw
            }
            break
        }
    }
    return [pscustomobject]@{
        Name = $Name
        Exists = $exists
        Value = $value
    }
}

function Restore-ProcessEnvSnapshot {
    param([Parameter(Mandatory)]$Snapshot)

    if ($Snapshot.Exists) {
        if (-not [GengchouNativeEnv]::Set($Snapshot.Name, [string]$Snapshot.Value)) {
            Fail-E2E 'Unable to restore a process environment variable.'
        }
    }
    elseif (-not [GengchouNativeEnv]::Remove($Snapshot.Name)) {
        Fail-E2E 'Unable to remove a process environment variable.'
    }
}

function Set-ProcessEnvValue {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][object]$Value
    )

    if ($null -eq $Value) {
        if (-not [GengchouNativeEnv]::Remove($Name)) {
            Fail-E2E 'Unable to remove a process environment variable.'
        }
    }
    elseif (-not [GengchouNativeEnv]::Set($Name, [string]$Value)) {
        Fail-E2E 'Unable to set a process environment variable.'
    }
}

function Test-ByteArrayEqual {
    param(
        [byte[]]$Left,
        [byte[]]$Right
    )

    if ($null -eq $Left -or $null -eq $Right) {
        return $false
    }
    if ($Left.Length -ne $Right.Length) {
        return $false
    }
    for ($index = 0; $index -lt $Left.Length; $index++) {
        if ($Left[$index] -ne $Right[$index]) {
            return $false
        }
    }
    return $true
}

function Get-ProbeFailureSummary {
    param(
        [int]$ExitCode,
        [string]$LocalAppData
    )

    $logState = 'absent'
    if (-not [string]::IsNullOrWhiteSpace($LocalAppData)) {
        $logPath = Join-Path $LocalAppData 'Gengchou\diagnose.log'
        if (Test-Path -LiteralPath $logPath -PathType Leaf) {
            $logState = 'present'
        }
    }
    return ("exit code: {0}; diagnose.log: {1}" -f $ExitCode, $logState)
}

function Invoke-ReadyProbe {
    param(
        [hashtable]$Environment,
        [string]$ProbeBinary
    )

    $snapshots = @()
    foreach ($name in @($Environment.Keys)) {
        $snapshots += Get-ProcessEnvSnapshot -Name $name
    }

    $process = $null
    try {
        foreach ($name in @($Environment.Keys)) {
            Set-ProcessEnvValue -Name $name -Value $Environment[$name]
        }

        $process = Start-Process -FilePath $ProbeBinary `
            -ArgumentList '--confirm-update-ready-test' `
            -WorkingDirectory $testRoot `
            -WindowStyle Hidden `
            -PassThru
        if (-not $process.WaitForExit($script:ParsedTimeoutSeconds * 1000)) {
            try {
                $process.Kill()
            }
            catch {
            }
            if (-not $process.WaitForExit(5000)) {
                Fail-E2E 'Update readiness probe timed out and did not exit after termination.'
            }
            Fail-E2E 'Update readiness probe timed out.'
        }
        return $process.ExitCode
    }
    finally {
        foreach ($snapshot in $snapshots) {
            Restore-ProcessEnvSnapshot -Snapshot $snapshot
        }
    }
}

try {
    $script:Stage = 'initialize'
    Initialize-NativeProcessEnv

    $script:Stage = 'validate-parameters'
    $parsedTimeoutSeconds = 0
    if (-not [int]::TryParse(
        $TimeoutSeconds,
        [Globalization.NumberStyles]::Integer,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$parsedTimeoutSeconds
    )) {
        Fail-E2E 'TimeoutSeconds must be an integer.'
    }
    if ($parsedTimeoutSeconds -lt 5 -or $parsedTimeoutSeconds -gt 30) {
        Fail-E2E 'TimeoutSeconds must be between 5 and 30.'
    }
    $script:ParsedTimeoutSeconds = $parsedTimeoutSeconds

    $script:Stage = 'resolve-paths'
    $script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $repoRoot = $script:RepoRoot
    if ([string]::IsNullOrWhiteSpace($BinaryPath)) {
        $BinaryPath = Join-Path $repoRoot 'target\debug\gengchou.exe'
    }
    $BinaryPath = [IO.Path]::GetFullPath($BinaryPath)
    $script:BinaryPathForRedaction = $BinaryPath
    if (-not (Test-Path -LiteralPath $BinaryPath -PathType Leaf)) {
        Fail-E2E 'Debug binary was not found.'
    }

    $e2eRoot = Join-Path $repoRoot 'target\update-ready-inbound-e2e'
    $script:E2ERoot = $e2eRoot
    $testRoot = Join-Path $e2eRoot ([Guid]::NewGuid().ToString('N'))
    $script:TestRoot = $testRoot
    $readyDir = Join-Path $testRoot 'ready'
    $marker = Join-Path $readyDir 'update-ready-e2e.marker'

    $script:Stage = 'prepare-test-root'
    New-Item -ItemType Directory -Path $readyDir -Force | Out-Null

    $script:Stage = 'inbound-ready-probe'
    $environment = @{
        'APPDATA' = (Join-Path $testRoot 'Roaming')
        'LOCALAPPDATA' = (Join-Path $testRoot 'Local')
        'GENGCHOU_UPDATE_TEST_READY_DIR' = $readyDir
        'GENGCHOU_UPDATE_READY_FILE' = $marker
    }
    $exitCode = Invoke-ReadyProbe -Environment $environment -ProbeBinary $BinaryPath
    if ($exitCode -ne 0) {
        Fail-E2E (
            'Inbound readiness probe failed. ' +
            (Get-ProbeFailureSummary -ExitCode $exitCode -LocalAppData $environment['LOCALAPPDATA'])
        )
    }
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) {
        Fail-E2E 'Update readiness marker was not written.'
    }
    $actualBytes = [IO.File]::ReadAllBytes($marker)
    $expectedBytes = [Text.Encoding]::UTF8.GetBytes("Gengchou update ready`n")
    if (-not (Test-ByteArrayEqual -Left $actualBytes -Right $expectedBytes)) {
        Fail-E2E 'Update readiness marker content was not preserved exactly.'
    }

    # A confirmed backup is deferred cleanup, not an active transaction. A
    # scanner/indexer lock must not make the otherwise healthy app fail its
    # readiness milestone.
    $script:Stage = 'locked-backup-normal-start'
    $normalProbe = Join-Path $testRoot 'normal-start-probe.exe'
    $normalBackup = "$normalProbe.old"
    Copy-Item -LiteralPath $BinaryPath -Destination $normalProbe
    [IO.File]::WriteAllText($normalBackup, 'previous version', [Text.Encoding]::UTF8)
    $lock = [IO.File]::Open(
        $normalBackup,
        [IO.FileMode]::Open,
        [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::None
    )
    try {
        $normalEnvironment = @{
            'APPDATA' = (Join-Path $testRoot 'NormalRoaming')
            'LOCALAPPDATA' = (Join-Path $testRoot 'NormalLocal')
            'GENGCHOU_UPDATE_TEST_READY_DIR' = $readyDir
            'GENGCHOU_UPDATE_READY_FILE' = $null
        }
        $normalExitCode = Invoke-ReadyProbe `
            -Environment $normalEnvironment `
            -ProbeBinary $normalProbe
        if ($normalExitCode -ne 0) {
            Fail-E2E (
                'Normal readiness probe with locked backup failed. ' +
                (Get-ProbeFailureSummary -ExitCode $normalExitCode -LocalAppData $normalEnvironment['LOCALAPPDATA'])
            )
        }
        if (-not (Test-Path -LiteralPath $normalBackup -PathType Leaf)) {
            Fail-E2E 'The locked confirmed backup was unexpectedly removed.'
        }
    }
    finally {
        if ($null -ne $lock) {
            $lock.Dispose()
            $lock = $null
        }
    }

    $script:Stage = 'unlocked-backup-cleanup'
    $cleanupExitCode = Invoke-ReadyProbe `
        -Environment $normalEnvironment `
        -ProbeBinary $normalProbe
    if ($cleanupExitCode -ne 0) {
        Fail-E2E (
            'Normal readiness cleanup probe failed. ' +
            (Get-ProbeFailureSummary -ExitCode $cleanupExitCode -LocalAppData $normalEnvironment['LOCALAPPDATA'])
        )
    }
    if (Test-Path -LiteralPath $normalBackup) {
        Fail-E2E 'The confirmed backup was not removed after its lock was released.'
    }

    Write-Output 'Updater inbound E2E passed: active readiness and locked confirmed-backup cleanup are correct.'
}
catch {
    $script:Failed = $true
    $detail = [string]$_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($detail)) {
        $detail = [string]$_
    }
    [Console]::Error.WriteLine(
        (ConvertTo-RedactedText (
            "Updater inbound E2E failed at stage '{0}': {1}" -f $script:Stage, $detail
        ))
    )
}
finally {
    try {
        if ($null -ne $lock) {
            $lock.Dispose()
            $lock = $null
        }
        if (-not [string]::IsNullOrWhiteSpace($testRoot) -and -not [string]::IsNullOrWhiteSpace($e2eRoot)) {
            $resolvedRoot = [IO.Path]::GetFullPath($testRoot)
            $allowedPrefix = [IO.Path]::GetFullPath($e2eRoot).TrimEnd('\') + '\'
            if (-not $resolvedRoot.StartsWith($allowedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                Fail-E2E 'Refusing cleanup outside the updater inbound E2E root.'
            }
            if (Test-Path -LiteralPath $resolvedRoot) {
                Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
            }
        }
    }
    catch {
        $script:Failed = $true
        $detail = [string]$_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($detail)) {
            $detail = [string]$_
        }
        [Console]::Error.WriteLine(
            (ConvertTo-RedactedText (
                "Updater inbound E2E failed at stage 'cleanup': {0}" -f $detail
            ))
        )
    }
}

if ($script:Failed) {
    exit 1
}
exit 0
