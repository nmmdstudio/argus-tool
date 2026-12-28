using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Argus.Core.Analytics;

/// <summary>
/// The one and only outbound analytics call Argus ever makes: an
/// active-device heartbeat counting installs by platform
/// (analytics-ping-v1, ARCHITECTURE.md §8). The payload is
/// <c>{ install_id, platform }</c> and **nothing else** — no usage telemetry,
/// no crash dumps, no hardware profiles, no IP addresses. Fire-and-forget:
/// never blocks launch, never surfaces UI errors, never throws.
/// </summary>
public static class ActiveDevicePing
{
    /// <summary>Platforms as spelled in analytics-ping-v1 §2.</summary>
    public enum Platform
    {
        Macos,
        Linux,
        Windows,
        Ios,
        Android,
    }

    /// <summary>Exactly the fields the spec allows — adding anything requires a spec change first.</summary>
    public sealed record Payload(
        [property: JsonPropertyName("install_id")] Guid InstallId,
        [property: JsonPropertyName("platform")] string Platform);

    public static string PlatformToString(Platform platform) => platform switch
    {
        Platform.Macos => "macos",
        Platform.Linux => "linux",
        Platform.Windows => "windows",
        Platform.Ios => "ios",
        Platform.Android => "android",
        _ => throw new ArgumentOutOfRangeException(nameof(platform)),
    };

    /// <summary>Send at most once every 24h (spec §4).</summary>
    public static readonly TimeSpan ThrottleInterval = TimeSpan.FromHours(24);

    /// <summary><c>app_config</c> keys (shared/schema/v1.sql) used for bookkeeping.</summary>
    public const string InstallIdKey = "install_id";
    public const string OptOutKey = "analytics_opt_out";
    public const string LastPingMillisKey = "analytics_last_ping_ms";

    /// <summary>A random UUIDv4 minted once on first launch — never hardware-, MAC-, or account-derived.</summary>
    public static Guid NewInstallId() => Guid.NewGuid();

    /// <summary>Throttle rule: due when never sent, or ≥24h since the last send.</summary>
    public static bool IsDue(DateTimeOffset? lastPingAt, DateTimeOffset now) =>
        lastPingAt is null || now - lastPingAt.Value >= ThrottleInterval;

    /// <summary>The result of a <see cref="SendIfDueAsync"/> attempt; never an exception.</summary>
    public sealed record PingOutcome
    {
        public static readonly PingOutcome SkippedOptOut = new("skipped:opt-out");
        public static readonly PingOutcome SkippedThrottled = new("skipped:throttled");
        public static readonly PingOutcome SkippedNoEndpoint = new("skipped:no-endpoint");

        public static PingOutcome Sent(Guid installId) => new($"sent:{installId}");

        public static PingOutcome Failed(string reason) => new($"failed:{reason}");

        public string Description { get; }

        private PingOutcome(string description) => Description = description;
    }

    private static readonly HttpClient Client = CreateClient();

    private static HttpClient CreateClient()
    {
        var client = new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
        client.DefaultRequestHeaders.ExpectContinue = false;
        return client;
    }

    /// <summary>
    /// Delivers the heartbeat when the spec allows it right now. Never throws.
    /// <list type="number">
    /// <item>Opt-out wins over everything: no ping, not even an install ID minted.</item>
    /// <item>Reuse the persisted install ID, or mint + persist a fresh UUIDv4.</item>
    /// <item>No endpoint configured: the ID above is seeded for later.</item>
    /// <item>Skip when the last success is &lt; 24h old; a negative delta (clock
    /// jumped backwards, spec §4) counts as not-due.</item>
    /// <item>Retry exactly once, immediately, then give up until the next
    /// eligible launch.</item>
    /// </list>
    /// </summary>
    public static async Task<PingOutcome> SendIfDueAsync(
        Uri? endpoint,
        Platform platform,
        DateTimeOffset? now = null,
        Func<string, Task<string?>>? readConfig = null,
        Func<string, string, Task>? writeConfig = null,
        Func<Uri, byte[], Task<int>>? send = null,
        CancellationToken cancellationToken = default)
    {
        readConfig ??= _ => Task.FromResult<string?>(null);
        writeConfig ??= (_, _) => Task.CompletedTask;
        var nowUtc = now ?? DateTimeOffset.UtcNow;

        try
        {
            // 1. Opt-out check — no ping is attempted at all.
            if (await readConfig(OptOutKey) == "true")
            {
                return PingOutcome.SkippedOptOut;
            }

            // 2. Reuse the persisted install ID, or mint + persist a fresh UUIDv4.
            Guid installId;
            var stored = await readConfig(InstallIdKey);
            if (stored is not null && Guid.TryParse(stored, out var parsed))
            {
                installId = parsed;
            }
            else
            {
                installId = NewInstallId();
                await writeConfig(InstallIdKey, installId.ToString());
            }

            // 3. No endpoint configured yet — the ID above is seeded for later.
            if (endpoint is null)
            {
                return PingOutcome.SkippedNoEndpoint;
            }

            // 4. Throttle: skip when the last success is < 24h old; a negative
            //    delta (clock jumped backwards) is not-due (spec §4).
            var nowMs = nowUtc.ToUnixTimeMilliseconds();
            var lastRaw = await readConfig(LastPingMillisKey);
            if (lastRaw is not null && long.TryParse(lastRaw, out var lastMs))
            {
                if (lastMs > nowMs || nowMs - lastMs < (long)ThrottleInterval.TotalMilliseconds)
                {
                    return PingOutcome.SkippedThrottled;
                }
            }

            // 5. The spec-minimal payload — nothing else may be added.
            var payload = new Payload(installId, PlatformToString(platform));
            var body = JsonSerializer.SerializeToUtf8Bytes(payload);

            // 6. Deliver — injected transport in tests, HttpClient in production.
            Task<int> Deliver(Uri url) => send is not null
                ? send(url, body)
                : DefaultSendAsync(url, body, cancellationToken);

            // 7. One immediate retry, then give up until the next eligible launch.
            var lastReason = "unknown delivery failure";
            for (var attempt = 0; attempt < 2; attempt++)
            {
                try
                {
                    var status = await Deliver(endpoint);
                    if (status is >= 200 and <= 299)
                    {
                        // 8. Success — record the attempt time for the throttle.
                        await writeConfig(LastPingMillisKey, nowMs.ToString(System.Globalization.CultureInfo.InvariantCulture));
                        return PingOutcome.Sent(installId);
                    }
                    lastReason = $"HTTP {status}";
                }
                catch (Exception exception) when (exception is not OperationCanceledException)
                {
                    lastReason = exception.Message;
                }
            }
            return PingOutcome.Failed(lastReason);
        }
        catch (Exception exception) when (exception is not OperationCanceledException)
        {
            // The ping must never take the app down with it.
            return PingOutcome.Failed(exception.Message);
        }
    }

    /// <summary>Default fire-and-forget transport: JSON POST, 10s timeout, returns the HTTP status.</summary>
    private static async Task<int> DefaultSendAsync(Uri url, byte[] body, CancellationToken cancellationToken)
    {
        using var content = new ByteArrayContent(body);
        content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json");
        using var response = await Client.PostAsync(url, content, cancellationToken);
        return (int)response.StatusCode;
    }
}
