using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Argus.Core.Models;

namespace Argus.Core.DevTools;

/// <summary>Outcome of the ADR-004 termination guards.</summary>
public abstract record TerminationDecision
{
    public sealed record Allowed : TerminationDecision;

    public sealed record RequiresConfirmation(string Reason) : TerminationDecision;

    public sealed record Blocked(string Reason) : TerminationDecision;
}

public enum TerminationFailureKind
{
    Blocked,
    ConfirmationRequired,
    SignalFailed,
}

public sealed class TerminationException : Exception
{
    public TerminationFailureKind Kind { get; }

    public TerminationException(TerminationFailureKind kind, string message) : base(message) =>
        Kind = kind;
}

/// <summary>
/// Scans listening TCP and bound UDP sockets via IP Helper
/// (<c>GetExtendedTcpTable</c> / <c>GetExtendedUdpTable</c>) and resolves
/// owning projects (ADR-004) — no <c>netstat</c> subprocess. Safe off
/// Windows: the scan returns no ports instead of throwing.
/// </summary>
public sealed class PortMonitor
{
    private const int AF_INET = 2;
    private const int TCP_TABLE_OWNER_MODULE_LISTENER = 2;
    private const int UDP_TABLE_OWNER_MODULE = 1;

    private static readonly string[] ProjectMarkers =
    [
        ".git",
        "Package.swift",
        "package.json",
        "Cargo.toml",
        "pyproject.toml",
    ];

    /// <summary>
    /// Critical Windows processes: killing these destabilizes the session or
    /// the OS, so they always require explicit confirmation (ADR-004).
    /// </summary>
    private static readonly HashSet<string> SystemProcessNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "System",
        "csrss",
        "wininit",
        "services",
        "lsass",
        "smss",
        "explorer",
        "dwm",
        "svchost",
        "Argus.App",
    };

    /// <summary>Currently listening TCP and bound UDP ports, sorted by port, then transport, then PID.</summary>
    public IReadOnlyList<PortEntry> ListeningPorts()
    {
        if (!OperatingSystem.IsWindows())
        {
            return [];
        }

        var entries = new List<PortEntry>();
        foreach (var (port, transport, pid) in EnumerateSockets())
        {
            var processName = ProcessNameFor(pid);
            var project = ProjectForProcess(pid);
            entries.Add(new PortEntry(port, transport, pid, processName, project));
        }

        entries.Sort((left, right) =>
        {
            if (left.Port != right.Port) return left.Port.CompareTo(right.Port);
            var transportCompare = string.CompareOrdinal(
                PortEntry.TransportToString(left.Transport), PortEntry.TransportToString(right.Transport));
            if (transportCompare != 0) return transportCompare;
            return left.Pid.CompareTo(right.Pid);
        });
        return entries;
    }

    /// <summary>
    /// Walks up from <paramref name="directory"/> to the nearest project
    /// marker and returns that directory's basename. Pure: no I/O beyond the
    /// injected existence probe (tests pass their own).
    /// </summary>
    public static string? ResolveProjectName(
        string directory,
        int maxDepth = 12,
        Func<string, bool>? fileExists = null,
        string? homeDirectory = null)
    {
        fileExists ??= File.Exists;
        homeDirectory ??= Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (string.IsNullOrWhiteSpace(directory))
        {
            return null;
        }

        var current = directory;
        for (var depth = 0; depth < maxDepth; depth++)
        {
            var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(current));
            if (string.IsNullOrEmpty(name) || current == homeDirectory)
            {
                break;
            }
            foreach (var marker in ProjectMarkers)
            {
                if (fileExists(Path.Combine(current, marker)))
                {
                    return string.IsNullOrEmpty(name) ? null : name;
                }
            }
            var parent = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(current));
            if (string.IsNullOrEmpty(parent) || parent == current)
            {
                break;
            }
            current = parent;
        }
        return null;
    }

    /// <summary>
    /// ADR-004 guards: PID ≤ 4 (Idle/System), the current process, and
    /// processes owned by other users are hard-blocked; critical Windows
    /// processes require confirmation; everything else is allowed.
    /// </summary>
    public static TerminationDecision EvaluateTermination(
        int pid,
        string processName,
        bool isCurrentUser,
        int selfPid)
    {
        if (pid <= 4)
        {
            return new TerminationDecision.Blocked($"System process (PID {pid}) cannot be terminated.");
        }
        if (pid == selfPid)
        {
            return new TerminationDecision.Blocked("Argus cannot terminate itself.");
        }
        if (!isCurrentUser)
        {
            return new TerminationDecision.Blocked($"Process is owned by another user (PID {pid}).");
        }
        if (SystemProcessNames.Contains(processName))
        {
            return new TerminationDecision.RequiresConfirmation(
                $"{processName} is a system or critical desktop process.");
        }
        return new TerminationDecision.Allowed();
    }

    /// <summary>
    /// Terminate <paramref name="pid"/> after enforcing the ADR-004 guards.
    /// </summary>
    public void Terminate(
        int pid,
        string processName,
        bool allowConfirmedSystem = false,
        int? selfPid = null,
        Func<int, bool>? isProcessOwnedByCurrentUser = null)
    {
        selfPid ??= Environment.ProcessId;
        isProcessOwnedByCurrentUser ??= DefaultIsProcessOwnedByCurrentUser;

        var decision = EvaluateTermination(
            pid, processName, isProcessOwnedByCurrentUser(pid), selfPid.Value);
        switch (decision)
        {
            case TerminationDecision.Blocked blocked:
                throw new TerminationException(TerminationFailureKind.Blocked, blocked.Reason);
            case TerminationDecision.RequiresConfirmation requiresConfirmation
                when !allowConfirmedSystem:
                throw new TerminationException(
                    TerminationFailureKind.ConfirmationRequired, requiresConfirmation.Reason);
            case TerminationDecision.Allowed:
                break;
        }

        try
        {
            using var process = Process.GetProcessById(pid);
            process.Kill(entireProcessTree: true);
        }
        catch (ArgumentException exception)
        {
            throw new TerminationException(TerminationFailureKind.SignalFailed, exception.Message);
        }
        catch (InvalidOperationException exception)
        {
            throw new TerminationException(TerminationFailureKind.SignalFailed, exception.Message);
        }
        catch (Win32Exception exception)
        {
            throw new TerminationException(TerminationFailureKind.SignalFailed, exception.Message);
        }
    }

    /// <summary>Async wrapper used by the host server and UI.</summary>
    public Task TerminateAsync(
        int pid,
        string processName,
        bool allowConfirmedSystem = false,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        Terminate(pid, processName, allowConfirmedSystem);
        return Task.CompletedTask;
    }

    /// <summary>
    /// Ownership proxy: an interactive Windows logon owns one terminal
    /// session, so a matching <see cref="Process.SessionId"/> approximates
    /// "owned by the current user" without elevation (exact token
    /// comparison needs PROCESS_QUERY_INFORMATION most system PIDs refuse).
    /// </summary>
    private static bool DefaultIsProcessOwnedByCurrentUser(int pid)
    {
        try
        {
            using var process = Process.GetProcessById(pid);
            return process.SessionId == Process.GetCurrentProcess().SessionId;
        }
        catch
        {
            return false; // unverifiable owner → blocked
        }
    }

    // MARK: - Socket enumeration (IP Helper)

    /// <summary>
    /// Windows has no public API for another process's working directory
    /// (ADR-004 note), so v1 resolves the project from the process image
    /// path — correct for self-contained dev servers (venv/node_modules
    /// binaries), empty for globally-installed runtimes.
    /// </summary>
    private static string? ProjectForProcess(int pid)
    {
        var imageDirectory = ProcessImageDirectory(pid);
        return imageDirectory is null ? null : ResolveProjectName(imageDirectory);
    }

    private static string ProcessNameFor(int pid)
    {
        var image = ProcessImagePath(pid);
        if (image is not null)
        {
            var name = Path.GetFileNameWithoutExtension(image);
            if (!string.IsNullOrEmpty(name))
            {
                return name;
            }
        }
        try
        {
            using var process = Process.GetProcessById(pid);
            if (!string.IsNullOrEmpty(process.ProcessName))
            {
                return process.ProcessName;
            }
        }
        catch
        {
            // fall through to the pid fallback
        }
        return $"pid-{pid}";
    }

    private static string? ProcessImagePath(int pid)
    {
        if (QueryFullProcessImageName(pid, out var image) && !string.IsNullOrEmpty(image))
        {
            return image;
        }
        return null;
    }

    private static string? ProcessImageDirectory(int pid)
    {
        var image = ProcessImagePath(pid);
        return image is null ? null : Path.GetDirectoryName(image);
    }

    private static IEnumerable<(ushort Port, PortTransport Transport, int Pid)> EnumerateSockets()
    {
        foreach (var row in TcpListenerRows())
        {
            yield return (row.Port, PortTransport.Tcp, row.Pid);
        }
        foreach (var row in UdpRows())
        {
            yield return (row.Port, PortTransport.Udp, row.Pid);
        }
    }

    private static IEnumerable<(ushort Port, int Pid)> TcpListenerRows()
    {
        var size = 0u;
        if (GetExtendedTcpTable(IntPtr.Zero, ref size, false, AF_INET, TCP_TABLE_OWNER_MODULE_LISTENER, 0) != 0)
        {
            yield break;
        }
        var buffer = Marshal.AllocHGlobal((int)size);
        try
        {
            if (GetExtendedTcpTable(buffer, ref size, false, AF_INET, TCP_TABLE_OWNER_MODULE_LISTENER, 0) != 0)
            {
                yield break;
            }
            var count = Marshal.ReadIntPtr(buffer); // MIB_TCPTABLE_OWNER_MODULE.dwNumEntries (DWORD)
            var rowCount = (int)(count.ToInt64() & 0xFFFFFFFF);
            var rowPtr = buffer + Marshal.SizeOf<MIB_TCPTABLE_OWNER_MODULE_HEADER>();
            var rowSize = Marshal.SizeOf<MIB_TCPROW_OWNER_MODULE>();
            for (var i = 0; i < rowCount; i++)
            {
                var row = Marshal.PtrToStructure<MIB_TCPROW_OWNER_MODULE>(rowPtr + i * rowSize);
                yield return (NetworkToHostPort(row.dwLocalPort), (int)row.dwOwningPid);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private static IEnumerable<(ushort Port, int Pid)> UdpRows()
    {
        var size = 0u;
        if (GetExtendedUdpTable(IntPtr.Zero, ref size, false, AF_INET, UDP_TABLE_OWNER_MODULE, 0) != 0)
        {
            yield break;
        }
        var buffer = Marshal.AllocHGlobal((int)size);
        try
        {
            if (GetExtendedUdpTable(buffer, ref size, false, AF_INET, UDP_TABLE_OWNER_MODULE, 0) != 0)
            {
                yield break;
            }
            var count = Marshal.ReadIntPtr(buffer);
            var rowCount = (int)(count.ToInt64() & 0xFFFFFFFF);
            var rowPtr = buffer + Marshal.SizeOf<MIB_UDPTABLE_OWNER_MODULE_HEADER>();
            var rowSize = Marshal.SizeOf<MIB_UDPROW_OWNER_MODULE>();
            for (var i = 0; i < rowCount; i++)
            {
                var row = Marshal.PtrToStructure<MIB_UDPROW_OWNER_MODULE>(rowPtr + i * rowSize);
                yield return (NetworkToHostPort(row.dwLocalPort), (int)row.dwOwningPid);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    /// <summary>IP Helper reports ports in network byte order.</summary>
    private static ushort NetworkToHostPort(uint port) =>
        (ushort)(((port & 0xFF) << 8) | ((port >> 8) & 0xFF));

    private static bool QueryFullProcessImageName(int pid, out string image)
    {
        if (!OperatingSystem.IsWindows())
        {
            image = string.Empty;
            return false;
        }
        return TryQueryFullProcessImageNameWin32(pid, out image);
    }

    [SupportedOSPlatform("windows")]
    private static bool TryQueryFullProcessImageNameWin32(int pid, out string image)
    {
        image = string.Empty;
        const int PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
        var handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (handle == IntPtr.Zero)
        {
            return false;
        }
        try
        {
            var capacity = 4096u;
            var buffer = new char[capacity];
            if (QueryFullProcessImageNameW(handle, 0, buffer, ref capacity) && capacity > 0)
            {
                image = new string(buffer, 0, (int)capacity);
                return true;
            }
            return false;
        }
        finally
        {
            CloseHandle(handle);
        }
    }

    // MARK: - P/Invoke declarations

    [SupportedOSPlatform("windows")]
    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern uint GetExtendedTcpTable(
        IntPtr pTcpTable,
        ref uint dwSize,
        bool bOrder,
        int ulAf,
        int tableClass,
        uint reserved);

    [SupportedOSPlatform("windows")]
    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern uint GetExtendedUdpTable(
        IntPtr pUdpTable,
        ref uint dwSize,
        bool bOrder,
        int ulAf,
        int tableClass,
        uint reserved);

    [SupportedOSPlatform("windows")]
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inheritHandle, uint pid);

    [SupportedOSPlatform("windows")]
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool QueryFullProcessImageNameW(
        IntPtr process,
        uint flags,
        [Out] char[] exeName,
        ref uint size);

    [SupportedOSPlatform("windows")]
    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_TCPTABLE_OWNER_MODULE_HEADER
    {
        public uint dwNumEntries;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_TCPROW_OWNER_MODULE
    {
        public uint dwState;
        public uint dwLocalAddr;
        public uint dwLocalPort;
        public uint dwRemoteAddr;
        public uint dwRemotePort;
        public uint dwOwningPid;
        public long liCreateTimestamp;
        public ulong OwningModuleInfo0;
        public ulong OwningModuleInfo1;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_UDPTABLE_OWNER_MODULE_HEADER
    {
        public uint dwNumEntries;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_UDPROW_OWNER_MODULE
    {
        public uint dwLocalAddr;
        public uint dwLocalPort;
        public uint dwOwningPid;
        public long liCreateTimestamp;
        public ulong OwningModuleInfo0;
        public ulong OwningModuleInfo1;
    }
}
