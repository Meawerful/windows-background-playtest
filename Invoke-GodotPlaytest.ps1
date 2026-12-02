#requires -Version 5.1
param(
    [string]$Project = '.', [string]$Script, [string]$Scene, [switch]$Render,
    [ValidatePattern('^[1-9]\d*x[1-9]\d*$')][string]$Resolution,
    [ValidateRange(1,100000)][int]$Frames = 30,
    [string]$Expect, [string[]]$GameArgs,
    [ValidateRange(1,3600)][int]$TimeoutSeconds = 120,
    [string]$GodotPath = $env:GODOT_PATH, [string]$OutputRoot, [string[]]$Exclude = @(), [switch]$KeepArtifacts
)
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Windows is required for private desktop isolation.' }
. "$PSScriptRoot/src/workspace.ps1"
if ($Script -and $Scene) { throw 'Choose a test script or a scene.' }
if ($Script -and $PSBoundParameters.ContainsKey('Frames')) { throw '-Frames controls the startup probe. A test script controls its own completion.' }
if ($Expect) { $null = [regex]::new($Expect) }
$root = (Get-Item -LiteralPath $Project).FullName.TrimEnd('\')
if (![IO.File]::Exists("$root/project.godot")) { throw "Missing project.godot in $root" }
if ([IO.File]::ReadAllText("$root/project.godot") -match '(?m)^\s*config_version\s*=\s*[1-4]\s*$') { throw 'This runner uses the Godot 4 CLI. Use the project-specific Godot 3 runner.' }
if (!$GodotPath) {
    $cmd = Get-Command godot, godot4 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$cmd) { throw 'Supply -GodotPath, set GODOT_PATH, or put godot.exe or godot4.exe on PATH.' }
    $GodotPath = $cmd.Source
}
$engine = (Get-Item -LiteralPath $GodotPath).FullName
$utf8 = New-Object Text.UTF8Encoding($false)
$hash = [Security.Cryptography.SHA256]::Create()
function Digest($value) {
    [BitConverter]::ToString($hash.ComputeHash($utf8.GetBytes($value))).Replace('-','').ToLowerInvariant()
}
function File-Digest($file) {
    $stream = [IO.File]::OpenRead($file)
    try { [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','') } finally { $stream.Dispose() }
}
function Use-Resource($value) {
    $rel = $value -replace '^res://',''
    $full = [IO.Path]::GetFullPath((Join-Path $root $rel))
    if (!$full.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase) -or ![IO.File]::Exists($full)) { throw "Unknown project resource: $value" }
    'res://' + $full.Substring($root.Length+1).Replace('\','/')
}
if ($Script) { $Script = Use-Resource $Script }
if ($Scene) { $Scene = Use-Resource $Scene }
$excludedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($entry in $Exclude) {
    $relative = $entry.Replace('/','\').TrimEnd('\') -replace '^(\.\\)+',''
    [void]$excludedPaths.Add($relative)
}
$output = Resolve-PlaytestOutputRoot $OutputRoot
if ($output.TrimEnd('\') -eq $root -or $output.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Choose an output root outside the source project.'
}
$scenario = if ($Script) { $Script } elseif ($Scene) { $Scene } else { 'main scene' }
$run = New-PlaytestRun $output $root $scenario
$id = [IO.Path]::GetFileName($run)
$work = Join-Path $run ('work/' + (Split-Path $root -Leaf))
$art = Join-Path $run 'artifacts'
$timer = [Diagnostics.Stopwatch]::StartNew()
$report = [ordered]@{ project=$root; scenario=$scenario
    render=[bool]$Render; engine=$engine; status='incomplete'; imported=$false; artifacts=$art; evidence=@() }

# Return relative files without following junctions into another project.
function Get-Inputs($base, [switch]$Source) {
    $stack = New-Object 'Collections.Generic.Stack[string]'
    $stack.Push($base)
    while ($stack.Count) {
        $dir = $stack.Pop()
        foreach ($path in [IO.Directory]::GetFileSystemEntries($dir)) {
            $rel = $path.Substring($base.Length+1)
            $name = [IO.Path]::GetFileName($rel)
            if ($name -in @('.git','.godot','.hg','.svn','__pycache__','.env') -or $name -like '*.dpapi') { continue }
            if ($Source -and $excludedPaths.Contains($rel)) { continue }
            $flags = [IO.File]::GetAttributes($path)
            if ($flags -band [IO.FileAttributes]::ReparsePoint) { throw "Linked input needs a project adapter or -Exclude '$rel'." }
            if ($flags -band [IO.FileAttributes]::Directory) {
                if (!$Source -or ![IO.File]::Exists("$path/project.godot")) { $stack.Push($path) }
            } else { $rel }
        }
    }
}
function Copy-FileTo($src,$dest) {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest)) | Out-Null
    [IO.File]::Copy($src,$dest,$true)
    [IO.File]::SetAttributes($dest,[IO.FileAttributes]::Normal)
}
function Set-PrivateConfig($base,$userDir) {
    foreach ($name in @('project.godot','override.cfg')) {
        $path = Join-Path $base $name
        if (![IO.File]::Exists($path)) { continue }
        $lines = [Collections.Generic.List[string]]::new()
        $section = ''
        foreach ($line in [IO.File]::ReadAllLines($path)) {
            if ($line -match '^\s*\[([^\]]+)\]') { $section = $Matches[1] }
            if ($section -eq 'application' -and $line -match '^\s*config/(use_custom_user_dir|custom_user_dir_name)(\.[^=]+)?\s*=') { continue }
            if ($section -eq 'application' -and $line -match '^\s*config/project_settings_override.*?=\s*"([^"]+)"' -and $Matches[1] -notin @('override.cfg','res://override.cfg')) {
                throw 'An external project settings override controls this project. Use its adapter to isolate user://.'
            }
            if ($section -eq 'audio' -and $line -match '^\s*driver/enable_input(\.[^=]+)?\s*=') { continue }
            $lines.Add($line)
        }
        $lines.AddRange([string[]]@('','[application]','config/use_custom_user_dir=true',('config/custom_user_dir_name="' + $userDir + '"'),'','[audio]','driver/enable_input=false'))
        [IO.File]::WriteAllLines($path,$lines,$utf8)
    }
}
function Run-Engine($stage,$cwd,[string[]]$options,$limit) {
    $log = Join-Path $run "$stage.log"
    try {
        $receipt = [BackgroundPlaytestProcess]::Run($engine, (@('--path',$cwd,'--log-file',$log,'--audio-driver','Dummy') + $options),
            $cwd, $limit, "$run/$stage.stdout.log", "$run/$stage.stderr.log", $childEnvironment)
    } catch {
        $failure = $_.Exception.Message
        if ([IO.File]::Exists($log)) {
            $details = Select-String -LiteralPath $log -Pattern '^\s*(SCRIPT ERROR|ERROR|FAILED):' | Select-Object -First 4 -ExpandProperty Line
            if ($details) { $failure += ' / ' + ($details -join ' / ') }
        }
        throw $failure
    }
    $report[$stage] = $receipt
    if ($receipt.TimedOut) { throw "$stage exceeded $limit seconds." }
    if (![IO.File]::Exists($log)) {
        $stderr = Get-Content -LiteralPath "$run/$stage.stderr.log" -Encoding UTF8 -Tail 5
        throw "$stage exit $($receipt.ExitCode) without a Godot log. $($stderr -join ' / ')"
    }
    $lines = [IO.File]::ReadAllLines($log)
    $report.engineVersion = $lines | Where-Object { $_ -match '^Godot Engine v' } | Select-Object -First 1
    $errorsFound = @($lines | Select-String '^\s*(SCRIPT ERROR|ERROR):' -Context 0,5 | Select-Object -First 8 | ForEach-Object { ($_.Line + ' ' + ($_.Context.PostContext -join ' ')).Trim() })
    $warnings = @($lines | Where-Object { $_ -match '^\s*WARNING:' } | Select-Object -First 8)
    if ($warnings) { $report["$($stage)Warnings"] = $warnings }
    if ($receipt.ExitCode -ne 0 -or $errorsFound.Count) {
        $diagnosis = if ($errorsFound.Count) { $errorsFound } else { $lines | Select-Object -Last 8 }
        throw "$stage exit $($receipt.ExitCode). $($diagnosis -join ' / ')"
    }
}

$copied = @{}
try {
    foreach ($dir in @($work,$art)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
    $childEnvironment = New-PlaytestEnvironment $run
    Import-PlaytestLauncher $childEnvironment.TEMP
    $files = [string[]]@(Get-Inputs $root -Source)
    [Array]::Sort($files,[StringComparer]::Ordinal)
    $inputs = [ordered]@{}
    foreach ($rel in $files) { $inputs[$rel] = File-Digest (Join-Path $root $rel) }
    $report.sourceHash = Digest (($inputs.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join [char]10)
    foreach ($rel in $files) {
        $dest = Join-Path $work $rel
        Copy-FileTo (Join-Path $root $rel) $dest
        if ((File-Digest $dest) -cne $inputs[$rel]) { throw "Input changed during snapshot: $rel" }
        $copied[$rel] = $true
    }
    Set-PrivateConfig $work 'import_user'
    Run-Engine 'import' $work @('--headless','--import') 300
    $report.imported = $true
    Set-PrivateConfig $work 'game_user'
    $options = if ($Render) { @('--windowed','--max-fps','60') } else { @('--headless') }
    $options = @($options)
    if ($Resolution) { $options += @('--resolution',$Resolution) }
    $probe = [string]::IsNullOrEmpty($Script)
    $childEnvironment.GODOT_PLAYTEST_SCENE = [string]$Scene
    $childEnvironment.GODOT_PLAYTEST_FRAMES = [string]$Frames
    $childEnvironment.GODOT_PLAYTEST_ARTIFACTS = $art
    $childEnvironment.GODOT_PLAYTEST_CAPTURE = if ($probe -and $Render) { Join-Path $art 'viewport.png' } else { '' }
    $options += @('--script', $(if ($probe) { Join-Path $PSScriptRoot 'src/scene_probe.gd' } else { $Script }))
    if ($GameArgs) { $options += '--'; $options += @($GameArgs | ForEach-Object { $_.Replace('{artifacts}',$art) }) }
    Run-Engine 'game' $work $options $TimeoutSeconds
    $log = [IO.File]::ReadAllText("$run/game.log")
    $report.completion = ($log.TrimEnd() -split "\r?\n")[-1]
    if ($probe) {
        $m = [regex]::Match($log,'(?m)^GODOT_PLAYTEST_READY (.+)$')
        if (!$m.Success) { throw 'Startup ended before the scene probe completed.' }
        $report.probe = ConvertFrom-Json $m.Groups[1].Value
        if ($Scene -and $report.probe.scene -ne $Scene) { throw "Expected scene $Scene, observed $($report.probe.scene)." }
        $actualUser = [IO.Path]::GetFullPath($report.probe.user_dir).TrimEnd('\')
        if ($actualUser -ne [IO.Path]::GetFullPath((Join-Path $run 'profile/game_user'))) { throw "Unexpected user directory: $actualUser" }
        if ($Render -and (![IO.File]::Exists("$art/viewport.png") -or !$report.probe.width)) { throw 'Missing viewport evidence.' }
    }
    if ($Expect) {
        $match = [regex]::Match($log,$Expect)
        if (!$match.Success) { throw "Completion assertion not found: $Expect" }
        $report.matched = $match.Value
    }
    $report.status = if ($Expect) { 'assertion matched' } elseif ($probe) { 'startup verified' } else { 'script exited cleanly' }
} catch { $report.error = $_.Exception.Message }
finally {
    try {
        if ($KeepArtifacts) {
            Remove-PlaytestDirectory $work '.godot'
            foreach ($rel in @(Get-Inputs $work)) {
                $dest = Join-Path $work $rel
                if ($rel -in @('project.godot','override.cfg') -or ($copied[$rel] -and (File-Digest $dest) -ceq $inputs[$rel])) { [IO.File]::Delete($dest) }
            }
            foreach ($e in @($art,(Join-Path $run 'work'))) {
                $report.evidence += @(Get-Inputs $e | ForEach-Object { (Join-Path $e $_).Substring($run.Length+1) })
            }
            foreach ($child in @('profile','local-profile','temp')) { Remove-PlaytestDirectory $run $child }
        }
    } catch { $report.cleanupError=$_.Exception.Message; $report.status='incomplete' }
    $hash.Dispose()
    $report.seconds = [math]::Round($timer.Elapsed.TotalSeconds,2)
    if ($KeepArtifacts) {
        $report.replay = [ordered]@{ Project=$root; GodotPath=$engine }
        foreach ($param in @('Script','Scene','Render','Resolution','Frames','Expect','GameArgs','TimeoutSeconds','OutputRoot','Exclude','KeepArtifacts')) {
            if ($PSBoundParameters.ContainsKey($param)) {
                $report.replay[$param] = $PSBoundParameters[$param]
                if ($param -in @('Render','KeepArtifacts')) { $report.replay[$param] = [bool]$PSBoundParameters[$param] }
            }
        }
        $cmdLine = "& '" + $PSCommandPath.Replace("'","''") + "'"
        foreach ($p in $report.replay.GetEnumerator()) {
            if ($p.Key -in @('Render','KeepArtifacts')) { if ($p.Value) { $cmdLine += ' -' + $p.Key }; continue }
            $values = @($p.Value | ForEach-Object { "'" + ([string]$_).Replace("'","''") + "'" })
            if ($values.Count) { $cmdLine += " -$($p.Key) " + ($values -join ',') }
        }
        $report.replayCommand = $cmdLine
        [IO.File]::WriteAllText("$run/summary.json",($report | ConvertTo-Json -Depth 7),$utf8)
        $label = @{'incomplete'='未完成'; 'startup verified'='场景已启动'; 'script exited cleanly'='脚本正常退出'; 'assertion matched'='完成断言已匹配'}[$report.status]
        $note = @("# Godot 后台跑测", '', "$($report.scenario) · $label · $($report.seconds) 秒", '')
        if ($report.probe) { $note += "实际场景 $($report.probe.scene)" }
        if ($report.matched) { $note += "日志回执 $($report.matched)" }
        if ($report.error) { $note += $report.error }
        if ($report.cleanupError) { $note += $report.cleanupError }
        foreach ($stage in @('import','game')) {
            if ($report["$($stage)Warnings"]) { $note += $report["$($stage)Warnings"] }
            if ([IO.File]::Exists("$run/$stage.log")) { $note += "[$stage.log]($stage.log)" }
        }
        foreach ($file in $report.evidence) { $note += "[$([IO.Path]::GetFileName($file))](<$($file.Replace('\','/'))>)" }
        $note += @('', '## 复跑', '', '~~~powershell', $cmdLine, '~~~', '', '[完整记录](summary.json)')
        [IO.File]::WriteAllLines("$run/summary.md",[string[]]$note,$utf8)
    } else {
        Remove-PlaytestDirectory $output $id
    }
}
if ($KeepArtifacts) { Write-Output "$($report.status) | $($report.seconds)s | $run/summary.md" }
else { Write-Output "$($report.status) | $($report.seconds)s | $($report.completion)" }
if ($report.status -eq 'incomplete') { throw "$($report.error) $($report.cleanupError)" }
exit 0
