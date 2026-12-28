using System.Text.Json;
using Argus.Core.Models;
using Argus.Core.Sync;
using Xunit;

namespace Argus.Core.Tests;

// sync-v1 protocol codec (PairingPayload, every SyncFrame variant),
// LAN/Tailscale address ordering, and constant-time token comparison.

public sealed class SyncAndAddressTests
{
    private static readonly DateTimeOffset Base = new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);

    private static SystemSnapshot SampleSnapshot() => new(
        Timestamp: Base,
        Cpu: new CpuMetrics(42.5),
        Memory: new MemoryMetrics(34_359_738_368, 8_589_934_592, MemoryPressure.Nominal),
        Network: new NetworkThroughput(1_500, 300),
        Gpu: new GpuMetrics(10.0),
        Brightness: new DisplayBrightness(0.8));

    // MARK: - SyncConstants

    [Fact]
    public void ConstantsMatchTheSpec()
    {
        Assert.Equal(1, SyncConstants.ProtocolVersion);
        Assert.Equal((ushort)48291, SyncConstants.DefaultPort);
        Assert.Equal("_argus._tcp", SyncConstants.BonjourServiceType);
        Assert.Equal("/argus/v1", SyncConstants.WebSocketPath);
    }

    // MARK: - PairingPayload

    [Fact]
    public void PairingPayloadEncodeIsCompactAndSorted()
    {
        var payload = PairingPayload.Create(
            hosts: ["192.168.1.42", "100.88.12.5"],
            fingerprint: "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789",
            token: "quszvYj3xT8s5ZG2WkQKqP8mN1b7Rt0AeF6dC4uHlJk",
            permission: SyncPermission.ReadOnly,
            port: 48291,
            name: "DevBox");

        var json = payload.EncodeCompactJson();
        Assert.DoesNotContain(" ", json);

        // Keys in sorted order: fp, hosts, name, perm, port, tok, v.
        var keys = JsonDocument.Parse(json).RootElement.EnumerateObject().Select(property => property.Name).ToArray();
        Assert.Equal(new[] { "fp", "hosts", "name", "perm", "port", "tok", "v" }, keys);
        Assert.Equal("ro", JsonDocument.Parse(json).RootElement.GetProperty("perm").GetString());
        Assert.Equal("abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789", payload.Fp);
    }

    [Fact]
    public void PairingPayloadRoundTrips()
    {
        var payload = PairingPayload.Create(
            hosts: ["192.168.1.42", "100.88.12.5"],
            fingerprint: "AA BB CC", // any string; lowercased on create
            token: "tok-12345678901234567890123456789012",
            permission: SyncPermission.ReadWrite,
            port: 50000,
            name: "Jeremi's Studio");

        var decoded = PairingPayload.Decode(payload.EncodeCompactJson());
        Assert.Equal(payload.V, decoded.V);
        Assert.Equal(payload.Hosts, decoded.Hosts);
        Assert.Equal(payload.Port, decoded.Port);
        Assert.Equal(payload.Fp.ToLowerInvariant(), decoded.Fp);
        Assert.Equal(payload.Tok, decoded.Tok);
        Assert.Equal(SyncPermission.ReadWrite, decoded.Perm);
        Assert.Equal(payload.Name, decoded.Name);
    }

    [Theory]
    [InlineData("{\"v\":2,\"hosts\":[\"1.2.3.4\"],\"port\":48291,\"fp\":\"f\",\"tok\":\"t\",\"perm\":\"ro\"}")]
    public void PairingPayloadRejectsUnsupportedVersion(string json)
    {
        var exception = Assert.Throws<SyncProtocolException>(() => PairingPayload.Decode(json));
        Assert.Equal(SyncProtocolError.UnsupportedVersion, exception.Kind);
    }

    [Fact]
    public void PairingPayloadRejectsMissingHosts()
    {
        var exception = Assert.Throws<SyncProtocolException>(() =>
            PairingPayload.Decode(
                "{\"v\":1,\"hosts\":[],\"port\":48291,\"fp\":\"f\",\"tok\":\"t\",\"perm\":\"ro\"}"));
        Assert.Equal(SyncProtocolError.MissingHosts, exception.Kind);
    }

    [Fact]
    public void PairingPayloadRejectsMalformedJson()
    {
        Assert.Equal(
            SyncProtocolError.InvalidEncoding,
            Assert.Throws<SyncProtocolException>(() => PairingPayload.Decode("not json")).Kind);
    }

    [Fact]
    public void PairedHostFallsBackToAddressThenDefaultName()
    {
        var payload = PairingPayload.Create(
            hosts: ["10.0.0.7"],
            fingerprint: "fp",
            token: "token");
        Assert.Equal("10.0.0.7", PairedHost.FromPayload(payload).Name);
        Assert.Equal("Studio", PairedHost.FromPayload(payload, fallbackName: "Studio").Name);
        // Empty host list falls through to the fixed default.
        Assert.Equal("Argus Host", PairedHost.FromPayload(PairingPayload.Create([], "fp", "t")).Name);
    }

    // MARK: - SyncFrame round-trips

    [Fact]
    public void HelloFrameRoundTrips()
    {
        var frame = new SyncFrame.Hello(
            Platform: "windows", ArgusVersion: "0.1.0", HostName: "DEVBOX", Permission: SyncPermission.ReadWrite);
        var json = frame.EncodeToJsonWithTimestamp(Base.ToUnixTimeMilliseconds());
        var root = JsonDocument.Parse(json).RootElement;
        Assert.Equal(1, root.GetProperty("v").GetInt32());
        Assert.Equal("hello", root.GetProperty("type").GetString());
        Assert.Equal(Base.ToUnixTimeMilliseconds(), root.GetProperty("ts").GetInt64());
        Assert.Equal("windows", root.GetProperty("platform").GetString());
        Assert.Equal("0.1.0", root.GetProperty("argus_version").GetString());
        Assert.Equal("DEVBOX", root.GetProperty("host_name").GetString());
        Assert.Equal("rw", root.GetProperty("permission").GetString());

        var decoded = SyncFrame.DecodeFromJson(json);
        var hello = Assert.IsType<SyncFrame.Hello>(decoded);
        Assert.Equal(frame, hello);
    }

    [Fact]
    public void SnapshotFrameRoundTripsWithCamelCaseSnapshotKeys()
    {
        var frame = new SyncFrame.Snapshot(SampleSnapshot());
        var json = frame.EncodeToJsonWithTimestamp(Base.ToUnixTimeMilliseconds());
        var root = JsonDocument.Parse(json).RootElement;
        Assert.Equal("snapshot", root.GetProperty("type").GetString());

        var snapshot = root.GetProperty("snapshot");
        Assert.Equal("2026-12-28T12:00:00Z", snapshot.GetProperty("timestamp").GetString());
        Assert.Equal(42.5, snapshot.GetProperty("cpu").GetProperty("usagePercent").GetDouble());
        Assert.Equal(34359738368, snapshot.GetProperty("memory").GetProperty("totalBytes").GetInt64());
        Assert.Equal("nominal", snapshot.GetProperty("memory").GetProperty("pressure").GetString());
        // Optional absent domains are omitted entirely (Swift encodeIfPresent parity).
        Assert.False(snapshot.TryGetProperty("npu", out _));
        Assert.False(snapshot.TryGetProperty("thermal", out _));

        var decoded = SyncFrame.DecodeFromJson(json);
        var snapshotFrame = Assert.IsType<SyncFrame.Snapshot>(decoded);
        Assert.Equal(frame.Snapshot, snapshotFrame.Snapshot);
    }

    [Fact]
    public void PortsListFrameRoundTrips()
    {
        var frame = new SyncFrame.PortsList(
        [
            new PortEntry(3000, PortTransport.Tcp, 1234, "node", "argus-tool"),
            new PortEntry(53, PortTransport.Udp, 4, "svchost"),
        ]);
        var json = frame.EncodeToJsonWithTimestamp(Base.ToUnixTimeMilliseconds());
        var root = JsonDocument.Parse(json).RootElement;
        Assert.Equal("ports_list", root.GetProperty("type").GetString());
        // The computed Id is intentionally not part of the wire format.
        var firstPort = root.GetProperty("ports")[0];
        Assert.False(firstPort.TryGetProperty("id", out _));
        Assert.Equal(3000, firstPort.GetProperty("port").GetInt32());
        Assert.Equal("tcp", firstPort.GetProperty("transport").GetString());
        Assert.Equal(1234, firstPort.GetProperty("pid").GetInt32());
        Assert.Equal("node", firstPort.GetProperty("processName").GetString());
        Assert.Equal("argus-tool", firstPort.GetProperty("project").GetString());
        Assert.False(root.GetProperty("ports")[1].TryGetProperty("project", out _));

        var decoded = SyncFrame.DecodeFromJson(json);
        var portsFrame = Assert.IsType<SyncFrame.PortsList>(decoded);
        Assert.Equal(frame, portsFrame);
    }

    [Fact]
    public void StopRequestStopResultAndErrorFramesRoundTrip()
    {
        var request = new SyncFrame.StopRequest(Pid: 4321, Port: 3000);
        var requestJson = request.EncodeToJsonWithTimestamp(1_700_000_000_000);
        var root = JsonDocument.Parse(requestJson).RootElement;
        Assert.Equal("stop_request", root.GetProperty("type").GetString());
        Assert.Equal(4321, root.GetProperty("pid").GetInt32());
        Assert.Equal(3000, root.GetProperty("port").GetInt32());
        Assert.Equal(request, SyncFrame.DecodeFromJson(requestJson));

        var result = new SyncFrame.StopResult(Ok: false, Pid: 4321, Reason: "Read-only pairing");
        var resultJson = result.EncodeToJsonWithTimestamp(1_700_000_000_000);
        Assert.Equal(result, SyncFrame.DecodeFromJson(resultJson));

        var okResult = new SyncFrame.StopResult(Ok: true, Pid: 99, Reason: null);
        var okJson = okResult.EncodeToJsonWithTimestamp(1_700_000_000_000);
        // Null reason is omitted (encodeIfPresent parity).
        Assert.False(JsonDocument.Parse(okJson).RootElement.TryGetProperty("reason", out _));
        Assert.Equal(okResult, SyncFrame.DecodeFromJson(okJson));

        var error = new SyncFrame.Error(Code: "forbidden", Message: "bad scope");
        var errorJson = error.EncodeToJsonWithTimestamp(1_700_000_000_000);
        Assert.Equal(error, SyncFrame.DecodeFromJson(errorJson));
    }

    [Fact]
    public void FramesRejectVersionMismatchAndUnknownTypes()
    {
        var unsupported = Assert.Throws<SyncProtocolException>(() =>
            SyncFrame.DecodeFromJson(
                "{\"v\":9,\"type\":\"hello\",\"platform\":\"windows\",\"argus_version\":\"0.1.0\",\"permission\":\"ro\"}"));
        Assert.Equal(SyncProtocolError.UnsupportedVersion, unsupported.Kind);

        var unknown = Assert.Throws<SyncProtocolException>(() =>
            SyncFrame.DecodeFromJson(
                "{\"v\":1,\"type\":\"delete_everything\",\"ts\":0}"));
        Assert.Equal(SyncProtocolError.UnknownFrameType, unknown.Kind);

        var missing = Assert.Throws<SyncProtocolException>(() =>
            SyncFrame.DecodeFromJson(
                "{\"v\":1,\"type\":\"hello\",\"platform\":\"windows\",\"permission\":\"ro\"}"));
        Assert.Equal(SyncProtocolError.MissingField, missing.Kind);
    }

    // MARK: - NetworkAddressDetector

    [Fact]
    public void ClassifyAndOrderPutsPrimaryLanBeforeTailscale()
    {
        var ordered = NetworkAddressDetector.ClassifyAndOrder(
        [
            ("Tailscale", "100.88.12.5"),
            ("Ethernet", "192.168.1.42"),
            ("Wi-Fi", "10.0.0.7"),
            ("vEthernet (WSL)", "172.30.16.1"),
        ]);
        Assert.Equal(
            ["192.168.1.42", "10.0.0.7", "172.30.16.1", "100.88.12.5"],
            ordered);
    }

    [Fact]
    public void ClassifyAndOrderSkipsLoopbackLinkLocalAndDuplicates()
    {
        var ordered = NetworkAddressDetector.ClassifyAndOrder(
        [
            ("Loopback Pseudo-Interface 1", "127.0.0.1"),
            ("Ethernet", "169.254.10.20"),   // link-local: skipped
            ("Ethernet", "192.168.1.42"),
            ("Ethernet 2", "192.168.1.42"), // duplicate address: dropped
            ("Cellular", "203.0.113.9"),    // other routable: last
        ]);
        Assert.Equal(["192.168.1.42", "203.0.113.9"], ordered);
    }

    [Theory]
    [InlineData("100.64.0.1", true)]
    [InlineData("100.127.255.254", true)]
    [InlineData("100.63.255.254", false)]
    [InlineData("100.128.0.1", false)]
    [InlineData("192.168.1.1", false)]
    [InlineData("not-an-ip", false)]
    public void IsTailscaleIpv4RecognizesTheCgnatRange(string address, bool expected) =>
        Assert.Equal(expected, NetworkAddressDetector.IsTailscaleIpv4(address));

    [Fact]
    public void CandidateHostAddressesNeverThrowsOffPlatform()
    {
        // Runs on any OS: returns a list (possibly empty) without throwing.
        Assert.NotNull(NetworkAddressDetector.CandidateHostAddresses());
    }

    // MARK: - Constant-time comparison

    [Fact]
    public void ConstantTimeEqualsMatchesIdenticalStrings()
    {
        Assert.True(SyncCrypto.ConstantTimeEquals("token-abc", "token-abc"));
        Assert.False(SyncCrypto.ConstantTimeEquals("token-abc", "token-abd"));
        Assert.False(SyncCrypto.ConstantTimeEquals("token-abc", "token-abc-more"));
        Assert.False(SyncCrypto.ConstantTimeEquals("", "a"));
        Assert.True(SyncCrypto.ConstantTimeEquals("", ""));
    }

    [Fact]
    public void ConstantTimeEqualsWorksOverRawBytes()
    {
        Assert.True(SyncCrypto.ConstantTimeEquals(
            Convert.FromHexString("deadbeef"),
            Convert.FromHexString("deadbeef")));
        Assert.False(SyncCrypto.ConstantTimeEquals(
            Convert.FromHexString("deadbeef"),
            Convert.FromHexString("deadbee0")));
    }

    [Fact]
    public void GeneratedTokensAreBase64UrlAndSufficientlyLong()
    {
        for (var i = 0; i < 32; i++)
        {
            var token = SyncCrypto.GenerateToken();
            Assert.True(token.Length >= 32, $"token too short: {token.Length}");
            Assert.Matches("^[A-Za-z0-9_-]+$", token);
            Assert.DoesNotContain('+', token);
            Assert.DoesNotContain('/', token);
            Assert.DoesNotContain('=', token);
        }
    }
}
