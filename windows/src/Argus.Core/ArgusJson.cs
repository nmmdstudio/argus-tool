using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Encodings.Web;

namespace Argus.Core;

/// <summary>
/// Shared JSON options for every Argus wire format. Byte-compatible with the
/// macOS ArgusShared encoders: camelCase keys, null fields omitted (Swift's
/// synthesized <c>encodeIfPresent</c>), lowercase enum raw values, and
/// ISO-8601 UTC timestamps ("2026-12-28T12:34:56.789Z").
/// </summary>
public static class ArgusJson
{
    /// <summary>Default serializer options shared by all Argus wire formats.</summary>
    public static readonly JsonSerializerOptions Options = Create();

    public static JsonSerializerOptions Create() =>
        new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
            Converters =
            {
                new JsonStringEnumConverter(JsonNamingPolicy.CamelCase, allowIntegerValues: false),
            },
        };
}
