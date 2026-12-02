#requires -Version 5.1
param([string]$OutputRoot, [string]$GodotPath, [switch]$KeepArtifacts)
$ErrorActionPreference = 'Stop'
$base = Split-Path -Parent $PSScriptRoot
. "$base/src/workspace.ps1"
function Check([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}
function Read-JsonFile([string]$Path) { [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
function Get-GodotReport([string]$Parent) {
    $dirs = @(Get-ChildItem -LiteralPath $Parent -Directory)
    Check ($dirs.Count -eq 1) "Expected one Godot run in $Parent"
    return Read-JsonFile (Join-Path $dirs[0].FullName 'summary.json')
}
$output = Resolve-PlaytestOutputRoot $OutputRoot
$run = New-PlaytestRun $output $base 'Portable runner regression'
try {
    $tool = Join-Path $base 'Invoke-BackgroundProcess.ps1'
    $powershell = (Get-Command powershell.exe -CommandType Application | Select-Object -First 1).Source
    $probe = Join-Path $PSScriptRoot 'process_probe.ps1'
    $options = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$probe)
    $sample = 'two words "quoted" & tail\'
    $r = & $tool -FilePath $powershell -ArgumentList ($options + @('-Text',$sample,'-Blank','')) -OutputRoot "$run/process logs" -KeepArtifacts
    Check ($LASTEXITCODE -eq 0 -and $r.ExitCode -eq 0 -and $r.Process.CursorWriteDenied) "Process check failed (exit $($r.ExitCode)): $($r.Error) $($r.stderrTail -join ' / ')"
    $parent = Read-JsonFile "$($r.RunDirectory)/artifacts/parent.json"
    $leaf = Read-JsonFile "$($r.RunDirectory)/artifacts/leaf.json"
    foreach ($item in $parent,$leaf) {
        Check ($item.station -ne 'WinSta0' -and $item.station -eq $r.Process.Station -and $item.desktop -eq $r.Process.Desktop) 'Wrong worker desktop'
        Check (!(0x10 -band $item.access) -and $item.privateWriteError -eq 5 -and $item.interactiveWriteError -in 2,5) 'Worker has cursor write access'
        Check ($item.temp -eq (Join-Path $r.RunDirectory 'temp') -and $item.roaming -eq (Join-Path $r.RunDirectory 'profile') -and
            $item.local -eq (Join-Path $r.RunDirectory 'local-profile')) 'Worker environment escaped the run directory'
    }
    Check ($parent.pid -eq $r.Process.Pid -and $leaf.pid -ne $parent.pid) 'Expected two distinct test processes'
    Check ($parent.text -ceq $sample -and $parent.blank -ceq '') 'Windows argument quoting changed the payload'
    Check ($parent.cwd -eq (Join-Path $r.RunDirectory 'work')) 'Wrong default working directory'
    Check (([IO.File]::ReadAllText("$($r.RunDirectory)/stdout.log") -match 'probe stdout') -and
        ([IO.File]::ReadAllText("$($r.RunDirectory)/stderr.log") -match 'probe stderr')) 'Missing standard streams'
    Write-Output 'PASS parent/child desktop and cursor rights, arguments, working directory and output streams'

    $r = & $tool -FilePath $powershell -ArgumentList ($options + @('-Leaf','-ReturnCode','23')) -OutputRoot "$run/auto-clean"
    Check ($LASTEXITCODE -eq 23 -and $r.ExitCode -eq 23 -and $r.Status -eq 'failed') 'Child failure did not reach the caller'
    Check ($r.stderrTail -contains 'probe stderr') 'Missing failure diagnostics'
    Check (@([IO.Directory]::GetFileSystemEntries("$run/auto-clean")).Count -eq 0) 'Failed run left temporary files'
    Write-Output 'PASS exit code 23, failure diagnostics and automatic cleanup'

    # where.exe with no search pattern returns 2. Exercise the real 5.1 -File entry point without a profile.
    & $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $tool -FilePath "$env:SystemRoot/System32/where.exe" -OutputRoot "$run/cli" | Out-Null
    Check ($LASTEXITCODE -eq 2) 'Standalone Windows PowerShell did not propagate the native exit code'
    Write-Output 'PASS Windows PowerShell 5.1 CLI without a profile'

    $cwd = [IO.Directory]::CreateDirectory("$run/working directory").FullName
    $hostTemp = $env:TEMP
    $pending = [PowerShell]::Create()
    try {
        $null = $pending.AddCommand($tool).AddParameter('FilePath',$powershell).AddParameter('ArgumentList',($options + '-Hold'))
        $null = $pending.AddParameter('WorkingDirectory',$cwd).AddParameter('TimeoutSeconds',8).AddParameter('OutputRoot',"$run/timeout").AddParameter('KeepArtifacts')
        $null = $pending.AddStatement().AddScript('$LASTEXITCODE')
        $async = $pending.BeginInvoke()
        while (!$async.IsCompleted -and !(Get-ChildItem "$run/timeout/*/artifacts/leaf.json" -ErrorAction SilentlyContinue)) {
            $null = $async.AsyncWaitHandle.WaitOne(50)
        }
        Check (!$async.IsCompleted -and $env:TEMP -ceq $hostTemp) 'A concurrent run changed the host environment or exited early'
        $other = & $tool -FilePath $powershell -ArgumentList ($options + '-LeaveChild') -OutputRoot "$run/concurrent" -KeepArtifacts
        Check ($LASTEXITCODE -eq 0 -and $other.Status -eq 'passed') "Concurrent process failed: $($other.Error)"
        $leftover = [int][IO.File]::ReadAllText("$($other.RunDirectory)/artifacts/remaining.pid")
        Check (!(Get-Process -Id $leftover -ErrorAction SilentlyContinue)) 'A descendant survived the successful primary process'
        $r, $timeoutExit = $pending.EndInvoke($async)
        Check ($other.Process.Desktop -ne $r.Process.Desktop) 'Concurrent runs shared a desktop'
        $otherParent = Read-JsonFile "$($other.RunDirectory)/artifacts/parent.json"
        Check ($otherParent.temp -eq (Join-Path $other.RunDirectory 'temp')) 'Concurrent run inherited the wrong temporary directory'
    } finally { $pending.Dispose() }
    Check ($timeoutExit -eq 124 -and $r.Process.TimedOut -and $r.ExitCode -eq 124) 'Expected a process tree timeout'
    foreach ($name in 'parent','leaf') {
        $info = Read-JsonFile "$($r.RunDirectory)/artifacts/$name.json"
        Check ($info.cwd -eq $cwd) 'Explicit working directory was lost'
        Check ($info.temp -eq (Join-Path $r.RunDirectory 'temp')) 'Timed-out run inherited the wrong temporary directory'
        Check (!(Get-Process -Id $info.pid -ErrorAction SilentlyContinue)) "Timed-out $name is still alive"
    }
    Write-Output 'PASS concurrent desktops and environments, descendant cleanup on success and timeout 124'

    if ($GodotPath) {
        $source = Join-Path $run 'source fixture'
        Copy-Item -LiteralPath "$base/examples/godot" -Destination $source -Recurse
        Copy-Item -LiteralPath "$PSScriptRoot/redirect.tscn" -Destination $source
        $vendor = [IO.Directory]::CreateDirectory("$source/cache/vendor")
        [IO.File]::WriteAllText((Join-Path $vendor.FullName 'unused.txt'), 'excluded input')
        $original = [IO.File]::ReadAllText("$source/project.godot")
        $adapter = Join-Path $base 'Invoke-GodotPlaytest.ps1'
        & $adapter -Project $source -GodotPath $GodotPath -Frames 1 -Exclude '.\cache\vendor\' -OutputRoot "$run/headless" -KeepArtifacts
        $headless = Get-GodotReport "$run/headless"
        Check ($headless.status -eq 'startup verified' -and $headless.probe.scene -eq 'res://main.tscn' -and
            $headless.probe.display -eq 'headless' -and $headless.game.CursorWriteDenied) 'Headless startup check failed'

        & $adapter -Project $source -Script 'res://pointer_test.gd' -GodotPath $GodotPath -Render -Expect '(?m)^POINTER_CHECK passed\r?$' -Exclude 'cache/vendor' -OutputRoot "$run/render" -KeepArtifacts
        $render = Get-GodotReport "$run/render"
        Check ($render.sourceHash -eq $headless.sourceHash) 'Equivalent Windows and slash exclusion paths produced different snapshots'
        Check ($render.status -eq 'assertion matched' -and $render.game.CursorWriteDenied) 'Viewport input assertion failed'
        $png = [IO.File]::ReadAllBytes((Join-Path $render.artifacts 'pointer.png'))
        Check ([BitConverter]::ToString($png,0,8) -eq '89-50-4E-47-0D-0A-1A-0A') 'Expected a PNG file'
        Check ([Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($png,16)) -eq 640 -and
            [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($png,20)) -eq 360) 'Wrong viewport dimensions'
        Check (![IO.Directory]::Exists("$source/.godot") -and [IO.File]::ReadAllText("$source/project.godot") -ceq $original) 'Source fixture was modified'
        Write-Output 'PASS Godot headless startup, isolated save directory, viewport hover/click/exit and 640x360 capture'

        $rejected = $false
        try { & $adapter -Project $source -GodotPath $GodotPath -Expect 'MISSING_PLAYTEST_MARKER' -OutputRoot "$run/unmatched" | Out-Null }
        catch { $rejected = $_.Exception.Message.Contains('Completion assertion not found') }
        Check ($rejected -and @([IO.Directory]::GetFileSystemEntries("$run/unmatched")).Count -eq 0) 'Missing assertion was not reported and cleaned'
        Write-Output 'PASS missing Godot completion marker and cleanup'

        $rejected = $false
        try { & $adapter -Project $source -GodotPath $GodotPath -Scene 'res://redirect.tscn' -OutputRoot "$run/redirect" | Out-Null }
        catch { $rejected = $_.Exception.Message.Contains('Expected scene res://redirect.tscn, observed res://main.tscn') }
        Check ($rejected) 'An explicit scene check passed after the project switched scenes'
        Write-Output 'PASS explicit scene identity after a redirect'
    }
} finally {
    if ($KeepArtifacts) { Write-Output "Test artifacts: $run" }
    else { Remove-PlaytestDirectory $output ([IO.Path]::GetFileName($run)) }
}
exit 0
