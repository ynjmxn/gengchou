[CmdletBinding()]
param(
    [string]$HelperPath = '',
    [string]$Scenario = 'Success',
    [string]$TimeoutSeconds = '45'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:RepoRoot = $null
$script:ScriptPath = $MyInvocation.MyCommand.Path
$script:Stage = 'initialize'
$script:Failed = $false
$script:HelperPathForRedaction = $HelperPath
$script:TestRoot = $null
$script:ParsedTimeoutSeconds = 45
$repoRoot = $null
$e2eRoot = $null
$testRoot = $null
$readyDir = $null
$diagnoseLog = $null
$target = $null
$source = $null
$parentMarker = $null
$vnextPidFile = $null
$readyPathFile = $null
$enteredMarker = $null
$backup = $null
$parentProcess = $null
$helperProcess = $null
$vnextProcess = $null
$restartedParentProcess = $null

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
        @{ Path = $script:HelperPathForRedaction; Token = '<helper>' },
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

function ConvertTo-NativeArgument {
    param([Parameter(Mandatory)][string]$Value)

    if ($Value.Contains('"')) {
        Fail-E2E 'Test paths containing a double quote are not supported.'
    }
    if ($Value -match '\s') {
        return '"' + $Value + '"'
    }
    return $Value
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

function Start-HiddenProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [hashtable]$Environment = @{},
        [Parameter(Mandatory)][string]$WorkingDirectory
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true

    if ($startInfo.PSObject.Properties.Name -contains 'ArgumentList') {
        foreach ($argument in $ArgumentList) {
            $startInfo.ArgumentList.Add($argument)
        }
    }
    else {
        $startInfo.Arguments = (
            $ArgumentList |
                ForEach-Object { ConvertTo-NativeArgument -Value $_ }
        ) -join ' '
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo

    # Windows PowerShell 5.1 can fail while materializing ProcessStartInfo's
    # environment dictionary when the host process contains case-variant keys
    # such as PATH and Path. Set only the fixture overrides around Start(), so
    # the child inherits them without enumerating or rewriting the full block.
    $snapshots = @()
    foreach ($name in @($Environment.Keys)) {
        $snapshots += Get-ProcessEnvSnapshot -Name $name
    }
    try {
        foreach ($name in @($Environment.Keys)) {
            Set-ProcessEnvValue -Name $name -Value $Environment[$name]
        }
        if (-not $process.Start()) {
            Fail-E2E 'Unable to start a test process.'
        }
    }
    finally {
        foreach ($snapshot in $snapshots) {
            Restore-ProcessEnvSnapshot -Snapshot $snapshot
        }
    }
    return $process
}

function Wait-ForNonEmptyFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Description,
        [int]$TimeoutSeconds = 10
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            try {
                $content = Get-Content -LiteralPath $Path -Raw -Encoding utf8
                if (-not [string]::IsNullOrWhiteSpace($content)) {
                    return $content.Trim()
                }
            }
            catch {
                # The fixture may still have the file open; retry until timeout.
            }
        }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $deadline)

    Fail-E2E "Timed out waiting for $Description."
}

function Get-ProcessImagePath {
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process)

    try {
        $Process.Refresh()
        $path = $Process.Path
        if ([string]::IsNullOrWhiteSpace($path)) {
            return $null
        }
        return [IO.Path]::GetFullPath($path)
    }
    catch {
        return $null
    }
}

function Test-ProcessMatchesExecutable {
    param(
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$ExecutablePath
    )

    try {
        if ($Process.HasExited) {
            return $false
        }
    }
    catch {
        return $false
    }

    $actual = Get-ProcessImagePath -Process $Process
    if ($null -eq $actual) {
        return $false
    }
    $expected = [IO.Path]::GetFullPath($ExecutablePath)
    return [StringComparer]::OrdinalIgnoreCase.Equals($actual, $expected)
}

function Get-VerifiedLiveProcess {
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][string]$ExecutablePath,
        [Parameter(Mandatory)][string]$Description
    )

    $candidate = $null
    try {
        $candidate = Get-Process -Id $ProcessId -ErrorAction Stop
    }
    catch {
        Fail-E2E "$Description process was not found."
    }
    if (-not (Test-ProcessMatchesExecutable -Process $candidate -ExecutablePath $ExecutablePath)) {
        Fail-E2E "$Description process identity could not be verified."
    }
    return $candidate
}

function Stop-TestProcess {
    param(
        [AllowNull()][System.Diagnostics.Process]$Process,
        [string]$ExpectedPath = ''
    )

    if ($null -eq $Process) {
        return
    }
    try {
        if ($Process.HasExited) {
            return
        }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedPath)) {
            if (-not (Test-ProcessMatchesExecutable -Process $Process -ExecutablePath $ExpectedPath)) {
                return
            }
        }
        $Process.Kill()
        [void]$Process.WaitForExit(5000)
    }
    catch {
        # Cleanup is best-effort and must not print process identifiers or paths.
    }
}

function Stop-ProcessesAtExecutable {
    param([Parameter(Mandatory)][string]$ExecutablePath)

    $expected = [IO.Path]::GetFullPath($ExecutablePath)
    foreach ($candidate in @(Get-Process -ErrorAction SilentlyContinue)) {
        try {
            if (-not (Test-ProcessMatchesExecutable -Process $candidate -ExecutablePath $expected)) {
                continue
            }
            if (-not (Test-ProcessMatchesExecutable -Process $candidate -ExecutablePath $expected)) {
                continue
            }
            $candidate.Kill()
            [void]$candidate.WaitForExit(5000)
        }
        catch {
            # Protected or concurrently exiting processes do not belong to the
            # unique fixture path, so they can be ignored.
        }
    }
}

function Remove-TestDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$AllowedParent
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }

    $resolvedPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $resolvedParent = [IO.Path]::GetFullPath($AllowedParent).TrimEnd('\')
    if (
        -not [StringComparer]::OrdinalIgnoreCase.Equals(
            [IO.Path]::GetDirectoryName($resolvedPath),
            $resolvedParent
        )
    ) {
        Fail-E2E 'Refusing to clean a path outside the updater E2E root.'
    }

    for ($attempt = 1; $attempt -le 10; $attempt++) {
        try {
            Remove-Item -LiteralPath $resolvedPath -Recurse -Force
            return
        }
        catch {
            if ($attempt -eq 10) {
                Fail-E2E 'Unable to remove the updater E2E test directory.'
            }
            Start-Sleep -Milliseconds 200
        }
    }
}

function Invoke-RustcFixture {
    param(
        [Parameter(Mandatory)][string]$RustcPath,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][string]$FixtureName
    )

    $previousErrorAction = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $RustcPath $SourcePath --edition=2021 -C debuginfo=0 -o $OutputPath 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorAction
    }
    if ($exitCode -ne 0) {
        $lines = @()
        foreach ($item in @($output)) {
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $text = $item.ToString()
                if (
                    [string]::IsNullOrWhiteSpace($text) -or
                    $text -eq 'System.Management.Automation.RemoteException'
                ) {
                    $text = [string]$item.Exception.Message
                }
            }
            else {
                $text = [string]$item
            }
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                $lines += $text
            }
        }
        $summary = (($lines | Select-Object -First 8) -join ' ')
        if ([string]::IsNullOrWhiteSpace($summary)) {
            Fail-E2E ("rustc failed to build {0} (exit {1})." -f $FixtureName, $exitCode)
        }
        Fail-E2E ("rustc failed to build {0} (exit {1}): {2}" -f $FixtureName, $exitCode, $summary)
    }
}

function Get-TransactionLeftovers {
    param(
        [Parameter(Mandatory)][string]$Root,
        [string]$AllowedBackupPath = ''
    )

    $allowedBackup = $null
    if (-not [string]::IsNullOrWhiteSpace($AllowedBackupPath)) {
        $allowedBackup = [IO.Path]::GetFullPath($AllowedBackupPath)
    }

    return @(
        Get-ChildItem -LiteralPath $Root -File -Recurse |
            Where-Object {
                $isLeftover = (
                    $_.Name -like '*.old' -or
                    $_.Name -like '*.new' -or
                    $_.Name -like '*.restore' -or
                    $_.Name -like '*.failed-*' -or
                    $_.Name -like '*.tmp'
                )
                if (-not $isLeftover) {
                    return $false
                }
                if ($null -ne $allowedBackup) {
                    $fullName = [IO.Path]::GetFullPath($_.FullName)
                    if ([StringComparer]::OrdinalIgnoreCase.Equals($fullName, $allowedBackup)) {
                        return $false
                    }
                }
                return $true
            }
    )
}

try {
    $script:Stage = 'initialize'
    Initialize-NativeProcessEnv

    $script:Stage = 'validate-parameters'
    if ($env:OS -ne 'Windows_NT') {
        Fail-E2E 'The updater helper E2E test requires Windows.'
    }
    if ($Scenario -ne 'Success' -and $Scenario -ne 'ChildExit') {
        Fail-E2E 'Scenario must be Success or ChildExit.'
    }
    $parsedTimeoutSeconds = 0
    if (-not [int]::TryParse(
        $TimeoutSeconds,
        [Globalization.NumberStyles]::Integer,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$parsedTimeoutSeconds
    )) {
        Fail-E2E 'TimeoutSeconds must be an integer.'
    }
    if ($parsedTimeoutSeconds -lt 10 -or $parsedTimeoutSeconds -gt 120) {
        Fail-E2E 'TimeoutSeconds must be between 10 and 120.'
    }
    $script:ParsedTimeoutSeconds = $parsedTimeoutSeconds

    $script:Stage = 'resolve-paths'
    $script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $repoRoot = $script:RepoRoot
    if ([string]::IsNullOrWhiteSpace($HelperPath)) {
        $HelperPath = Join-Path $repoRoot 'target\debug\gengchou.exe'
    }
    $HelperPath = [IO.Path]::GetFullPath($HelperPath)
    $script:HelperPathForRedaction = $HelperPath
    if (-not (Test-Path -LiteralPath $HelperPath -PathType Leaf)) {
        Fail-E2E 'Updater helper binary was not found.'
    }

    $rustc = Get-Command rustc -ErrorAction Stop
    $fixtureDir = Join-Path $PSScriptRoot 'fixtures'
    $e2eRoot = Join-Path $repoRoot 'target\updater-e2e'
    $testRoot = Join-Path $e2eRoot ([guid]::NewGuid().ToString('N'))
    $script:TestRoot = $testRoot
    $readyDir = Join-Path $testRoot 'ready'
    $diagnoseLog = Join-Path $testRoot 'Gengchou\diagnose.log'
    $target = Join-Path $testRoot 'app-under-test.exe'
    $source = Join-Path $testRoot 'vnext-source.exe'
    $parentMarker = [IO.Path]::ChangeExtension($target, 'parent-ready')
    $vnextPidFile = Join-Path $testRoot 'vnext.pid'
    $readyPathFile = Join-Path $testRoot 'vnext-ready-path.txt'
    $enteredMarker = Join-Path $testRoot 'vnext-entered.marker'
    $backup = "$target.old"

    $script:Stage = 'prepare-test-root'
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $readyDir -Force | Out-Null

    $script:Stage = 'compile-fixtures'
    Invoke-RustcFixture -RustcPath $rustc.Source -SourcePath (Join-Path $fixtureDir 'updater_parent.rs') -OutputPath $target -FixtureName 'updater_parent.rs'

    $vnextFixture = if ($Scenario -eq 'Success') {
        'updater_vnext.rs'
    }
    else {
        'updater_vnext_fail.rs'
    }
    Invoke-RustcFixture -RustcPath $rustc.Source -SourcePath (Join-Path $fixtureDir $vnextFixture) -OutputPath $source -FixtureName $vnextFixture

    $oldHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
    $expectedHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    if ($oldHash -eq $expectedHash) {
        Fail-E2E 'Old and vNext fixtures unexpectedly have the same SHA-256 hash.'
    }

    $script:Stage = 'start-parent-fixture'
    $parentProcess = Start-HiddenProcess -FilePath $target -WorkingDirectory $testRoot
    $reportedParentPid = Wait-ForNonEmptyFile -Path $parentMarker -Description 'the old parent fixture'
    if ([int]$reportedParentPid -ne $parentProcess.Id) {
        Fail-E2E 'Parent fixture reported a PID that did not match the started process.'
    }

    $script:Stage = 'run-helper'
    $helperEnvironment = @{
        'LOCALAPPDATA' = $testRoot
        'GENGCHOU_UPDATE_TEST_READY_DIR' = $readyDir
        'GENGCHOU_UPDATE_TEST_NO_UI' = '1'
    }
    $helperArguments = @(
        '--apply-update',
        $target,
        $source,
        $parentProcess.Id.ToString(),
        $expectedHash.ToLowerInvariant()
    )
    $helperProcess = Start-HiddenProcess -FilePath $HelperPath -ArgumentList $helperArguments -Environment $helperEnvironment -WorkingDirectory $testRoot

    # Give the helper time to open the parent process before ending it.
    Start-Sleep -Milliseconds 750
    if ($helperProcess.HasExited) {
        Fail-E2E ("Updater helper exited before the parent was released (code {0})." -f $helperProcess.ExitCode)
    }

    if ($Scenario -eq 'ChildExit') {
        Remove-Item -LiteralPath $parentMarker -Force
    }
    # The parent can cross into the exited state between HasExited and Kill().
    # Treat that as a successful release; only fail when it is still alive
    # after Kill itself failed.
    if (-not $parentProcess.HasExited) {
        try {
            $parentProcess.Kill()
        }
        catch {
            $parentProcess.Refresh()
            if (-not $parentProcess.HasExited) {
                Fail-E2E 'Unable to release the old parent fixture.'
            }
        }
    }
    if (-not $parentProcess.HasExited -and -not $parentProcess.WaitForExit(5000)) {
        Fail-E2E 'The old parent fixture did not exit within five seconds.'
    }

    if (-not $helperProcess.WaitForExit($script:ParsedTimeoutSeconds * 1000)) {
        $helperProcess.Kill()
        [void]$helperProcess.WaitForExit(5000)
        Fail-E2E ("Updater helper exceeded the {0}-second test timeout." -f $script:ParsedTimeoutSeconds)
    }
    $expectedHelperExit = if ($Scenario -eq 'Success') { 0 } else { 1 }
    if ($helperProcess.ExitCode -ne $expectedHelperExit) {
        Fail-E2E ("Updater helper exited with {0}; scenario {1} expected {2}." -f $helperProcess.ExitCode, $Scenario, $expectedHelperExit)
    }

    if (-not (Test-Path -LiteralPath $diagnoseLog -PathType Leaf)) {
        Fail-E2E 'Updater helper did not keep its diagnostic log inside the test directory.'
    }

    if ($Scenario -eq 'Success') {
        $script:Stage = 'verify-success-handoff'
        $vnextPidText = Wait-ForNonEmptyFile -Path $vnextPidFile -Description 'the vNext PID sidecar'
        $vnextPid = [int]::Parse($vnextPidText)
        $vnextCandidate = Get-VerifiedLiveProcess -ProcessId $vnextPid -ExecutablePath $target -Description 'The relaunched vNext'
        $vnextProcess = $vnextCandidate

        $actualHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($actualHash -ne $expectedHash) {
            Fail-E2E 'Target SHA-256 did not match the vNext fixture hash.'
        }
        if (Test-Path -LiteralPath $source) {
            Fail-E2E 'Updater left the source executable behind.'
        }

        $transactionLeftovers = @(Get-TransactionLeftovers -Root $testRoot)
        if ($transactionLeftovers.Count -ne 0) {
            Fail-E2E ("Updater left {0} transaction files behind." -f $transactionLeftovers.Count)
        }

        $readyPath = Wait-ForNonEmptyFile -Path $readyPathFile -Description 'the recorded update-ready path'
        $normalizedReadyPath = [IO.Path]::GetFullPath($readyPath)
        $normalizedReadyRoot = [IO.Path]::GetFullPath($readyDir).TrimEnd('\') + '\'
        if (-not $normalizedReadyPath.StartsWith(
            $normalizedReadyRoot,
            [StringComparison]::OrdinalIgnoreCase
        )) {
            Fail-E2E 'Ready marker escaped the unique test directory.'
        }
        if (Test-Path -LiteralPath $normalizedReadyPath) {
            Fail-E2E 'Updater did not clean the consumed ready marker.'
        }

        Write-Output 'Updater E2E passed: old parent exited; new process is alive; target hash, ready hand-off, and transaction cleanup verified.'
    }
    else {
        $script:Stage = 'verify-child-exit-rollback'
        $enteredText = Wait-ForNonEmptyFile -Path $enteredMarker -Description 'the vNext entered marker'
        if ([string]::IsNullOrWhiteSpace($enteredText)) {
            Fail-E2E 'The vNext fail fixture did not record that it started.'
        }

        $restartedPidText = Wait-ForNonEmptyFile -Path $parentMarker -Description 'the restarted old parent fixture'
        $restartedPid = [int]::Parse($restartedPidText)
        if ($restartedPid -eq $parentProcess.Id) {
            Fail-E2E 'Rollback marker still reports the original parent PID.'
        }

        $restartedCandidate = Get-VerifiedLiveProcess -ProcessId $restartedPid -ExecutablePath $target -Description 'The restored old'
        $restartedParentProcess = $restartedCandidate

        $restoredHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        if ($restoredHash -ne $oldHash) {
            Fail-E2E 'Rollback target SHA-256 did not match the old fixture hash.'
        }
        if (-not (Test-Path -LiteralPath $backup -PathType Leaf)) {
            Fail-E2E 'Rollback did not retain the recovery copy.'
        }
        $backupHash = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash
        if ($backupHash -ne $oldHash) {
            Fail-E2E 'Recovery copy SHA-256 did not match the old fixture hash.'
        }

        $rollbackLeftovers = @(Get-TransactionLeftovers -Root $testRoot -AllowedBackupPath $backup)
        if ($rollbackLeftovers.Count -ne 0) {
            Fail-E2E ("Rollback left {0} unexpected transaction files." -f $rollbackLeftovers.Count)
        }

        $unexpectedReadyMarkers = @(
            Get-ChildItem -LiteralPath $readyDir -File `
                -Filter "update-ready-$($helperProcess.Id)-*.marker"
        )
        if ($unexpectedReadyMarkers.Count -ne 0) {
            Fail-E2E ("Failed child unexpectedly published {0} ready markers." -f $unexpectedReadyMarkers.Count)
        }

        Write-Output 'Updater ChildExit E2E passed: helper observed the started child, restored the old hash, relaunched the previous fixture, and retained the verified backup.'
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
            "Updater E2E failed at stage '{0}': {1}" -f $script:Stage, $detail
        ))
    )
}
finally {
    try {
        Stop-TestProcess -Process $helperProcess -ExpectedPath $HelperPath
        Stop-TestProcess -Process $parentProcess -ExpectedPath $target
        Stop-TestProcess -Process $vnextProcess -ExpectedPath $target
        Stop-TestProcess -Process $restartedParentProcess -ExpectedPath $target
        if (-not [string]::IsNullOrWhiteSpace($target)) {
            Stop-ProcessesAtExecutable -ExecutablePath $target
        }
        Start-Sleep -Milliseconds 100
        if (-not [string]::IsNullOrWhiteSpace($testRoot) -and -not [string]::IsNullOrWhiteSpace($e2eRoot)) {
            Remove-TestDirectory -Path $testRoot -AllowedParent $e2eRoot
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
                "Updater E2E failed at stage 'cleanup': {0}" -f $detail
            ))
        )
    }
}

if ($script:Failed) {
    exit 1
}
exit 0
