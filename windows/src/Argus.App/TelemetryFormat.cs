using Argus.Core.Models;

namespace Argus.App;

/// <summary>
/// Shared value formatting (DESIGN.md §1.2): percentages without fraction
/// digits, memory as binary gigabytes with one fraction digit, decimal
/// kB/s · MB/s · GB/s rates, ports as <c>:3000</c>, and identifiers never
/// locale-grouped. Used from XAML through <c>x:Bind</c> function bindings so
/// every surface formats identically.
/// </summary>
public static class TelemetryFormat
{
    public static string CpuPercent(SystemSnapshot? snapshot) =>
        snapshot is null ? "—%" : $"{Math.Round(snapshot.Cpu.UsagePercent)}%";

    public static string MemoryUsedOverTotal(SystemSnapshot? snapshot)
    {
        if (snapshot is null)
        {
            return "— / —";
        }
        return $"{Gigabytes(snapshot.Memory.UsedBytes)} / {Gigabytes(snapshot.Memory.TotalBytes)} GB";
    }

    public static double MemoryPercent(MemoryMetrics memory) =>
        memory.TotalBytes == 0 ? 0 : memory.UsedBytes * 100.0 / memory.TotalBytes;

    public static string MemoryPercentLabel(SystemSnapshot? snapshot) =>
        snapshot is null ? "—%" : $"{Math.Round(MemoryPercent(snapshot.Memory))}%";

    /// <summary>Binary (base-1024) gigabytes with one fraction digit (DESIGN.md §1.2).</summary>
    public static string Gigabytes(ulong bytes) =>
        $"{bytes / 1024.0 / 1024.0 / 1024.0:0.0}";

    public static string BytesPerSecond(double bytesPerSecond) => bytesPerSecond switch
    {
        >= 1024 * 1024 * 1024 => $"{bytesPerSecond / 1024 / 1024 / 1024:0.0} GB/s",
        >= 1024 * 1024 => $"{bytesPerSecond / 1024 / 1024:0.0} MB/s",
        >= 1024 => $"{bytesPerSecond / 1024:0.0} kB/s",
        _ => $"{bytesPerSecond:0} B/s",
    };

    public static string NetworkDown(SystemSnapshot? snapshot) =>
        snapshot is null ? "—" : $"↓ {BytesPerSecond(snapshot.Network.BytesPerSecondIn)}";

    public static string NetworkUp(SystemSnapshot? snapshot) =>
        snapshot is null ? "—" : $"↑ {BytesPerSecond(snapshot.Network.BytesPerSecondOut)}";

    public static string GpuPercent(SystemSnapshot? snapshot) =>
        snapshot?.Gpu is { } gpu ? $"{Math.Round(gpu.UsagePercent)}%" : "—";

    public static string NpuPercent(SystemSnapshot? snapshot) =>
        snapshot?.Npu is { } npu ? $"{Math.Round(npu.UsagePercent)}%" : "—";

    public static string ThermalCelsius(SystemSnapshot? snapshot) =>
        snapshot?.Thermal is { } thermal ? $"{thermal.Celsius:0.0} °C" : "—";

    public static string BrightnessPercent(SystemSnapshot? snapshot) =>
        snapshot?.Brightness is { } brightness ? $"{Math.Round(brightness.Level * 100)}%" : "—";

    /// <summary>Pressure text badge — colour is never the only signal (DESIGN.md §1.3).</summary>
    public static string PressureLabel(MemoryPressure pressure) => pressure switch
    {
        MemoryPressure.Nominal => "Normal",
        MemoryPressure.Warning => "Warning",
        MemoryPressure.Critical => "Critical",
        _ => "—",
    };

    /// <summary>Pressure badge for a snapshot ("Normal" when nothing is live yet).</summary>
    public static string PressureText(SystemSnapshot? snapshot) =>
        snapshot is null ? "—" : PressureLabel(snapshot.Memory.Pressure);

    /// <summary>Sustained-pressure sentence for the overview InfoBar (DESIGN.md §3.1).</summary>
    public static string PressureDetail(SystemSnapshot? snapshot) => snapshot is null
        ? "Waiting for the first reading."
        : $"Memory pressure is {PressureLabel(snapshot.Memory.Pressure).ToLowerInvariant()} " +
          $"({MemoryUsedOverTotal(snapshot)} used).";

    /// <summary>
    /// Pressure role brush: <c>SystemFillColorSuccess/Caution/CriticalBrush</c>
    /// resolved through the app resources so Light/Dark/High Contrast all
    /// work (DESIGN.md §1.3 — views reference roles, never colour literals).
    /// </summary>
    public static Microsoft.UI.Xaml.Media.Brush PressureBrush(SystemSnapshot? snapshot)
    {
        var key = snapshot?.Memory.Pressure switch
        {
            MemoryPressure.Critical => "SystemFillColorCriticalBrush",
            MemoryPressure.Warning => "SystemFillColorCautionBrush",
            _ => "SystemFillColorSuccessBrush",
        };
        return (Microsoft.UI.Xaml.Media.Brush)Microsoft.UI.Xaml.Application.Current.Resources[key];
    }

    /// <summary>Human summary over history points (charts carry a text summary — §1.4).</summary>
    public static string HistorySummary(IReadOnlyList<Argus.Core.Storage.MetricsStore.HistoryPoint> points)
    {
        if (points is null || points.Count == 0)
        {
            return "No samples in range yet.";
        }
        var cpuAvg = points.Average(point => point.CpuAvg);
        var cpuPeak = points.Max(point => point.CpuMax);
        var netAvg = points.Average(point => point.NetInAvg + point.NetOutAvg);
        return $"CPU {cpuAvg:0}% avg · {cpuPeak:0}% peak · net {BytesPerSecond(netAvg)} avg · {points.Count} points";
    }

    public static string Port(ushort port) => $":{port}";

    public static string Pid(int pid) => pid.ToString(System.Globalization.CultureInfo.InvariantCulture);

    /// <summary>Inline stop confirmation (SYSTEM.md §4): names the target and its PID.</summary>
    public static string StopQuestion(string processName, int pid) =>
        $"Stop {processName} (pid {pid})?";

    public static string ProjectOrDash(string? project) =>
        string.IsNullOrEmpty(project) ? "—" : project;

    /// <summary>Integer count without grouping.</summary>
    public static string Count(int value) =>
        value.ToString(System.Globalization.CultureInfo.InvariantCulture);

    /// <summary>Thermal thresholds (DESIGN.md §1.3): warm at 70 °C, critical at 90 °C.</summary>
    public static string ThermalStateText(SystemSnapshot? snapshot) =>
        snapshot?.Thermal is not { } thermal
            ? "—"
            : thermal.Celsius >= 90 ? "Critical"
            : thermal.Celsius >= 70 ? "Warm"
            : "Calm";

    /// <summary>Thermal role brush: calm = secondary, warm = caution, critical = critical (§1.3).</summary>
    public static Microsoft.UI.Xaml.Media.Brush ThermalBrush(SystemSnapshot? snapshot)
    {
        var key = snapshot?.Thermal is not { } thermal
            ? "TextFillColorSecondaryBrush"
            : thermal.Celsius >= 90 ? "SystemFillColorCriticalBrush"
            : thermal.Celsius >= 70 ? "SystemFillColorCautionBrush"
            : "TextFillColorSecondaryBrush";
        return (Microsoft.UI.Xaml.Media.Brush)Microsoft.UI.Xaml.Application.Current.Resources[key];
    }

    /// <summary>GPU InfoBadge visibility (§3.1): visible while the sensor service reports.</summary>
    public static Microsoft.UI.Xaml.Visibility GpuBadgeVisibility(SystemSnapshot? snapshot) =>
        snapshot?.Gpu is not null
            ? Microsoft.UI.Xaml.Visibility.Visible
            : Microsoft.UI.Xaml.Visibility.Collapsed;

    /// <summary>Provenance sentence for the hardware cards.</summary>
    public static string SensorSourceText(SystemSnapshot? snapshot) =>
        snapshot?.Gpu is not null || snapshot?.Npu is not null || snapshot?.Thermal is not null
            ? "via ArgusSensorService"
            : "waiting for ArgusSensorService";

    public static string PortsSummary(int count) =>
        count == 0
            ? "No listening ports"
            : count == 1 ? "1 listening port" : $"{count} listening ports";

    public static string UpdatesSummary(int count) =>
        count == 0
            ? "All packages up to date"
            : count == 1 ? "1 outdated package" : $"{count} outdated packages";

    /// <summary>True when a nullable InfoBar message has content.</summary>
    public static bool HasText(string? text) => !string.IsNullOrEmpty(text);

    /// <summary>Check button is disabled while a check runs.</summary>
    public static bool CanCheck(bool isChecking) => !isChecking;

    public static string PackageSource(bool isScoop) => isScoop ? "scoop" : "winget";

    /// <summary>Permission label with text (colour never the only signal — §1.3).</summary>
    public static string PermissionText(bool allowRemoteStop) =>
        allowRemoteStop ? "RW — remote stop allowed" : "RO — read-only pairing";

    /// <summary>Storage row counts (Settings).</summary>
    public static string StatsText(Argus.Core.Storage.MetricsStore.StoreStats? stats)
    {
        if (stats is null)
        {
            return "Store statistics unavailable.";
        }
        var path = stats.DatabasePath is null ? "in-memory store" : stats.DatabasePath;
        return $"raw {stats.RawCount.ToString(System.Globalization.CultureInfo.InvariantCulture)} rows · " +
               $"1m {stats.Rollup1mCount.ToString(System.Globalization.CultureInfo.InvariantCulture)} · " +
               $"15m {stats.Rollup15mCount.ToString(System.Globalization.CultureInfo.InvariantCulture)} · {path}";
    }

    /// <summary>About line (Settings footer).</summary>
    public static string AboutText() => "Argus 0.1.0 · Windows · .NET 9 + WinUI 3 (Fluent 2)";
}
