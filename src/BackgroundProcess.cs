// Launch the test on a noninteractive desktop with a token that cannot write
// the Windows cursor. All descendants inherit the token and the lifetime job.
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class BackgroundPlaytestProcess
{
    static readonly object stationLock = new object();
    const uint WINSTA_WRITEATTRIBUTES = 0x10; // Required by SetCursorPos and ClipCursor.
    const uint StationAccess = 0x037f & ~WINSTA_WRITEATTRIBUTES;
    const int ERROR_ACCESS_DENIED = 5;

    [StructLayout(LayoutKind.Sequential)]
    struct SidAndAttributes { public IntPtr sid; public uint attributes; }
    [StructLayout(LayoutKind.Sequential)]
    struct SecurityAttributes { public int size; public IntPtr descriptor; public int inherit; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Startup {
        public int size;
        public string reserved, desktop, title;
        public int x, y, width, height, cols, rows, fill, flags;
        public short show, reservedSize;
        public IntPtr reservedData, stdin, stdout, stderr;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedStartup { public Startup startup; public IntPtr attributes; }
    [StructLayout(LayoutKind.Sequential)]
    struct Child { public IntPtr process, thread; public uint pid, tid; }
    [StructLayout(LayoutKind.Sequential)]
    struct JobLimits {
        public long processTime, jobTime;
        public uint flags;
        public UIntPtr minWorkingSet, maxWorkingSet;
        public uint processLimit;
        public UIntPtr affinity;
        public uint priority, scheduling;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits {
        public JobLimits basic;
        public ulong readOps, writeOps, otherOps, readBytes, writeBytes, otherBytes;
        public UIntPtr processMemory, jobMemory, peakProcess, peakJob;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct JobAccounting {
        public long userTime, kernelTime, periodUserTime, periodKernelTime;
        public uint pageFaults, totalProcesses, activeProcesses, terminatedProcesses;
    }
    [DllImport("advapi32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool ConvertStringSidToSid(string text, out IntPtr sid);
    [DllImport("advapi32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl, uint revision, out IntPtr descriptor, IntPtr size);
    [DllImport("advapi32", SetLastError=true)]
    static extern bool CreateRestrictedToken(IntPtr source, uint flags, uint disabled, IntPtr groups, uint deleted, IntPtr privileges,
        uint count, [In] SidAndAttributes[] restrictions, out SafeAccessTokenHandle token);
    [DllImport("kernel32")] static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("user32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr CreateWindowStation(string name, uint flags, uint access, ref SecurityAttributes security);
    [DllImport("user32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr OpenWindowStation(string name, bool inherit, uint access);
    [DllImport("user32", SetLastError=true)] static extern IntPtr GetProcessWindowStation();
    [DllImport("user32", SetLastError=true)] static extern bool SetProcessWindowStation(IntPtr station);
    [DllImport("user32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool GetUserObjectInformation(IntPtr obj, int index, byte[] data, int size, out int needed);
    [DllImport("user32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr CreateDesktop(string name, string device, IntPtr mode, int flags, uint access, ref SecurityAttributes security);
    [DllImport("user32")] static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("user32")] static extern bool CloseWindowStation(IntPtr station);
    [DllImport("advapi32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool CreateProcessAsUser(SafeAccessTokenHandle token, string executable, StringBuilder command,
        IntPtr processSecurity, IntPtr threadSecurity, bool inherit, uint flags, IntPtr environment,
        string cwd, ref ExtendedStartup startup, out Child child);
    [DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint sharing, ref SecurityAttributes security,
        uint disposition, uint attributes, IntPtr template);
    [DllImport("kernel32", SetLastError=true)] static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, uint flags, ref IntPtr size);
    [DllImport("kernel32", SetLastError=true)] static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute,
        IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
    [DllImport("kernel32")] static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32", SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job, int info, ref ExtendedLimits limits, int size);
    [DllImport("kernel32", SetLastError=true, EntryPoint="SetInformationJobObject")]
    static extern bool SetJobUiLimits(IntPtr job, int info, ref uint limits, int size);
    [DllImport("kernel32", SetLastError=true)] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32", SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job, int info, out JobAccounting data, int size, IntPtr returned);
    [DllImport("kernel32", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32", SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr process, out int code);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);

    static void Require(bool ok, string action) {
        if (!ok) {
            int code = Marshal.GetLastWin32Error();
            throw new Win32Exception(code, action + ": " + new Win32Exception(code).Message);
        }
    }
    // Windows argv quoting, including trailing backslashes and embedded quotes.
    static string Quote(string arg) {
        var s = new StringBuilder("\""); int slashes = 0;
        foreach (char c in arg) {
            if (c == '\\') { slashes++; continue; }
            s.Append('\\', c == '"' ? 2 * slashes + 1 : slashes).Append(c);
            slashes = 0;
        }
        return s.Append('\\', slashes * 2).Append('"').ToString();
    }
    static SafeAccessTokenHandle CreateTestToken(WindowsIdentity identity) {
        // USER32 reopens lpDesktop's station for MAXIMUM_ALLOWED, regardless of
        // the launcher's access mask. Require writes to also be granted to the
        // user SID or Everyone, excluding grants specific to the interactive logon.
        var sids = new SidAndAttributes[2];
        try {
            Require(ConvertStringSidToSid(identity.User.Value, out sids[0].sid), "Read test user SID");
            Require(ConvertStringSidToSid("S-1-1-0", out sids[1].sid), "Read Everyone SID");
            SafeAccessTokenHandle token;
            const uint WRITE_RESTRICTED = 8;
            Require(CreateRestrictedToken(identity.Token, WRITE_RESTRICTED, 0, IntPtr.Zero, 0, IntPtr.Zero,
                (uint)sids.Length, sids, out token), "Create cursor-restricted test token");
            return token;
        } finally {
            foreach (var entry in sids) if (entry.sid != IntPtr.Zero) LocalFree(entry.sid);
        }
    }
    static IntPtr CreateWindowObject(string userSid, string desktopName) {
        // Only applies when creating the object. Never change an existing station's ACL.
        bool station = desktopName == null;
        string rights = station ? "0x036f" : "GA";
        var security = new SecurityAttributes { size = Marshal.SizeOf(typeof(SecurityAttributes)) };
        string sddl = "D:P(A;;" + rights + ";;;" + userSid + ")(A;;GA;;;SY)";
        Require(ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out security.descriptor, IntPtr.Zero),
            "Build private desktop permissions");
        try {
            var handle = station ? CreateWindowStation(null, 0, StationAccess, ref security)
                : CreateDesktop(desktopName, null, IntPtr.Zero, 0, 0x00c7, ref security);
            Require(handle != IntPtr.Zero, station ? "Create private station" : "Create private desktop");
            return handle;
        } finally { LocalFree(security.descriptor); }
    }
    static void RequireCursorWriteDenied(string name, bool allowAbsent) {
        var writable = OpenWindowStation(name, false, WINSTA_WRITEATTRIBUTES);
        if (writable != IntPtr.Zero) {
            CloseWindowStation(writable);
            throw new InvalidOperationException("Test token can write the cursor on " + name + ". Launch refused.");
        }
        int error = Marshal.GetLastWin32Error();
        if (error != ERROR_ACCESS_DENIED && !(allowAbsent && error == 2))
            throw new Win32Exception(error, "Cannot verify cursor permissions on " + name);
    }
    public sealed class Receipt {
        public string Station, Desktop;
        public uint Pid;
        public int ExitCode;
        public bool CursorWriteDenied, TimedOut;
    }
    static string EnvironmentBlock(IDictionary overrides) {
        var variables = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (DictionaryEntry item in Environment.GetEnvironmentVariables())
            variables[(string)item.Key] = (string)item.Value;
        foreach (DictionaryEntry item in overrides)
            variables[(string)item.Key] = Convert.ToString(item.Value);
        var block = new StringBuilder();
        foreach (var item in variables)
            block.Append(item.Key).Append('=').Append(item.Value).Append('\0');
        // StringToHGlobalUni adds the final NUL to the last entry's terminator.
        return block.ToString();
    }
    static Child Start(SafeAccessTokenHandle token, string exe, string[] args, string cwd, string desktop,
        IntPtr job, string stdoutPath, string stderrPath, IDictionary environment) {
        var security = new SecurityAttributes { size = Marshal.SizeOf(typeof(SecurityAttributes)), inherit = 1 };
        const FileShare share = FileShare.Read | FileShare.Inheritable;
        using (var input = CreateFile("NUL", 0x80000000, 3, ref security, 3, 0, IntPtr.Zero))
        using (var output = new FileStream(stdoutPath, FileMode.CreateNew, FileAccess.Write, share))
        using (var error = new FileStream(stderrPath, FileMode.CreateNew, FileAccess.Write, share)) {
            Require(!input.IsInvalid, "Open NUL for test stdin");
            var handles = new[] { input.DangerousGetHandle(), output.SafeFileHandle.DangerousGetHandle(),
                error.SafeFileHandle.DangerousGetHandle(), job };
            var size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref size);
            Require(size != IntPtr.Zero, "Size process attributes");
            var list = Marshal.AllocHGlobal(size);
            IntPtr values = IntPtr.Zero;
            IntPtr childEnvironment = IntPtr.Zero;
            bool initialized = false;
            try {
                Require(InitializeProcThreadAttributeList(list, 2, 0, ref size), "Initialize process attributes");
                initialized = true;
                values = Marshal.AllocHGlobal(handles.Length * IntPtr.Size);
                Marshal.Copy(handles, 0, values, handles.Length);
                // Only stdin/stdout/stderr are inherited. Neither a host desktop handle
                // nor the job handle may leak into the child and keep the job alive.
                Require(UpdateProcThreadAttribute(list, 0, (IntPtr)0x20002, values, (IntPtr)(3 * IntPtr.Size),
                    IntPtr.Zero, IntPtr.Zero), "Allow standard handles");
                // PROC_THREAD_ATTRIBUTE_JOB_LIST attaches the job at process creation.
                Require(UpdateProcThreadAttribute(list, 0, (IntPtr)0x2000d, IntPtr.Add(values, 3 * IntPtr.Size),
                    (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero), "Attach lifetime job");
                var startup = new ExtendedStartup { attributes = list, startup = new Startup {
                    size = Marshal.SizeOf(typeof(ExtendedStartup)), desktop = desktop, flags = 0x180,
                    stdin = handles[0], stdout = handles[1], stderr = handles[2] } };
                var command = new StringBuilder(Quote(exe));
                foreach (var arg in args) command.Append(' ').Append(Quote(arg));
                Child child;
                childEnvironment = Marshal.StringToHGlobalUni(EnvironmentBlock(environment));
                // CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT | BELOW_NORMAL_PRIORITY_CLASS | CREATE_UNICODE_ENVIRONMENT
                Require(CreateProcessAsUser(token, exe, command, IntPtr.Zero, IntPtr.Zero, true, 0x08084400,
                    childEnvironment, cwd, ref startup, out child), "Create isolated test process");
                return child;
            } finally {
                if (childEnvironment != IntPtr.Zero) Marshal.FreeHGlobal(childEnvironment);
                if (initialized) DeleteProcThreadAttributeList(list);
                if (values != IntPtr.Zero) Marshal.FreeHGlobal(values);
                Marshal.FreeHGlobal(list);
            }
        }
    }
    static uint ActiveProcesses(IntPtr job) {
        JobAccounting accounting;
        Require(QueryInformationJobObject(job, 1, out accounting, Marshal.SizeOf(typeof(JobAccounting)), IntPtr.Zero), "Query test processes");
        return accounting.activeProcesses;
    }
    static void StopRemainingProcesses(IntPtr job, uint code) {
        if (ActiveProcesses(job) == 0) return;
        Require(TerminateJobObject(job, code), "Terminate test processes");
        var timer = Stopwatch.StartNew();
        while (ActiveProcesses(job) != 0) {
            if (timer.ElapsedMilliseconds >= 5000) throw new TimeoutException("Test processes did not finish terminating.");
            Thread.Sleep(10);
        }
    }
    public static Receipt Run(string exe, string[] args, string cwd, int timeoutSeconds,
        string stdoutPath, string stderrPath, IDictionary environment) {
        if (timeoutSeconds < 1 || timeoutSeconds > 86400) throw new ArgumentOutOfRangeException("timeoutSeconds");
        using (var identity = WindowsIdentity.GetCurrent())
        using (var token = CreateTestToken(identity)) {
            return RunIsolated(exe, args, cwd, timeoutSeconds, identity.User.Value, token, stdoutPath, stderrPath, environment);
        }
    }
    static Receipt RunIsolated(string exe, string[] args, string cwd, int timeoutSeconds, string userSid, SafeAccessTokenHandle token,
        string stdoutPath, string stderrPath, IDictionary environment) {
        var station = CreateWindowObject(userSid, null);
        var desktop = IntPtr.Zero;
        var job = IntPtr.Zero;
        var child = new Child();
        try {
            int needed;
            var bytes = new byte[512];
            Require(GetUserObjectInformation(station, 2, bytes, bytes.Length, out needed), "Read station name");
            var result = new Receipt { Station = Encoding.Unicode.GetString(bytes, 0, needed).TrimEnd('\0'),
                Desktop = "Playtest-" + Guid.NewGuid().ToString("N") };
            Require(GetUserObjectInformation(station, 1, bytes, bytes.Length, out needed), "Read station flags");
            if ((BitConverter.ToInt32(bytes, 8) & 1) != 0 || String.Equals(result.Station, "WinSta0", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("Interactive window station refused.");
            WindowsIdentity.RunImpersonated(token, delegate {
                RequireCursorWriteDenied(result.Station, false);
                RequireCursorWriteDenied("WinSta0", true);
            });
            result.CursorWriteDenied = true;
            lock (stationLock) {
                var previous = GetProcessWindowStation();
                Require(previous != IntPtr.Zero, "GetProcessWindowStation");
                Require(SetProcessWindowStation(station), "Select private station");
                try { desktop = CreateWindowObject(userSid, result.Desktop); }
                finally { Require(SetProcessWindowStation(previous), "Restore launcher station"); }
            }
            job = CreateJobObject(IntPtr.Zero, null);
            Require(job != IntPtr.Zero, "Create job");
            var limits = new ExtendedLimits();
            limits.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            Require(SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(limits)), "Configure job lifetime");
            // Prevent cross-job USER handles, global system/display changes and desktop switching.
            uint uiLimits = 0x01 | 0x08 | 0x10 | 0x40;
            Require(SetJobUiLimits(job, 4, ref uiLimits, sizeof(uint)), "Configure job UI restrictions");
            child = Start(token, exe, args, cwd, result.Station + "\\" + result.Desktop, job, stdoutPath, stderrPath, environment);
            uint wait = WaitForSingleObject(child.process, checked((uint)timeoutSeconds * 1000));
            result.TimedOut = wait == 258;
            Require(result.TimedOut || wait == 0, "Wait for test process");
            StopRemainingProcesses(job, result.TimedOut ? 124u : 1u);
            Require(GetExitCodeProcess(child.process, out result.ExitCode), "Read test exit code");
            if (result.TimedOut) result.ExitCode = 124;
            result.Pid = child.pid;
            return result;
        } finally {
            if (job != IntPtr.Zero) CloseHandle(job);
            if (child.process != IntPtr.Zero) { WaitForSingleObject(child.process, 5000); CloseHandle(child.process); }
            if (child.thread != IntPtr.Zero) CloseHandle(child.thread);
            if (desktop != IntPtr.Zero) CloseDesktop(desktop);
            CloseWindowStation(station);
        }
    }
}
