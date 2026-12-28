namespace Argus.Core.Models;

/// <summary>
/// One point-in-time reading of every metric Argus tracks on a host.
/// Wire-compatible with macOS <c>ArgusShared.SystemSnapshot</c> (camelCase
/// JSON, ISO-8601 UTC timestamps, null optionals omitted).
/// </summary>
public sealed record SystemSnapshot(
    DateTimeOffset Timestamp,
    CpuMetrics Cpu,
    MemoryMetrics Memory,
    NetworkThroughput Network,
    GpuMetrics? Gpu = null,
    NpuMetrics? Npu = null,
    ThermalReading? Thermal = null,
    DisplayBrightness? Brightness = null);

/// <summary>Total system-wide CPU utilization. <see cref="CpuMetrics.UsagePercent"/> is 0–100.</summary>
public sealed record CpuMetrics(double UsagePercent);

/// <summary>RAM utilization and memory pressure.</summary>
public sealed record MemoryMetrics(
    ulong TotalBytes,
    ulong UsedBytes,
    MemoryPressure Pressure);

/// <summary>Pressure classification supplied by the host — never recomputed by a viewer (DESIGN.md §1.3).</summary>
public enum MemoryPressure
{
    Nominal,
    Warning,
    Critical,
}

/// <summary>GPU utilization. <see cref="GpuMetrics.UsagePercent"/> is 0–100.</summary>
public sealed record GpuMetrics(double UsagePercent);

/// <summary>NPU utilization. <see cref="NpuMetrics.UsagePercent"/> is 0–100; null when unsupported.</summary>
public sealed record NpuMetrics(double UsagePercent);

/// <summary>One temperature sensor reading in degrees Celsius.</summary>
public sealed record ThermalReading(string Sensor, double Celsius);

/// <summary>Interface throughput computed from byte counters between polls.</summary>
public sealed record NetworkThroughput(int BytesPerSecondIn, int BytesPerSecondOut);

/// <summary>Screen brightness of the primary display. <see cref="DisplayBrightness.Level"/> is 0.0–1.0.</summary>
public sealed record DisplayBrightness(double Level);

/// <summary>Transport of a listening socket.</summary>
public enum PortTransport
{
    Tcp,
    Udp,
}

/// <summary>
/// One listening TCP/UDP socket mapped to its owning process and project
/// (ADR-004). The computed <see cref="Id"/> is not part of the wire format.
/// </summary>
public sealed record PortEntry(
    ushort Port,
    PortTransport Transport,
    int Pid,
    string ProcessName,
    string? Project = null)
{
    /// <summary>Stable identity: <c>tcp:3000:123</c>.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public string Id => $"{TransportToString(Transport)}:{Port}:{Pid}";

    public static string TransportToString(PortTransport transport) =>
        transport == PortTransport.Tcp ? "tcp" : "udp";

    public static PortTransport TransportFromString(string value) =>
        value.Equals("tcp", StringComparison.OrdinalIgnoreCase) ? PortTransport.Tcp : PortTransport.Udp;
}

/// <summary>
/// One outdated package reported by <c>winget</c> or <c>scoop</c>.
/// The Windows counterpart of the macOS Homebrew model: <see cref="IsScoop"/>
/// plays the role of Homebrew's formula/cask discriminator.
/// </summary>
public sealed record OutdatedPackage(
    string Name,
    string InstalledVersion,
    string CurrentVersion,
    bool IsScoop = false)
{
    /// <summary>Stable identity — the tool kind is part of the ID.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public string Id => $"{(IsScoop ? "scoop" : "winget")}:{Name}";
}
