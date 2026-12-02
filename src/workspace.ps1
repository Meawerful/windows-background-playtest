# Shared by the process and Godot entry points.
function Resolve-PlaytestOutputRoot([string]$Path) {
    if (!$Path) { $Path = $env:BACKGROUND_PLAYTEST_ROOT }
    if (!$Path) { $Path = Join-Path ([IO.Path]::GetTempPath()) 'background-playtest' }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    Assert-PlaytestDirectory $full
    return [IO.Path]::GetFullPath($full)
}

function Assert-PlaytestDirectory([string]$Path) {
    for ($dir = [IO.DirectoryInfo]$Path; $dir; $dir = $dir.Parent) {
        if ($dir.Exists -and ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Choose a run directory without linked ancestors: $($dir.FullName)"
        }
    }
}

function New-PlaytestRun([string]$Parent, [string]$Project, [string]$Scenario) {
    # Leave space under MAX_PATH for tools that still use the Windows PowerShell 5.1 compiler.
    $id = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,12)
    $null = [IO.Directory]::CreateDirectory($Parent)
    $run = Join-Path $Parent $id
    $null = New-Item -ItemType Directory -Path $run -ErrorAction Stop
    try {
        $info = [ordered]@{ project=$Project; scenario=$Scenario; pid=$PID; started=(Get-Date).ToString('o') }
        [IO.File]::WriteAllText((Join-Path $run 'run-info.json'), ($info | ConvertTo-Json))
    } catch {
        Remove-PlaytestDirectory $Parent $id
        throw
    }
    return $run
}

function Remove-PlaytestDirectory([string]$Parent, [string]$Child) {
    if ([string]::IsNullOrWhiteSpace($Child) -or [IO.Path]::GetFileName($Child) -ne $Child -or $Child -in '.','..') {
        throw "Expected a single child directory name: $Child"
    }
    $parentPath = [IO.Path]::GetFullPath($Parent)
    $target = [IO.Path]::GetFullPath((Join-Path $parentPath $Child))
    if ([IO.Path]::GetDirectoryName($target).TrimEnd('\') -ne $parentPath.TrimEnd('\')) { throw "Invalid cleanup path: $target" }
    Assert-PlaytestDirectory $target
    if (![IO.Directory]::Exists($target)) { return }

    $todo = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $empty = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $todo.Push([IO.DirectoryInfo]$target)
    while ($todo.Count) {
        $dir = $todo.Pop()
        $empty.Push($dir)
        foreach ($entry in $dir.EnumerateFileSystemInfos()) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { $entry.Delete() }
            elseif ($entry -is [IO.DirectoryInfo]) { $todo.Push($entry) }
            else {
                if ($entry.IsReadOnly) { $entry.IsReadOnly = $false }
                $entry.Delete()
            }
        }
    }
    while ($empty.Count) { $empty.Pop().Delete($false) }
}

function New-PlaytestEnvironment([string]$Run) {
    $paths = @{
        TEMP='temp'; TMP='temp'; TMPDIR='temp'; APPDATA='profile'; LOCALAPPDATA='local-profile'
        BACKGROUND_PLAYTEST_ARTIFACTS='artifacts'
    }
    $environment = @{}
    foreach ($key in $paths.Keys) {
        $dir = [IO.Directory]::CreateDirectory((Join-Path $Run $paths[$key]))
        $environment[$key] = $dir.FullName
    }
    return $environment
}

function Import-PlaytestLauncher([string]$TempDirectory) {
    $gate = [string]::Intern('WindowsBackgroundPlaytest/compile')
    [Threading.Monitor]::Enter($gate)
    try {
        if ('BackgroundPlaytestProcess' -as [type]) { return }
        $source = Join-Path $PSScriptRoot 'BackgroundProcess.cs'
        if ($PSVersionTable.PSEdition -eq 'Desktop') {
            $compiler = [CodeDom.Compiler.CompilerParameters]::new()
            $compiler.GenerateInMemory = $true
            $compiler.ReferencedAssemblies.AddRange([string[]]@('System.dll','System.Core.dll'))
            $compiler.TempFiles = [CodeDom.Compiler.TempFileCollection]::new($TempDirectory, $false)
            try { Add-Type -LiteralPath $source -CompilerParameters $compiler }
            finally { $compiler.TempFiles.Dispose() }
        } else {
            Add-Type -LiteralPath $source
        }
    } finally { [Threading.Monitor]::Exit($gate) }
}
