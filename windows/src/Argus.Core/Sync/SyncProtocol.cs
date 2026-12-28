using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Argus.Core.Models;

namespace Argus.Core.Sync;

/// <summary>Canonical constants for the sync-v1 protocol (shared/specs/sync-protocol-v1.md).</summary>
public static class SyncConstants
{
    public const int ProtocolVersion = 1;
    public const ushort DefaultPort = 48291;
    public const string BonjourServiceType = "_argus._tcp";
    public const string WebSocketPath = "/argus/v1";
}

/// <summary>Permission scope granted to a paired viewer (<c>ro</c> by default).</summary>
public enum SyncPermission
{
    ReadOnly,
    ReadWrite,
}

public static class SyncPermissionExtensions
{
    public static string ToWireValue(this SyncPermission permission) =>
        permission == SyncPermission.ReadWrite ? "rw" : "ro";

    public static SyncPermission FromWireValue(string value) =>
        value.Equals("rw", StringComparison.Ordinal) ? SyncPermission.ReadWrite : SyncPermission.ReadOnly;
}

/// <summary>Protocol failures shared by the pairing payload and frame codec.</summary>
public enum SyncProtocolError
{
    InvalidEncoding,
    UnsupportedVersion,
    MissingHosts,
    UnknownFrameType,
    MissingField,
}

public sealed class SyncProtocolException : Exception
{
    public SyncProtocolError Kind { get; }
    public object? Detail { get; }

    public SyncProtocolException(SyncProtocolError kind, object? detail = null, string? message = null)
        : base(message ?? Describe(kind, detail))
    {
        Kind = kind;
        Detail = detail;
    }

    private static string Describe(SyncProtocolError kind, object? detail) => kind switch
    {
        SyncProtocolError.InvalidEncoding => "payload is not valid JSON/UTF-8",
        SyncProtocolError.UnsupportedVersion => $"unsupported protocol version: {detail}",
        SyncProtocolError.MissingHosts => "pairing payload has no candidate hosts",
        SyncProtocolError.UnknownFrameType => $"unknown frame type: {detail}",
        SyncProtocolError.MissingField => $"frame is missing a required field: {detail}",
        _ => kind.ToString(),
    };
}

/// <summary>
/// Compact JSON payload encoded into the host pairing QR code
/// (sync-protocol-v1 §4). JSON keys match the spec exactly; encoding is
/// key-sorted and compact so the same payload renders the same QR on both
/// platforms.
/// </summary>
public sealed record PairingPayload(
    int V,
    IReadOnlyList<string> Hosts,
    ushort Port,
    string Fp,
    string Tok,
    SyncPermission Perm,
    string? Name = null)
{
    public static PairingPayload Create(
        IReadOnlyList<string> hosts,
        string fingerprint,
        string token,
        SyncPermission permission = SyncPermission.ReadOnly,
        ushort port = SyncConstants.DefaultPort,
        int version = SyncConstants.ProtocolVersion,
        string? name = null) => new(
            V: version,
            Hosts: hosts,
            Port: port,
            Fp: fingerprint.ToLowerInvariant(),
            Tok: token,
            Perm: permission,
            Name: name);

    /// <summary>Compact JSON with keys written in sorted order (macOS parity: <c>.sortedKeys</c>).</summary>
    public string EncodeCompactJson()
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream))
        {
            writer.WriteStartObject();
            writer.WriteString("fp", Fp.ToLowerInvariant());
            writer.WritePropertyName("hosts");
            writer.WriteStartArray();
            foreach (var host in Hosts)
            {
                writer.WriteStringValue(host);
            }
            writer.WriteEndArray();
            if (Name is not null)
            {
                writer.WriteString("name", Name);
            }
            writer.WriteString("perm", Perm.ToWireValue());
            writer.WriteNumber("port", Port);
            writer.WriteString("tok", Tok);
            writer.WriteNumber("v", V);
            writer.WriteEndObject();
        }
        return Encoding.UTF8.GetString(stream.ToArray());
    }

    public static PairingPayload Decode(string json)
    {
        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(json);
        }
        catch (JsonException)
        {
            throw new SyncProtocolException(SyncProtocolError.InvalidEncoding);
        }
        using (document)
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                throw new SyncProtocolException(SyncProtocolError.InvalidEncoding);
            }
            if (!root.TryGetProperty("v", out var versionElement) ||
                versionElement.ValueKind != JsonValueKind.Number ||
                versionElement.GetInt32() != SyncConstants.ProtocolVersion)
            {
                throw new SyncProtocolException(
                    SyncProtocolError.UnsupportedVersion,
                    versionElement.ValueKind == JsonValueKind.Number ? versionElement.GetInt32() : null);
            }
            if (!root.TryGetProperty("hosts", out var hostsElement) ||
                hostsElement.ValueKind != JsonValueKind.Array ||
                hostsElement.GetArrayLength() == 0)
            {
                throw new SyncProtocolException(SyncProtocolError.MissingHosts);
            }
            var hosts = hostsElement.EnumerateArray()
                .Select(element => element.ValueKind == JsonValueKind.String
                    ? element.GetString()
                    : throw new SyncProtocolException(SyncProtocolError.MissingField, "hosts"))
                .ToList();
            if (hosts.Any(string.IsNullOrEmpty))
            {
                throw new SyncProtocolException(SyncProtocolError.MissingHosts);
            }
            if (!root.TryGetProperty("port", out var portElement) || portElement.ValueKind != JsonValueKind.Number)
            {
                throw new SyncProtocolException(SyncProtocolError.MissingField, "port");
            }
            if (!root.TryGetProperty("fp", out var fpElement) || fpElement.ValueKind != JsonValueKind.String)
            {
                throw new SyncProtocolException(SyncProtocolError.MissingField, "fp");
            }
            if (!root.TryGetProperty("tok", out var tokElement) || tokElement.ValueKind != JsonValueKind.String)
            {
                throw new SyncProtocolException(SyncProtocolError.MissingField, "tok");
            }
            var perm = SyncPermission.ReadOnly;
            if (root.TryGetProperty("perm", out var permElement))
            {
                if (permElement.ValueKind != JsonValueKind.String)
                {
                    throw new SyncProtocolException(SyncProtocolError.MissingField, "perm");
                }
                perm = SyncPermissionExtensions.FromWireValue(permElement.GetString()!);
            }
            string? name = null;
            if (root.TryGetProperty("name", out var nameElement) &&
                nameElement.ValueKind == JsonValueKind.String)
            {
                name = nameElement.GetString();
            }
            return new PairingPayload(
                V: versionElement.GetInt32(),
                Hosts: hosts!,
                Port: (ushort)portElement.GetInt32(),
                Fp: fpElement.GetString()!.ToLowerInvariant(),
                Tok: tokElement.GetString()!,
                Perm: perm,
                Name: name);
        }
    }
}

/// <summary>
/// Metadata stored locally by a viewer for a paired host. Bearer tokens are
/// stored separately (Windows Credential Manager) — never inside this record.
/// </summary>
public sealed record PairedHost(
    Guid Id,
    string Name,
    IReadOnlyList<string> Hosts,
    ushort Port,
    string Fingerprint,
    SyncPermission Permission)
{
    public static PairedHost FromPayload(
        PairingPayload payload,
        Guid? id = null,
        string? fallbackName = null) => new(
            Id: id ?? Guid.NewGuid(),
            Name: payload.Name ?? fallbackName ?? (payload.Hosts.Count > 0 ? payload.Hosts[0] : "Argus Host"),
            Hosts: payload.Hosts,
            Port: payload.Port,
            Fingerprint: payload.Fp.ToLowerInvariant(),
            Permission: payload.Perm);
}

/// <summary>
/// Flat JSON envelope matching sync-protocol-v1 §6:
/// <c>{ "v": 1, "type": "&lt;frame&gt;", "ts": &lt;epoch-millis&gt;, ... }</c>
/// Wire-compatible with the macOS <c>SyncFrame</c> codec.
/// </summary>
[JsonConverter(typeof(SyncFrameJsonConverter))]
public abstract record SyncFrame
{
    public sealed record Hello(string Platform, string ArgusVersion, string? HostName, SyncPermission Permission) : SyncFrame;

    public sealed record Snapshot(SystemSnapshot Snapshot) : SyncFrame;

    public sealed record PortsList(IReadOnlyList<PortEntry> Ports) : SyncFrame;

    public sealed record StopRequest(int Pid, ushort Port) : SyncFrame;

    public sealed record StopResult(bool Ok, int Pid, string? Reason) : SyncFrame;

    public sealed record Error(string Code, string Message) : SyncFrame;

    /// <summary>Serialize with the canonical envelope + snapshot encoding.</summary>
    public string EncodeToJson(long? timestampMillis = null) =>
        JsonSerializer.Serialize(this, ArgusJson.Options);

    /// <summary>Serialize the envelope with an explicit epoch-ms timestamp (tests).</summary>
    public string EncodeToJsonWithTimestamp(long timestampMillis) =>
        SyncFrameJsonConverter.EncodeWithTimestamp(this, timestampMillis);

    public static SyncFrame DecodeFromJson(string json) =>
        JsonSerializer.Deserialize<SyncFrame>(json, ArgusJson.Options)
            ?? throw new SyncProtocolException(SyncProtocolError.InvalidEncoding);
}

/// <summary>Reads/writes the sync-v1 envelope around the typed frame records.</summary>
public sealed class SyncFrameJsonConverter : JsonConverter<SyncFrame>
{
    public override SyncFrame? Read(
        ref Utf8JsonReader reader,
        Type typeToConvert,
        JsonSerializerOptions options)
    {
        using var document = JsonDocument.ParseValue(ref reader);
        return ReadFromDocument(document.RootElement);
    }

    internal static SyncFrame ReadFromDocument(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object)
        {
            throw new SyncProtocolException(SyncProtocolError.InvalidEncoding);
        }
        if (!root.TryGetProperty("v", out var versionElement) ||
            versionElement.ValueKind != JsonValueKind.Number ||
            versionElement.GetInt32() != SyncConstants.ProtocolVersion)
        {
            throw new SyncProtocolException(
                SyncProtocolError.UnsupportedVersion,
                versionElement.ValueKind == JsonValueKind.Number ? versionElement.GetInt32() : null);
        }
        if (!root.TryGetProperty("type", out var typeElement) || typeElement.ValueKind != JsonValueKind.String)
        {
            throw new SyncProtocolException(SyncProtocolError.MissingField, "type");
        }
        switch (typeElement.GetString())
        {
            case "hello":
                return new SyncFrame.Hello(
                    Platform: RequiredString(root, "platform"),
                    ArgusVersion: RequiredString(root, "argus_version"),
                    HostName: OptionalString(root, "host_name"),
                    Permission: root.TryGetProperty("permission", out var permission) &&
                                permission.ValueKind == JsonValueKind.String
                        ? SyncPermissionExtensions.FromWireValue(permission.GetString()!)
                        : SyncPermission.ReadOnly);

            case "snapshot":
                if (!root.TryGetProperty("snapshot", out var snapshotElement))
                {
                    throw new SyncProtocolException(SyncProtocolError.MissingField, "snapshot");
                }
                var snapshot = snapshotElement.Deserialize<SystemSnapshot>(ArgusJson.Options);
                if (snapshot is null)
                {
                    throw new SyncProtocolException(SyncProtocolError.InvalidEncoding);
                }
                return new SyncFrame.Snapshot(snapshot);

            case "ports_list":
                if (!root.TryGetProperty("ports", out var portsElement))
                {
                    throw new SyncProtocolException(SyncProtocolError.MissingField, "ports");
                }
                var ports = portsElement.Deserialize<List<PortEntry>>(ArgusJson.Options);
                if (ports is null)
                {
                    throw new SyncProtocolException(SyncProtocolError.InvalidEncoding);
                }
                return new SyncFrame.PortsList(ports);

            case "stop_request":
                return new SyncFrame.StopRequest(
                    Pid: RequiredInt(root, "pid"),
                    Port: (ushort)RequiredInt(root, "port"));

            case "stop_result":
                if (!root.TryGetProperty("ok", out var okElement) || okElement.ValueKind != JsonValueKind.True &&
                    okElement.ValueKind != JsonValueKind.False)
                {
                    throw new SyncProtocolException(SyncProtocolError.MissingField, "ok");
                }
                return new SyncFrame.StopResult(
                    Ok: okElement.GetBoolean(),
                    Pid: RequiredInt(root, "pid"),
                    Reason: OptionalString(root, "reason"));

            case "error":
                return new SyncFrame.Error(
                    Code: RequiredString(root, "code"),
                    Message: RequiredString(root, "message"));

            default:
                throw new SyncProtocolException(SyncProtocolError.UnknownFrameType, typeElement.GetString());
        }
    }

    public override void Write(
        Utf8JsonWriter writer,
        SyncFrame value,
        JsonSerializerOptions options) =>
        WriteFrame(writer, value, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());

    internal static string EncodeWithTimestamp(SyncFrame frame, long timestampMillis)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream))
        {
            WriteFrame(writer, frame, timestampMillis);
        }
        return Encoding.UTF8.GetString(stream.ToArray());
    }

    internal static void WriteFrame(Utf8JsonWriter writer, SyncFrame frame, long timestampMillis)
    {
        writer.WriteStartObject();
        writer.WriteNumber("v", SyncConstants.ProtocolVersion);
        switch (frame)
        {
            case SyncFrame.Hello hello:
                writer.WriteString("type", "hello");
                writer.WriteNumber("ts", timestampMillis);
                writer.WriteString("platform", hello.Platform);
                writer.WriteString("argus_version", hello.ArgusVersion);
                if (hello.HostName is not null)
                {
                    writer.WriteString("host_name", hello.HostName);
                }
                writer.WriteString("permission", hello.Permission.ToWireValue());
                break;

            case SyncFrame.Snapshot snapshot:
                writer.WriteString("type", "snapshot");
                writer.WriteNumber("ts", timestampMillis);
                writer.WritePropertyName("snapshot");
                writer.WriteRawValue(JsonSerializer.Serialize(snapshot.Snapshot, ArgusJson.Options), skipInputValidation: true);
                break;

            case SyncFrame.PortsList portsList:
                writer.WriteString("type", "ports_list");
                writer.WriteNumber("ts", timestampMillis);
                writer.WritePropertyName("ports");
                writer.WriteRawValue(JsonSerializer.Serialize(portsList.Ports, ArgusJson.Options), skipInputValidation: true);
                break;

            case SyncFrame.StopRequest stopRequest:
                writer.WriteString("type", "stop_request");
                writer.WriteNumber("ts", timestampMillis);
                writer.WriteNumber("pid", stopRequest.Pid);
                writer.WriteNumber("port", stopRequest.Port);
                break;

            case SyncFrame.StopResult stopResult:
                writer.WriteString("type", "stop_result");
                writer.WriteNumber("ts", timestampMillis);
                writer.WriteBoolean("ok", stopResult.Ok);
                writer.WriteNumber("pid", stopResult.Pid);
                if (stopResult.Reason is not null)
                {
                    writer.WriteString("reason", stopResult.Reason);
                }
                break;

            case SyncFrame.Error error:
                writer.WriteString("type", "error");
                writer.WriteNumber("ts", timestampMillis);
                writer.WriteString("code", error.Code);
                writer.WriteString("message", error.Message);
                break;

            default:
                throw new InvalidOperationException($"unknown frame type: {frame.GetType()}");
        }
        writer.WriteEndObject();
    }

    private static string RequiredString(JsonElement root, string name) =>
        root.TryGetProperty(name, out var element) && element.ValueKind == JsonValueKind.String
            ? element.GetString()!
            : throw new SyncProtocolException(SyncProtocolError.MissingField, name);

    private static string? OptionalString(JsonElement root, string name) =>
        root.TryGetProperty(name, out var element) && element.ValueKind == JsonValueKind.String
            ? element.GetString()
            : null;

    private static int RequiredInt(JsonElement root, string name) =>
        root.TryGetProperty(name, out var element) && element.ValueKind == JsonValueKind.Number
            ? element.GetInt32()
            : throw new SyncProtocolException(SyncProtocolError.MissingField, name);
}

public static class SyncCrypto
{
    /// <summary>
    /// Constant-time string comparison for bearer-token validation
    /// (sync-protocol-v1 §5): compares every remaining byte even after a
    /// mismatch, and never short-circuits on length differences observable
    /// through timing. Mirrors macOS <c>TLSIdentitySupport.constantTimeEqual</c>.
    /// </summary>
    public static bool ConstantTimeEquals(string a, string b)
    {
        var left = Encoding.UTF8.GetBytes(a);
        var right = Encoding.UTF8.GetBytes(b);
        return ConstantTimeEquals(left, right);
    }

    public static bool ConstantTimeEquals(byte[] left, byte[] right)
    {
        var maxLength = Math.Max(left.Length, right.Length);
        var diff = (left.Length ^ right.Length) != 0 ? 1 : 0;
        for (var i = 0; i < maxLength; i++)
        {
            var leftByte = (uint)(i < left.Length ? left[i] : 0);
            var rightByte = (uint)(i < right.Length ? right[i] : 0);
            diff |= (int)(leftByte ^ rightByte);
        }
        return diff == 0;
    }

    /// <summary>Cryptographically random 32-byte token, base64url-encoded (no padding).</summary>
    public static string GenerateToken(int byteLength = 32)
    {
        var bytes = RandomNumberGenerator.GetBytes(byteLength);
        return Convert.ToBase64String(bytes)
            .Replace('+', '-')
            .Replace('/', '_')
            .TrimEnd('=');
    }
}
