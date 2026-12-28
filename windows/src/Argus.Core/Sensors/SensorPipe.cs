using System.Text.Json;
using System.Text.Json.Serialization;

namespace Argus.Core.Sensors;

/// <summary>
/// Wire contract between <c>Argus.App</c>/<c>Argus.Core</c> (client) and
/// <c>Argus.SensorService</c> (server) over the ACL-restricted Named Pipe
/// <c>ArgusSensorPipe</c> (ADR-0005). Strictly a **read-only telemetry
/// allowlist**: the two documented operations are the only ones the service
/// answers — no arbitrary commands, no writes, no process control.
/// </summary>
public static class SensorPipe
{
    /// <summary>Shared pipe name. The server creates it; clients connect by name.</summary>
    public const string PipeName = "ArgusSensorPipe";

    /// <summary>Version of the pipe protocol, exchanged via the <c>version</c> op.</summary>
    public const int ProtocolVersion = 1;

    public const string VersionOp = "version";
    public const string SensorsOp = "sensors";

    /// <summary>Connect timeout for clients — the service is optional, so stays short.</summary>
    public static TimeSpan ConnectTimeout { get; set; } = TimeSpan.FromMilliseconds(500);

    /// <summary>Sensor keys the <c>sensors</c> op may report (mirrors raw_samples columns).</summary>
    public const string GpuUtilKey = "gpu_util_pct";
    public const string NpuUtilKey = "npu_util_pct";
    public const string CpuTempKey = "cpu_temp_c";
    public const string GpuTempKey = "gpu_temp_c";

    public static string EncodeRequest(string op) =>
        JsonSerializer.Serialize(new PipeRequest(op), ArgusJson.Options);

    public static PipeResponse DecodeResponse(string json) =>
        JsonSerializer.Deserialize<PipeResponse>(json, ArgusJson.Options)
            ?? new PipeResponse(Ok: false, Version: null, Sensors: null, Error: "empty response");

    public static string EncodeResponse(PipeResponse response) =>
        JsonSerializer.Serialize(response, ArgusJson.Options);
}

/// <summary>Client → service request: one allowlisted operation name.</summary>
public sealed record PipeRequest(
    [property: JsonPropertyName("op")] string Op);

/// <summary>
/// Service → client response. Sensor values are nullable doubles; missing
/// keys mean "not readable on this host" — never zero.
/// </summary>
public sealed record PipeResponse(
    [property: JsonPropertyName("ok")] bool Ok,
    [property: JsonPropertyName("version")] int? Version,
    [property: JsonPropertyName("sensors")] IReadOnlyDictionary<string, double>? Sensors,
    [property: JsonPropertyName("error")] string? Error);
