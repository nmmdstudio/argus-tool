using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Argus.Core.Models;
using Argus.Core.Sensors;

namespace Argus.Core.Collectors;

/// <summary>
/// CPU via P/Invoke <c>GetSystemTimes</c> and RAM via
/// <c>GlobalMemoryStatusEx</c> (ARCHITECTURE.md §4). Degrades to no samples
/// off Windows. Mirrors macOS <c>CpuMemoryCollector</c>.
/// </summary>
public sealed class CpuMemoryCollector : ICollector
{
    public string Id => "cpu-memory";
    public string Name => "CPU & Memory";

    private (ulong Idle, ulong Kernel, ulong User)? _previousTicks;

    public async Task<IReadOnlyList<CollectorSample>> CollectAsync(CancellationToken cancellationToken = default)
    {
        var now = DateTimeOffset.UtcNow;
        if (!OperatingSystem.IsWindows())
        {
            return [];
        }

        var samples = new List<CollectorSample>();
        var cpuPercent = ReadCpuUsagePercent();

        // First cycle has no delta yet (baseline just established): sample
        // again briefly so cycle one carries a real CPU value (macOS parity).
        if (cpuPercent is null && _previousTicks is not null)
        {
            await Task.Delay(150, cancellationToken);
            cpuPercent = ReadCpuUsagePercent();
        }

        if (cpuPercent is { } percent)
        {
            samples.Add(new CollectorSample(now, new CollectorPayload.Cpu(new CpuMetrics(percent))));
        }

        if (ReadMemoryMetrics() is { } memory)
        {
            samples.Add(new CollectorSample(now, new CollectorPayload.Memory(memory)));
        }
        return samples;
    }

    /// <summary>
    /// CPU% from consecutive <c>GetSystemTimes</c> deltas. Kernel time
    /// includes idle, so idle is subtracted from the total.
    /// </summary>
    private double? ReadCpuUsagePercent()
    {
        var ticks = ReadCpuTicks();
        if (ticks is null)
        {
            return null;
        }

        if (_previousTicks is not { } previous)
        {
            _previousTicks = ticks;
            return null; // baseline only — delta arrives next cycle
        }
        _previousTicks = ticks;

        var idleDelta = ticks.Value.Idle - previous.Idle;
        var kernelDelta = ticks.Value.Kernel - previous.Kernel;
        var userDelta = ticks.Value.User - previous.User;
        var total = kernelDelta + userDelta;
        if (total == 0)
        {
            return 0;
        }
        var percent = (total - idleDelta) * 100.0 / total;
        return Math.Clamp(Math.Round(percent, 1), 0, 100);
    }

    private static (ulong Idle, ulong Kernel, ulong User)? ReadCpuTicks()
    {
        if (!GetSystemTimes(out var idle, out var kernel, out var user))
        {
            return null;
        }
        return (idle.Value, kernel.Value, user.Value);
    }

    /// <summary>
    /// <c>used = total - available</c> from <c>GlobalMemoryStatusEx</c>.
    /// Pressure: unified available-based definition — nominal under 70%,
    /// warning under 90%, critical at or above 90% (v1.sql TODO: one shared
    /// cross-platform definition; documented here until the spec locks it).
    /// </summary>
    [SupportedOSPlatform("windows")]
    private static MemoryMetrics? ReadMemoryMetrics()
    {
        var status = new MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<MEMORYSTATUSEX>() };
        if (!GlobalMemoryStatusEx(ref status))
        {
            return null;
        }
        var total = status.ullTotalPhys;
        if (total == 0)
        {
            return null;
        }
        var used = total > status.ullAvailPhys ? total - status.ullAvailPhys : 0;
        var utilization = used * 100.0 / total;
        var pressure = utilization < 70
            ? MemoryPressure.Nominal
            : utilization < 90 ? MemoryPressure.Warning : MemoryPressure.Critical;
        return new MemoryMetrics(total, used, pressure);
    }

    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemTimes(
        out FILETIME lpIdleTime,
        out FILETIME lpKernelTime,
        out FILETIME lpUserTime);

    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

    [StructLayout(LayoutKind.Sequential)]
    private struct FILETIME
    {
        public uint LowDateTime;
        public uint HighDateTime;

        public readonly ulong Value => ((ulong)HighDateTime << 32) | LowDateTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MEMORYSTATUSEX
    {
        public uint dwLength;
        public uint dwMemoryLoad;
        public ulong ullTotalPhys;
        public ulong ullAvailPhys;
        public ulong ullTotalPageFile;
        public ulong ullAvailPageFile;
        public ulong ullTotalVirtual;
        public ulong ullAvailVirtual;
        public ulong ullAvailExtendedVirtual;
    }
}

/// <summary>
/// Aggregate interface throughput from <see cref="NetworkInterface"/>
/// byte-counter deltas, skipping loopback. First cycle reports zero.
/// </summary>
public sealed class NetworkCollector : ICollector
{
    public string Id => "network";
    public string Name => "Network";

    private (DateTimeOffset Timestamp, ulong BytesIn, ulong BytesOut)? _previousTotals;

    public Task<IReadOnlyList<CollectorSample>> CollectAsync(CancellationToken cancellationToken = default)
    {
        var now = DateTimeOffset.UtcNow;
        var samples = new List<CollectorSample>();
        var totals = ReadInterfaceBytes(now);
        if (totals is not null)
        {
            if (_previousTotals is { } previous)
            {
                var elapsed = (totals.Value.Timestamp - previous.Timestamp).TotalSeconds;
                if (elapsed > 0.05)
                {
                    var deltaIn = totals.Value.BytesIn >= previous.BytesIn
                        ? totals.Value.BytesIn - previous.BytesIn : 0;
                    var deltaOut = totals.Value.BytesOut >= previous.BytesOut
                        ? totals.Value.BytesOut - previous.BytesOut : 0;
                    var rateIn = (int)Math.Min(deltaIn / elapsed, int.MaxValue);
                    var rateOut = (int)Math.Min(deltaOut / elapsed, int.MaxValue);
                    samples.Add(new CollectorSample(
                        now, new CollectorPayload.Network(new NetworkThroughput(rateIn, rateOut))));
                }
            }
            else
            {
                samples.Add(new CollectorSample(
                    now, new CollectorPayload.Network(new NetworkThroughput(0, 0))));
            }
            _previousTotals = totals;
        }
        return Task.FromResult<IReadOnlyList<CollectorSample>>(samples);
    }

    private static (DateTimeOffset, ulong, ulong)? ReadInterfaceBytes(DateTimeOffset timestamp)
    {
        ulong totalIn = 0;
        ulong totalOut = 0;
        var sawInterface = false;
        try
        {
            foreach (var networkInterface in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
            {
                if (networkInterface.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up ||
                    networkInterface.NetworkInterfaceType == System.Net.NetworkInformation.NetworkInterfaceType.Loopback)
                {
                    continue;
                }
                var statistics = networkInterface.GetIPv4Statistics();
                totalIn += statistics.BytesReceived;
                totalOut += statistics.BytesSent;
                sawInterface = true;
            }
        }
        catch (System.Net.NetworkInformation.NetworkInformationException)
        {
            return null;
        }
        return sawInterface ? (timestamp, totalIn, totalOut) : null;
    }
}

/// <summary>
/// Built-in display brightness via WMI <c>WmiMonitorBrightness</c>, behind an
/// injectable seam (tests / alternate backends such as DDC/CI
/// <c>GetMonitorBrightness</c> for external displays). Degrades to no sample
/// when WMI cannot answer.
/// </summary>
public sealed class BrightnessCollector : ICollector
{
    public string Id => "brightness";
    public string Name => "Display Brightness";

    private readonly Func<double?> _brightnessReader;

    public BrightnessCollector(Func<double?>? brightnessReader = null) =>
        _brightnessReader = brightnessReader ?? ReadBrightnessViaWmi;

    public Task<IReadOnlyList<CollectorSample>> CollectAsync(CancellationToken cancellationToken = default)
    {
        var samples = new List<CollectorSample>();
        var level = _brightnessReader();
        if (level is >= 0.0 and <= 1.0)
        {
            samples.Add(new CollectorSample(
                DateTimeOffset.UtcNow,
                new CollectorPayload.Brightness(new DisplayBrightness(Math.Round(level, 2)))));
        }
        return Task.FromResult<IReadOnlyList<CollectorSample>>(samples);
    }

    /// <summary>WMI <c>root\wmi : WmiMonitorBrightness.CurrentBrightness</c> (0–100).</summary>
    private static double? ReadBrightnessViaWmi()
    {
        if (!OperatingSystem.IsWindows())
        {
            return null;
        }
        try
        {
            using var searcher = new System.Management.ManagementObjectSearcher(
                @"root\wmi", "SELECT CurrentBrightness FROM WmiMonitorBrightness");
            foreach (System.Management.ManagementBaseObject result in searcher.Get())
            {
                // WMI boxes uint8 values; accept any numeric shape.
                var brightness = Convert.ToDouble(
                    result["CurrentBrightness"], System.Globalization.CultureInfo.InvariantCulture);
                return brightness / 100.0;
            }
        }
        catch (Exception exception) when (
            exception is System.Management.ManagementException or
            InvalidCastException or FormatException or OverflowException or
            System.Runtime.InteropServices.COMException)
        {
            // Desktops / external displays have no WMI brightness.
        }
        return null;
    }
}

/// <summary>
/// GPU/NPU/thermal readings via the privileged
/// <see cref="SensorPipe"/> (<c>ArgusSensorPipe</c>). When the Sensor Service
/// is not installed the client degrades gracefully to <c>null</c> — never an
/// exception (ADR-0005: the service is optional for v0.1).
/// </summary>
public sealed class GpuNpuSensorClient : ICollector
{
    public string Id => "gpu-npu-sensor";
    public string Name => "GPU, NPU & Thermals (Sensor Service)";

    private readonly string _pipeName;

    public GpuNpuSensorClient(string pipeName = SensorPipe.PipeName) => _pipeName = pipeName;

    public async Task<IReadOnlyList<CollectorSample>> CollectAsync(CancellationToken cancellationToken = default)
    {
        var readings = await QuerySensorsAsync(cancellationToken);
        if (readings is null)
        {
            return [];
        }

        var now = DateTimeOffset.UtcNow;
        var samples = new List<CollectorSample>();
        if (readings.TryGetValue(SensorPipe.GpuUtilKey, out var gpuUtil))
        {
            samples.Add(new CollectorSample(now, new CollectorPayload.Gpu(new GpuMetrics(gpuUtil))));
        }
        if (readings.TryGetValue(SensorPipe.NpuUtilKey, out var npuUtil))
        {
            samples.Add(new CollectorSample(now, new CollectorPayload.Npu(new NpuMetrics(npuUtil))));
        }
        if (readings.TryGetValue(SensorPipe.CpuTempKey, out var cpuTemp))
        {
            samples.Add(new CollectorSample(now, new CollectorPayload.Thermal(new ThermalReading("CPU", cpuTemp))));
        }
        else if (readings.TryGetValue(SensorPipe.GpuTempKey, out var gpuTemp))
        {
            samples.Add(new CollectorSample(now, new CollectorPayload.Thermal(new ThermalReading("GPU", gpuTemp))));
        }
        return samples;
    }

    /// <summary>One-shot sensor query; <c>null</c> when the service is absent.</summary>
    public async Task<IReadOnlyDictionary<string, double>?> QuerySensorsAsync(
        CancellationToken cancellationToken = default)
    {
        if (!OperatingSystem.IsWindows())
        {
            return null;
        }
        try
        {
            using var client = new NamedPipeClientStream(
                serverName: ".",
                pipeName: _pipeName,
                direction: PipeDirection.InOut,
                options: PipeOptions.Asynchronous);
            using var connectTimeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            connectTimeout.CancelAfter(SensorPipe.ConnectTimeout);
            await client.ConnectAsync(connectTimeout.Token);

            using var writer = new StreamWriter(client, leaveOpen: true) { AutoFlush = true };
            await writer.WriteLineAsync(SensorPipe.EncodeRequest(SensorPipe.SensorsOp));
            writer.Dispose();

            using var reader = new StreamReader(client, leaveOpen: true);
            var line = await reader.ReadLineAsync(cancellationToken);
            if (string.IsNullOrWhiteSpace(line))
            {
                return null;
            }
            var response = SensorPipe.DecodeResponse(line);
            return response.Ok ? response.Sensors : null;
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            // service absent: connect timeout is the expected failure mode
            return null;
        }
        catch (IOException)
        {
            return null;
        }
        catch (TimeoutException)
        {
            return null;
        }
    }
}
