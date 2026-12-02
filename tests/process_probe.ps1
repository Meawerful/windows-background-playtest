param([switch]$Leaf, [switch]$Hold, [switch]$LeaveChild, [string]$Text, [string]$Blank='not supplied', [int]$ReturnCode)
$ErrorActionPreference = 'Stop'
$record = [ordered]@{
    pid=$PID; text=$Text; blank=$Blank; cwd=(Get-Location).Path
    temp=$env:TEMP; roaming=$env:APPDATA; local=$env:LOCALAPPDATA
}
if (!$Hold) {
    Add-Type -Namespace CursorTest -Name Native -MemberDefinition @'
[DllImport("user32")] public static extern IntPtr GetProcessWindowStation();
[DllImport("kernel32")] public static extern uint GetCurrentThreadId();
[DllImport("user32")] public static extern IntPtr GetThreadDesktop(uint tid);
[DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)]
static extern bool GetUserObjectInformation(IntPtr handle, int index, byte[] data, int size, out int needed);
[DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)]
static extern IntPtr OpenWindowStation(string name, bool inherit, uint rights);
[DllImport("user32")] static extern bool CloseWindowStation(IntPtr station);
[DllImport("ntdll")] static extern int NtQueryObject(IntPtr handle, int info, byte[] data, int size, out int needed);
public static string NameOf(IntPtr handle) {
    int needed;
    var bytes = new byte[512];
    if (!GetUserObjectInformation(handle, 2, bytes, bytes.Length, out needed))
        throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    return System.Text.Encoding.Unicode.GetString(bytes, 0, needed).TrimEnd('\0');
}
public static uint GrantedAccess(IntPtr handle) {
    // PUBLIC_OBJECT_BASIC_INFORMATION contains fourteen ULONGs. GrantedAccess is the second.
    int needed;
    var basic = new byte[56];
    if (NtQueryObject(handle, 0, basic, basic.Length, out needed) != 0)
        throw new InvalidOperationException("Cannot read granted access on the worker station handle.");
    return BitConverter.ToUInt32(basic, 4);
}
public static int CursorWriteError(string name) {
    var handle = OpenWindowStation(name, false, 0x10);
    if (handle == IntPtr.Zero) return Marshal.GetLastWin32Error();
    CloseWindowStation(handle);
    return 0;
}
'@
    $station = [CursorTest.Native]::GetProcessWindowStation()
    $record.station = [CursorTest.Native]::NameOf($station)
    $record.desktop = [CursorTest.Native]::NameOf([CursorTest.Native]::GetThreadDesktop([CursorTest.Native]::GetCurrentThreadId()))
    $record.access = [CursorTest.Native]::GrantedAccess($station)
    $record.privateWriteError = [CursorTest.Native]::CursorWriteError($record.station)
    $record.interactiveWriteError = [CursorTest.Native]::CursorWriteError('WinSta0')
}
$name = if ($Leaf) { 'leaf.json' } else { 'parent.json' }
[IO.File]::WriteAllText((Join-Path $env:BACKGROUND_PLAYTEST_ARTIFACTS $name), ($record | ConvertTo-Json))
[Console]::Out.WriteLine('probe stdout')
[Console]::Error.WriteLine('probe stderr')
if ($LeaveChild) {
    $start = [Diagnostics.ProcessStartInfo]::new("$PSHOME/powershell.exe", '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 90"')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $child = [Diagnostics.Process]::Start($start)
    try { [IO.File]::WriteAllText((Join-Path $env:BACKGROUND_PLAYTEST_ARTIFACTS 'remaining.pid'), [string]$child.Id) }
    finally { $child.Dispose() }
} elseif (!$Leaf) {
    $options = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$PSCommandPath,'-Leaf')
    if ($Hold) { $options += '-Hold' }
    & "$PSHOME/powershell.exe" @options
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
} elseif ($Hold) { Start-Sleep -Seconds 90 }
exit $ReturnCode
