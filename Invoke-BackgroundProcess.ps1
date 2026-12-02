#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position=0)][string]$FilePath,
    [AllowEmptyCollection()][AllowEmptyString()][string[]]$ArgumentList = @(),
    [string]$WorkingDirectory,
    [ValidateRange(1,86400)][int]$TimeoutSeconds = 120,
    [string]$OutputRoot,
    [switch]$KeepArtifacts
)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Windows is required for private desktop isolation.' }
. "$PSScriptRoot/src/workspace.ps1"

if (Test-Path -LiteralPath $FilePath -PathType Leaf) { $exe = (Get-Item -LiteralPath $FilePath).FullName }
else { $exe = (Get-Command $FilePath -CommandType Application | Select-Object -First 1).Source }
if ([IO.Path]::GetExtension($exe) -ine '.exe') { throw 'Pass a native .exe. For a script, pass its interpreter and supply the script in -ArgumentList.' }
if ($WorkingDirectory) {
    $cwd = Get-Item -LiteralPath $WorkingDirectory
    if ($cwd -isnot [IO.DirectoryInfo]) { throw "Invalid working directory: $WorkingDirectory" }
}
$output = Resolve-PlaytestOutputRoot $OutputRoot
$run = New-PlaytestRun $output $exe ([IO.Path]::GetFileName($exe))
$report = [ordered]@{ Status='launch failed'; ExitCode=1; Process=$null; Error=$null; RunDirectory=$null }
try {
    $childEnvironment = New-PlaytestEnvironment $run
    Import-PlaytestLauncher $childEnvironment.TEMP
    if (!$WorkingDirectory) { $cwd = [IO.Directory]::CreateDirectory("$run/work") }
    $receipt = [BackgroundPlaytestProcess]::Run($exe, $ArgumentList, $cwd.FullName, $TimeoutSeconds,
        "$run/stdout.log", "$run/stderr.log", $childEnvironment)
    $report.Process = $receipt
    $report.ExitCode = $receipt.ExitCode
    $report.Status = if ($receipt.TimedOut) { 'timed out' } elseif ($receipt.ExitCode -eq 0) { 'passed' } else { 'failed' }
    if ($receipt.TimedOut) { $report.Error = "Exceeded $TimeoutSeconds seconds." }
    if ($receipt.ExitCode -ne 0) {
        foreach ($stream in 'stderr','stdout') {
            $report["$($stream)Tail"] = @(Get-Content -LiteralPath "$run/$stream.log" -Encoding UTF8 -Tail 12)
        }
    }
} catch {
    $report.Error = $_.Exception.GetBaseException().Message
} finally {
    if ($KeepArtifacts) {
        $report.RunDirectory = $run
        [IO.File]::WriteAllText("$run/summary.json", ($report | ConvertTo-Json -Depth 6))
    } else { Remove-PlaytestDirectory $output ([IO.Path]::GetFileName($run)) }
}
[pscustomobject]$report
exit $report.ExitCode
