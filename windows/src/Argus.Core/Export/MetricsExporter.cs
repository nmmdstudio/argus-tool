using System.Globalization;
using System.Text;
using System.Text.Json;
using Argus.Core.Models;
using Argus.Core.Storage;

namespace Argus.Core.Export;

/// <summary>
/// CSV/JSON export of historical metrics with identical columns across
/// platforms (export-v1, ARCHITECTURE.md §5), so external analysis scripts
/// work unchanged on files from both the macOS and Windows builds.
/// </summary>
public static class MetricsExporter
{
    /// <summary>CSV column order — byte-identical to the macOS build's header.</summary>
    public static readonly string[] CsvColumns =
    [
        "timestamp",
        "cpu_usage_percent",
        "memory_used_bytes",
        "memory_total_bytes",
        "memory_pressure",
        "gpu_usage_percent",
        "npu_usage_percent",
        "thermal_celsius",
        "net_down_bytes_per_sec",
        "net_up_bytes_per_sec",
        "display_brightness",
    ];

    private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;

    /// <summary>
    /// Render snapshots as RFC 4180 CSV: header row always present, UTF-8,
    /// <c>\n</c> line endings (export-v1 §4 — not the platform default),
    /// UTC ISO-8601 timestamps, empty cell for null (never <c>0</c>),
    /// quoting only when a field requires it.
    /// </summary>
    public static string Csv(IEnumerable<SystemSnapshot> snapshots)
    {
        var builder = new StringBuilder();
        builder.Append(string.Join(",", CsvColumns.Select(EscapeCsvField))).Append('\n');
        foreach (var snapshot in snapshots)
        {
            var fields = new[]
            {
                FormatTimestamp(snapshot.Timestamp),
                FormatDouble(snapshot.Cpu.UsagePercent),
                FormatUnsigned(snapshot.Memory.UsedBytes),
                FormatUnsigned(snapshot.Memory.TotalBytes),
                snapshot.Memory.Pressure.ToString().ToLowerInvariant(),
                snapshot.Gpu is { } gpu ? FormatDouble(gpu.UsagePercent) : string.Empty,
                snapshot.Npu is { } npu ? FormatDouble(npu.UsagePercent) : string.Empty,
                snapshot.Thermal is { } thermal ? FormatDouble(thermal.Celsius) : string.Empty,
                snapshot.Network.BytesPerSecondIn.ToString(Invariant),
                snapshot.Network.BytesPerSecondOut.ToString(Invariant),
                snapshot.Brightness is { } brightness ? FormatDouble(brightness.Level) : string.Empty,
            };
            builder.Append(string.Join(",", fields.Select(EscapeCsvField))).Append('\n');
        }
        return builder.ToString();
    }

    /// <summary>
    /// UTC ISO-8601 with a trailing <c>Z</c> and fixed millisecond precision —
    /// the export-v1 §3 recommended shape ("2026-12-15T12:34:56.789Z").
    /// Milliseconds are always printed so timestamps stay sortable and
    /// deterministic across hosts.
    /// </summary>
    public static string FormatTimestamp(DateTimeOffset timestamp) =>
        timestamp.ToUniversalTime().UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", Invariant);

    /// <summary>
    /// Wrap snapshots in the canonical export-v1 JSON envelope so files from
    /// macOS and Windows are structurally identical:
    /// <code>
    /// { "spec": "argus-export", "version": 1, "generated_at": "&lt;iso8601&gt;",
    ///   "tier": "raw|1m|15m", "window": { "start": …, "end": … },
    ///   "host": { "platform": …, "argus_version": … }, "samples": [...] }
    /// </code>
    /// </summary>
    public static string ExportEnvelopeJson(
        IReadOnlyList<SystemSnapshot> snapshots,
        MetricsStore.ExportTier tier,
        DateTimeOffset windowStart,
        DateTimeOffset windowEnd,
        string platform = "windows",
        string argusVersion = "0.1.0",
        DateTimeOffset? generatedAt = null)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = false }))
        {
            writer.WriteStartObject();
            writer.WriteString("spec", "argus-export");
            writer.WriteNumber("version", 1);
            writer.WriteString("generated_at", FormatTimestamp(generatedAt ?? DateTimeOffset.UtcNow));
            writer.WriteString("tier", MetricsStore.ExportTierToString(tier));
            writer.WritePropertyName("window");
            writer.WriteStartObject();
            writer.WriteString("start", FormatTimestamp(windowStart));
            writer.WriteString("end", FormatTimestamp(windowEnd));
            writer.WriteEndObject();
            writer.WritePropertyName("host");
            writer.WriteStartObject();
            writer.WriteString("platform", platform);
            writer.WriteString("argus_version", argusVersion);
            writer.WriteEndObject();
            writer.WritePropertyName("samples");
            writer.WriteRawValue(JsonSerializer.Serialize(snapshots, ArgusJson.Options), skipInputValidation: true);
            writer.WriteEndObject();
        }
        return Encoding.UTF8.GetString(stream.ToArray());
    }

    /// <summary>
    /// <c>argus_&lt;tier&gt;_&lt;start&gt;_&lt;end&gt;.&lt;ext&gt;</c> with UTC
    /// <c>yyyyMMdd'T'HHmmss'Z'</c> timestamps — no colons, safe for every
    /// filesystem (export-v1 §4); a leading dot on the extension is stripped.
    /// </summary>
    public static string SuggestedFilename(
        MetricsStore.ExportTier tier,
        string fileExtension,
        DateTimeOffset start,
        DateTimeOffset end)
    {
        var ext = fileExtension.TrimStart('.');
        var pattern = "yyyyMMdd'T'HHmmss'Z'";
        return string.Format(
            Invariant,
            "argus_{0}_{1}_{2}.{3}",
            MetricsStore.ExportTierToString(tier),
            start.ToUniversalTime().UtcDateTime.ToString(pattern, Invariant),
            end.ToUniversalTime().UtcDateTime.ToString(pattern, Invariant),
            ext);
    }

    // MARK: - Formatting helpers

    private static string FormatDouble(double value) =>
        value.ToString("0.0###", Invariant);

    private static string FormatUnsigned(ulong value) =>
        value.ToString(Invariant);

    /// <summary>RFC 4180: quote a field only when it contains a delimiter, quote, CR, or LF.</summary>
    private static string EscapeCsvField(string field)
    {
        if (field.Contains(',') || field.Contains('"') || field.Contains('\r') || field.Contains('\n'))
        {
            return "\"" + field.Replace("\"", "\"\"") + "\"";
        }
        return field;
    }
}
