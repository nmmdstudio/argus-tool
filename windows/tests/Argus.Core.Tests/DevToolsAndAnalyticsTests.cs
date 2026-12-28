using System.Collections.Concurrent;
using Argus.Core.Analytics;
using Argus.Core.DevTools;
using Xunit;

namespace Argus.Core.Tests;

// Pure dev-tools logic (project resolution, ADR-004 termination guards,
// winget/scoop parsers) and the ActiveDevicePing state machine (opt-out,
// throttle, clock-jump, retry). Process execution and the HTTP transport
// are injected fakes — no real `winget`/`scoop` runs, no network calls.

public sealed class DevToolsAndAnalyticsTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);
    private static readonly Uri Endpoint = new("https://ping.example.com/v1/ping");

    // MARK: - PortMonitor.ResolveProjectName

    /// <summary>Marker probe that normalizes separators so tests pass on any OS.</summary>
    private static Func<string, bool> Markers(params string[] unixPaths)
    {
        var set = new HashSet<string>(unixPaths, StringComparer.Ordinal);
        return path => set.Contains(path.Replace('\\', '/'));
    }

    [Fact]
    public void ResolveProjectNameFindsNearestMarkerAndReturnsDirectoryBasename()
    {
        var exists = Markers("/repo/argus-tool/.git", "/repo/argus-tool/package.json");
        Assert.Equal("argus-tool", PortMonitor.ResolveProjectName(
            "/repo/argus-tool", fileExists: exists, homeDirectory: "/home/user"));
        Assert.Equal("argus-tool", PortMonitor.ResolveProjectName(
            "/repo/argus-tool/Backend/Api", fileExists: exists, homeDirectory: "/home/user"));
    }

    [Fact]
    public void ResolveProjectNameWalksAllMarkersUpToMaxDepth()
    {
        Assert.Equal("rustsvc", PortMonitor.ResolveProjectName(
            "/work/rustsvc/src/bin",
            fileExists: Markers("/work/rustsvc/Cargo.toml"), homeDirectory: "/home/user"));
        // pyproject.toml and Package.swift are markers too.
        Assert.Equal("pyapp", PortMonitor.ResolveProjectName(
            "/work/pyapp",
            fileExists: Markers("/work/pyapp/pyproject.toml"), homeDirectory: "/home/user"));
        Assert.Equal("swiftlib", PortMonitor.ResolveProjectName(
            "/work/swiftlib/Sources",
            fileExists: Markers("/work/swiftlib/Package.swift"), homeDirectory: "/home/user"));
    }

    [Fact]
    public void ResolveProjectNameStopsAtHomeAndDepthLimit()
    {
        // maxDepth 1 never reaches the marker three levels up.
        Assert.Null(PortMonitor.ResolveProjectName(
            "/repo/app/backend", maxDepth: 1,
            fileExists: Markers("/repo/app/.git"), homeDirectory: "/home/user"));
        // The walk stops at the user's home directory.
        Assert.Null(PortMonitor.ResolveProjectName(
            "/home/user/Documents", fileExists: _ => false, homeDirectory: "/home/user"));
        Assert.Null(PortMonitor.ResolveProjectName("", fileExists: _ => false));
    }

    // MARK: - PortMonitor.EvaluateTermination (ADR-004)

    public static TheoryData<int, string, bool, int, Type> TerminationCases => new()
    {
        // pid, processName, isCurrentUser, selfPid, expected decision type
        { 0, "Idle", true, 999, typeof(TerminationDecision.Blocked) },          // PID <= 4
        { 4, "System", true, 999, typeof(TerminationDecision.Blocked) },        // System
        { 999, "node", true, 999, typeof(TerminationDecision.Blocked) },         // self
        { 800, "node", false, 999, typeof(TerminationDecision.Blocked) },        // another user
        { 500, "explorer", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 501, "csrss", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 502, "wininit", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 503, "services", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 504, "lsass", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 505, "smss", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 506, "dwm", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 507, "svchost", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 508, "Argus.App", true, 999, typeof(TerminationDecision.RequiresConfirmation) },
        { 509, "System", true, 999, typeof(TerminationDecision.RequiresConfirmation) }, // case-insensitive set
        { 600, "node", true, 999, typeof(TerminationDecision.Allowed) },
        { 601, "python", true, 999, typeof(TerminationDecision.Allowed) },
    };

    [Theory]
    [MemberData(nameof(TerminationCases))]
    public void EvaluateTerminationAppliesAdr004Rules(
        int pid, string processName, bool isCurrentUser, int selfPid, Type expected)
    {
        var decision = PortMonitor.EvaluateTermination(pid, processName, isCurrentUser, selfPid);
        Assert.IsType(expected, decision);
    }

    [Fact]
    public void EvaluateTerminationExplainsWhyItBlocked()
    {
        var decision = PortMonitor.EvaluateTermination(4, "System", isCurrentUser: true, selfPid: 999);
        var blocked = Assert.IsType<TerminationDecision.Blocked>(decision);
        Assert.Contains("4", blocked.Reason);

        var confirmation = Assert.IsType<TerminationDecision.RequiresConfirmation>(
            PortMonitor.EvaluateTermination(500, "explorer", isCurrentUser: true, selfPid: 999));
        Assert.Contains("explorer", confirmation.Reason);
    }

    // MARK: - PackageUpdateChecker parsers

    [Fact]
    public void ParseWingetOutputSlicesFixedWidthColumns()
    {
        const string stdout = """
            Name                Id                    Version    Available   Source
            -----------------------------------------------------------------------
            Git                 Git.Git               2.47.0     2.48.0      winget
            Microsoft Edge      Microsoft.Edge        130.0.1    131.0.1     msstore
            Python 3.12         Python.Python.3.12    Unknown    3.13.0      winget
            """;
        var packages = PackageUpdateChecker.ParseWingetOutput(stdout);

        Assert.Equal(3, packages.Count);
        Assert.All(packages, package => Assert.False(package.IsScoop));

        var git = packages[0];
        Assert.Equal("Git", git.Name);
        Assert.Equal("2.47.0", git.InstalledVersion);
        Assert.Equal("2.48.0", git.CurrentVersion);
        Assert.Equal("winget:Git", git.Id);

        var edge = packages[1];
        Assert.Equal("Microsoft Edge", edge.Name);
        Assert.Equal("131.0.1", edge.CurrentVersion);

        var python = packages[2];
        Assert.Equal("Unknown", python.InstalledVersion);
        Assert.Equal("3.13.0", python.CurrentVersion);
    }

    [Fact]
    public void ParseWingetOutputHandlesNoUpgradesAndNoise()
    {
        Assert.Empty(PackageUpdateChecker.ParseWingetOutput("No available upgrades found."));
        Assert.Empty(PackageUpdateChecker.ParseWingetOutput(""));

        const string withPreamble = """
            The following packages have an upgrade available:
            Name      Id     Version  Available  Source
            -----------------------------------------------------------
            wget      wget   1.21.4   1.25.0     winget
            3 upgrades available.
            """;
        var packages = PackageUpdateChecker.ParseWingetOutput(withPreamble);
        var package = Assert.Single(packages);
        Assert.Equal("wget", package.Name);
        Assert.Equal("1.21.4", package.InstalledVersion);
        Assert.Equal("1.25.0", package.CurrentVersion);
    }

    [Fact]
    public void ParseScoopOutputReadsTheUpdatesTable()
    {
        const string stdout = """
            Updates are available for:
            Name       Installed    Latest     Info
            -------    ---------    ------     ----
            git        2.47.0       2.48.0
            nodejs     20.11.0      22.3.0
            """;
        var packages = PackageUpdateChecker.ParseScoopOutput(stdout);

        Assert.Equal(2, packages.Count);
        Assert.All(packages, package => Assert.True(package.IsScoop));

        Assert.Equal("git", packages[0].Name);
        Assert.Equal("2.47.0", packages[0].InstalledVersion);
        Assert.Equal("2.48.0", packages[0].CurrentVersion);
        Assert.Equal("scoop:git", packages[0].Id);

        Assert.Equal("nodejs", packages[1].Name);
        Assert.Equal("22.3.0", packages[1].CurrentVersion);
    }

    [Fact]
    public void ParseScoopOutputHandlesOkAndMissingSections()
    {
        Assert.Empty(PackageUpdateChecker.ParseScoopOutput("Everything is ok!"));
        Assert.Empty(PackageUpdateChecker.ParseScoopOutput("Updates are available for:"));
        Assert.Empty(PackageUpdateChecker.ParseScoopOutput(""));
    }

    // MARK: - ActiveDevicePing.SendIfDueAsync

    /// <summary>Thread-safe in-memory app_config fake with a write journal.</summary>
    private sealed class ConfigStore
    {
        private readonly ConcurrentDictionary<string, string> _values = new();
        public List<(string Key, string Value)> Writes { get; } = [];

        public Task<string?> Read(string key) =>
            Task.FromResult(_values.TryGetValue(key, out var value) ? value : null);

        public Task Write(string key, string value)
        {
            Writes.Add((key, value));
            _values[key] = value;
            return Task.CompletedTask;
        }
    }

    private static Func<Uri, byte[], Task<int>> StatusTransport(params int[] statuses)
    {
        var calls = 0;
        return (_, _) => Task.FromResult(statuses[Math.Min(calls++, statuses.Length - 1)]);
    }

    [Fact]
    public async Task SendIfDueOptOutSkipsWithoutMintingAnInstallId()
    {
        var store = new ConfigStore();
        await store.Write(ActiveDevicePing.OptOutKey, "true");

        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now,
            readConfig: store.Read, writeConfig: store.Write,
            send: (_, _) => Task.FromResult(204));

        Assert.Equal(ActiveDevicePing.PingOutcome.SkippedOptOut, outcome);
        Assert.DoesNotContain(store.Writes, write => write.Key == ActiveDevicePing.InstallIdKey);
    }

    [Fact]
    public async Task SendIfDueSeedsInstallIdEvenWithoutEndpoint()
    {
        var store = new ConfigStore();
        var outcome = await ActiveDevicePing.SendIfDueAsync(
            endpoint: null, platform: ActiveDevicePing.Platform.Windows,
            now: Now, readConfig: store.Read, writeConfig: store.Write,
            send: (_, _) => Task.FromResult(204));

        Assert.Equal(ActiveDevicePing.PingOutcome.SkippedNoEndpoint, outcome);
        Assert.Contains(store.Writes, write =>
            write.Key == ActiveDevicePing.InstallIdKey &&
            Guid.TryParse(write.Value, out var id) && id != Guid.Empty);
    }

    [Fact]
    public async Task SendIfDueThrottlesWithin24h()
    {
        var store = new ConfigStore();
        var lastPing = Now.AddHours(-23); // < 24h ago
        await store.Write(ActiveDevicePing.LastPingMillisKey, lastPing.ToUnixTimeMilliseconds().ToString());

        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now, readConfig: store.Read, writeConfig: store.Write,
            send: (_, _) => Task.FromResult(204));

        Assert.Equal(ActiveDevicePing.PingOutcome.SkippedThrottled, outcome);
    }

    [Fact]
    public async Task SendIfDueTreatsBackwardsClockJumpsAsNotDue()
    {
        var store = new ConfigStore();
        // The last ping is 30 minutes in the FUTURE relative to `now` (clock jumped back).
        await store.Write(ActiveDevicePing.LastPingMillisKey, Now.AddMinutes(30).ToUnixTimeMilliseconds().ToString());

        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now, readConfig: store.Read, writeConfig: store.Write,
            send: (_, _) => Task.FromResult(204));

        Assert.Equal(ActiveDevicePing.PingOutcome.SkippedThrottled, outcome);
    }

    [Fact]
    public async Task SendIfDueSendsExactlyOnceAndRecordsThePingTime()
    {
        var store = new ConfigStore();
        var sendCalls = 0;

        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now, readConfig: store.Read, writeConfig: store.Write,
            send: (_, _) =>
            {
                sendCalls++;
                return Task.FromResult(204);
            });

        Assert.StartsWith("sent:", outcome.Description, StringComparison.Ordinal);
        Assert.Equal(1, sendCalls);
        Assert.Contains(store.Writes, write =>
            write.Key == ActiveDevicePing.LastPingMillisKey &&
            write.Value == Now.ToUnixTimeMilliseconds().ToString());
        // A second attempt immediately after is throttled.
        Assert.Equal(
            ActiveDevicePing.PingOutcome.SkippedThrottled,
            await ActiveDevicePing.SendIfDueAsync(
                Endpoint, ActiveDevicePing.Platform.Windows,
                now: Now.AddMinutes(1), readConfig: store.Read, writeConfig: store.Write,
                send: (_, _) => Task.FromResult(204)));
    }

    [Fact]
    public async Task SendIfDueRetriesExactlyOnceThenFailsSilently()
    {
        var store = new ConfigStore();
        var sendCalls = 0;
        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now, readConfig: store.Read, writeConfig: store.Write,
            send: (_, _) =>
            {
                sendCalls++;
                return Task.FromException<int>(new HttpRequestException("network down"));
            });

        Assert.Equal(
            ActiveDevicePing.PingOutcome.Failed("network down").Description,
            outcome.Description);
        // One attempt + exactly one immediate retry (spec §6).
        Assert.Equal(2, sendCalls);
        Assert.DoesNotContain(store.Writes, write => write.Key == ActiveDevicePing.LastPingMillisKey);
    }

    [Fact]
    public async Task SendIfDueRetriesNonSuccessStatusOnce()
    {
        var store = new ConfigStore();
        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now, readConfig: store.Read, writeConfig: store.Write,
            send: StatusTransport(503, 204)); // first 503, retry succeeds

        Assert.Equal(ActiveDevicePing.PingOutcome.Sent, outcome);
    }

    [Fact]
    public async Task SendIfDueNeverThrows()
    {
        var store = new ConfigStore();
        var outcome = await ActiveDevicePing.SendIfDueAsync(
            Endpoint, ActiveDevicePing.Platform.Windows,
            now: Now,
            readConfig: _ => throw new InvalidOperationException("store exploded"),
            writeConfig: (_, _) => Task.CompletedTask,
            send: (_, _) => Task.FromResult(204));
        Assert.StartsWith("failed:", outcome.Description, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void PayloadCarriesExactlyTheSpecFields()
    {
        var installId = Guid.NewGuid();
        var payload = new ActiveDevicePing.Payload(installId, "windows");
        var json = System.Text.Json.JsonSerializer.Serialize(
            payload, Argus.Core.ArgusJson.Options);
        using var document = System.Text.Json.JsonDocument.Parse(json);
        Assert.Equal(2, document.RootElement.EnumerateObject().Count());
        Assert.Equal(installId.ToString(), document.RootElement.GetProperty("install_id").GetString());
        Assert.Equal("windows", document.RootElement.GetProperty("platform").GetString());
    }

    [Fact]
    public void IsDueMatchesThe24hThrottleRule()
    {
        Assert.True(ActiveDevicePing.IsDue(null, Now));
        Assert.True(ActiveDevicePing.IsDue(Now.AddHours(-24), Now));
        Assert.False(ActiveDevicePing.IsDue(Now.AddHours(-24).AddSeconds(1), Now));
    }
}
