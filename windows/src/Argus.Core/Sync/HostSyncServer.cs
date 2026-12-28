using System.Diagnostics;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Argus.Core.DevTools;
using Argus.Core.Models;

namespace Argus.Core.Sync;

public enum HostSyncServerError
{
    IdentityGenerationFailed,
    ListenerFailed,
    InvalidPort,
}

public sealed class HostSyncServerException : Exception
{
    public HostSyncServerError Kind { get; }

    public HostSyncServerException(HostSyncServerError kind, string message) : base(message) =>
        Kind = kind;
}

/// <summary>
/// Embedded TLS WebSocket host implementing sync-v1 Host Mode
/// (<c>wss://&lt;host&gt;:48291/argus/v1</c>): a raw <see cref="TcpListener"/>
/// wrapped in <see cref="SslStream"/> with a self-signed RSA 2048 identity
/// (cached as <c>host-identity.pfx</c>), a manual HTTP Upgrade handshake with
/// constant-time <c>Authorization: Bearer</c> validation, and the six
/// sync-v1 frames. Mirrors macOS <c>HostSyncServer</c>.
/// </summary>
public sealed class HostSyncServer : IAsyncDisposable
{
    private const string IdentityFileName = "host-identity.pfx";
    private const string TokenFileName = "host-token";
    private const string IdentityPassphrase = "argus-local-identity";
    private const string WebSocketMagic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    private const int MaxHandshakeBytes = 16 * 1024;

    private readonly ushort _requestedPort;
    private readonly string _storageDirectory;
    private readonly string _hostDisplayName;
    private readonly PortMonitor _portMonitor;

    private readonly Dictionary<Guid, ConnectedViewer> _activeConnections = new();
    private readonly object _connectionsLock = new();

    private TcpListener? _listener;
    private CancellationTokenSource? _acceptCancellation;
    private X509Certificate2? _certificate;
    private string _currentFingerprint = string.Empty;
    private string _currentToken = string.Empty;
    private volatile bool _allowRemoteStop;
    private ushort _actualPort;
    private IReadOnlyList<string> _cachedCandidateHosts = [];
    private bool _disposed;

    public HostSyncServer(
        ushort port = SyncConstants.DefaultPort,
        string? storageDirectory = null,
        string? hostDisplayName = null,
        PortMonitor? portMonitor = null)
    {
        if (port != 0 && (port < 1024 || port > 65535))
        {
            throw new HostSyncServerException(HostSyncServerError.InvalidPort, $"invalid port: {port}");
        }
        _requestedPort = port;
        _storageDirectory = storageDirectory ?? DefaultStorageDirectory();
        _hostDisplayName = hostDisplayName ?? SafeHostName();
        _portMonitor = portMonitor ?? new PortMonitor();
    }

    // MARK: Introspection

    public bool IsRunning => _listener is not null;

    public ushort ListeningPort => _actualPort > 0 ? _actualPort : _requestedPort;

    public int ConnectedViewerCount
    {
        get { lock (_connectionsLock) return _activeConnections.Count; }
    }

    public bool AllowRemoteStop => _allowRemoteStop;

    /// <summary>Candidate host addresses for the QR payload (primary LAN before Tailscale).</summary>
    public IReadOnlyList<string> CandidateHosts =>
        _cachedCandidateHosts.Count > 0 ? _cachedCandidateHosts : NetworkAddressDetector.CandidateHostAddresses();

    public void SetAllowRemoteStop(bool allowed) => _allowRemoteStop = allowed;

    public static string DefaultStorageDirectory()
    {
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (string.IsNullOrEmpty(localAppData))
        {
            localAppData = Path.GetTempPath();
        }
        return Path.Combine(localAppData, "Argus");
    }

    private static string SafeHostName() =>
        Environment.MachineName is { Length: > 0 } name ? name : "Argus Host";

    // MARK: Lifecycle

    /// <summary>
    /// Starts the TLS WebSocket listener. On Windows there is no bundled mDNS
    /// advertiser (no SDK — sync-protocol-v1 §2); viewers pair via the QR
    /// payload's LAN/Tailscale addresses or manual entry.
    /// </summary>
    public async Task StartAsync(CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (_listener is not null) return;

        _certificate = await LoadOrCreateIdentityAsync();
        _currentFingerprint = Sha256HexFingerprint(_certificate);
        _currentToken = await LoadOrCreateTokenAsync();
        _cachedCandidateHosts = NetworkAddressDetector.CandidateHostAddresses();

        var listener = new TcpListener(IPAddress.IPv6Any, _requestedPort);
        listener.Server.DualMode = true;
        listener.Start();
        _listener = listener;
        _acceptCancellation = new CancellationTokenSource();
        _actualPort = (ushort)((IPEndPoint)listener.LocalEndpoint).Port;

        _ = AcceptLoopAsync(listener, _acceptCancellation.Token);
    }

    public async Task StopAsync()
    {
        _acceptCancellation?.Cancel();
        var listener = _listener;
        _listener = null;
        _actualPort = 0;
        if (listener is not null)
        {
            listener.Stop();
        }
        await CloseAllConnectionsAsync();
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        await StopAsync();
        _acceptCancellation?.Dispose();
        _certificate?.Dispose();
    }

    // MARK: Pairing

    /// <summary>The QR pairing payload for the current identity + token, or null before <see cref="StartAsync"/>.</summary>
    public PairingPayload? GetPairingPayload()
    {
        if (_certificate is null || _currentFingerprint.Length == 0 || _currentToken.Length == 0)
        {
            return null;
        }
        var hosts = CandidateHosts;
        return PairingPayload.Create(
            hosts: hosts.Count > 0 ? hosts : ["127.0.0.1"],
            fingerprint: _currentFingerprint,
            token: _currentToken,
            permission: _allowRemoteStop ? SyncPermission.ReadWrite : SyncPermission.ReadOnly,
            port: ListeningPort,
            name: _hostDisplayName);
    }

    /// <summary>Generates and persists a fresh bearer token (revoking prior pairings) and disconnects viewers.</summary>
    public async Task<PairingPayload?> RotateTokenAsync()
    {
        Directory.CreateDirectory(_storageDirectory);
        var tokenPath = Path.Combine(_storageDirectory, TokenFileName);
        _currentToken = SyncCrypto.GenerateToken();
        await File.WriteAllTextAsync(tokenPath, _currentToken);
        await CloseAllConnectionsAsync();
        return GetPairingPayload();
    }

    // MARK: Broadcast

    public void BroadcastSnapshot(SystemSnapshot snapshot) => Broadcast(new SyncFrame.Snapshot(snapshot));

    public void BroadcastPorts(IReadOnlyList<PortEntry> ports) => Broadcast(new SyncFrame.PortsList(ports));

    private void Broadcast(SyncFrame frame)
    {
        var payload = Encoding.UTF8.GetBytes(frame.EncodeToJson());
        lock (_connectionsLock)
        {
            foreach (var viewer in _activeConnections.Values)
            {
                _ = viewer.SendAsync(payload);
            }
        }
    }

    // MARK: Identity + token persistence

    private async Task<X509Certificate2> LoadOrCreateIdentityAsync()
    {
        Directory.CreateDirectory(_storageDirectory);
        var pfxPath = Path.Combine(_storageDirectory, IdentityFileName);
        if (File.Exists(pfxPath))
        {
            var existing = X509CertificateLoader.LoadPkcs12FromFile(
                pfxPath, IdentityPassphrase, X509KeyStorageFlags.DefaultKeySet);
            if (existing.HasPrivateKey && DateTime.UtcNow < existing.NotAfter)
            {
                return existing;
            }
        }

        try
        {
            using var rsa = RSA.Create(2048);
            var request = new CertificateRequest(
                "CN=argus-host", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            var notBefore = DateTimeOffset.UtcNow.AddDays(-1);
            var notAfter = DateTimeOffset.UtcNow.AddDays(3650);
            using var certificate = request.CreateSelfSigned(notBefore, notAfter);
            var pfx = certificate.Export(X509ContentType.Pfx, IdentityPassphrase);
            await File.WriteAllBytesAsync(pfxPath, pfx);
            return X509CertificateLoader.LoadPkcs12FromFile(
                pfxPath, IdentityPassphrase, X509KeyStorageFlags.DefaultKeySet);
        }
        catch (CryptographicException exception)
        {
            throw new HostSyncServerException(
                HostSyncServerError.IdentityGenerationFailed, exception.Message);
        }
    }

    private async Task<string> LoadOrCreateTokenAsync()
    {
        Directory.CreateDirectory(_storageDirectory);
        var tokenPath = Path.Combine(_storageDirectory, TokenFileName);
        if (File.Exists(tokenPath))
        {
            var existing = (await File.ReadAllTextAsync(tokenPath)).Trim();
            if (existing.Length >= 32)
            {
                return existing;
            }
        }
        var token = SyncCrypto.GenerateToken();
        await File.WriteAllTextAsync(tokenPath, token);
        return token;
    }

    public static string Sha256HexFingerprint(X509Certificate2 certificate) =>
        Convert.ToHexString(SHA256.HashData(certificate.RawData)).ToLowerInvariant();

    // MARK: Accept + handshake

    private async Task AcceptLoopAsync(TcpListener listener, CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await listener.AcceptTcpClientAsync(cancellationToken);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (SocketException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            _ = HandleClientAsync(client, cancellationToken);
        }
    }

    private async Task HandleClientAsync(TcpClient client, CancellationToken cancellationToken)
    {
        using (client)
        {
            SslStream? sslStream = null;
            try
            {
                sslStream = new SslStream(client.GetStream(), leaveInnerStreamOpen: false);
                await sslStream.AuthenticateAsServerAsync(
                    _certificate!, clientCertificateRequired: false,
                    SslProtocols.Tls12 | SslProtocols.Tls13, checkCertificateRevocation: false);

                using var handshakeTimeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                handshakeTimeout.CancelAfter(TimeSpan.FromSeconds(15));
                var request = await ReadHttpRequestHeadAsync(
                    sslStream, handshakeTimeout.Token);
                if (request is null)
                {
                    await WriteHttpResponseAsync(sslStream, "400 Bad Request");
                    return;
                }

                if (!request.Path.Equals(SyncConstants.WebSocketPath, StringComparison.Ordinal))
                {
                    await WriteHttpResponseAsync(sslStream, "404 Not Found");
                    return;
                }
                if (!request.Headers.TryGetValue("sec-websocket-key", out var webSocketKey) ||
                    !request.Headers.TryGetValue("upgrade", out var upgrade) ||
                    !upgrade.Contains("websocket", StringComparison.OrdinalIgnoreCase) ||
                    !request.Headers.TryGetValue("authorization", out var authorization) ||
                    !authorization.StartsWith("Bearer ", StringComparison.Ordinal))
                {
                    await WriteHttpResponseAsync(sslStream, "400 Bad Request");
                    return;
                }

                // Constant-time bearer validation (sync-protocol-v1 §5).
                var suppliedToken = authorization["Bearer ".Length..];
                if (!SyncCrypto.ConstantTimeEquals(suppliedToken, _currentToken))
                {
                    await WriteHttpResponseAsync(sslStream, "401 Unauthorized");
                    return;
                }

                var acceptKey = Convert.ToBase64String(
                    SHA1.HashData(Encoding.ASCII.GetBytes(webSocketKey + WebSocketMagic)));
                var response = "HTTP/1.1 101 Switching Protocols\r\n" +
                               "Upgrade: websocket\r\n" +
                               "Connection: Upgrade\r\n" +
                               $"Sec-WebSocket-Accept: {acceptKey}\r\n\r\n";
                await sslStream.WriteAsync(Encoding.ASCII.GetBytes(response), cancellationToken);
                await sslStream.FlushAsync(cancellationToken);

                await ServeViewerAsync(sslStream, cancellationToken);
            }
            catch (AuthenticationException)
            {
                // TLS handshake failed; nothing to answer.
            }
            catch (IOException)
            {
                // Client vanished mid-handshake.
            }
            catch (OperationCanceledException)
            {
                // Server shutting down.
            }
            finally
            {
                sslStream?.Dispose();
            }
        }
    }

    /// <summary>Minimal HTTP request head reader: request line + headers up to CRLFCRLF.</summary>
    private static async Task<HttpRequestHead?> ReadHttpRequestHeadAsync(
        Stream stream, CancellationToken cancellationToken)
    {
        var buffer = new byte[4096];
        var head = new StringBuilder();
        while (head.Length < MaxHandshakeBytes)
        {
            var read = await stream.ReadAsync(buffer.AsMemory(), cancellationToken);
            if (read == 0) return null;
            head.Append(Encoding.ASCII.GetString(buffer, 0, read));
            if (head.ToString().Contains("\r\n\r\n", StringComparison.Ordinal))
            {
                return HttpRequestHead.Parse(head.ToString());
            }
        }
        return null;
    }

    private static Task WriteHttpResponseAsync(Stream stream, string status)
    {
        var response = $"HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        return stream.WriteAsync(Encoding.ASCII.GetBytes(response));
    }

    // MARK: Viewer session

    private async Task ServeViewerAsync(Stream stream, CancellationToken cancellationToken)
    {
        using var webSocket = System.Net.WebSockets.WebSocket.CreateFromStream(
            stream, isServer: true, subProtocol: null, keepAliveInterval: TimeSpan.FromSeconds(30));
        var viewer = new ConnectedViewer(webSocket);
        lock (_connectionsLock)
        {
            _activeConnections[viewer.Id] = viewer;
        }

        try
        {
            // Host greets first: platform, version, name, effective permission.
            var hello = new SyncFrame.Hello(
                Platform: "windows",
                ArgusVersion: "0.1.0",
                HostName: _hostDisplayName,
                Permission: _allowRemoteStop ? SyncPermission.ReadWrite : SyncPermission.ReadOnly);
            await viewer.SendAsync(Encoding.UTF8.GetBytes(hello.EncodeToJson()));

            var buffer = new byte[64 * 1024];
            while (webSocket.State == System.Net.WebSockets.WebSocketState.Open &&
                   !cancellationToken.IsCancellationRequested)
            {
                using var message = new MemoryStream();
                System.Net.WebSockets.WebSocketReceiveResult result;
                do
                {
                    result = await webSocket.ReceiveAsync(buffer.AsMemory(), cancellationToken);
                    if (result.MessageType == System.Net.WebSockets.WebSocketMessageType.Close)
                    {
                        await webSocket.CloseAsync(
                            System.Net.WebSockets.WebSocketCloseStatus.NormalClosure,
                            "closing", cancellationToken);
                        return;
                    }
                    message.Write(buffer.AsSpan(0, result.Count));
                }
                while (!result.EndOfMessage);

                if (result.MessageType != System.Net.WebSockets.WebSocketMessageType.Text)
                {
                    continue;
                }

                var json = Encoding.UTF8.GetString(message.ToArray());
                SyncFrame frame;
                try
                {
                    frame = SyncFrame.DecodeFromJson(json);
                }
                catch (SyncProtocolException)
                {
                    continue; // unknown/unversioned frames are ignored, not fatal
                }
                await HandleFrameAsync(frame, viewer);
            }
        }
        catch (System.Net.WebSockets.WebSocketException)
        {
            // viewer disconnected mid-session
        }
        catch (OperationCanceledException)
        {
            // server shutting down
        }
        finally
        {
            lock (_connectionsLock)
            {
                _activeConnections.Remove(viewer.Id);
            }
        }
    }

    private async Task HandleFrameAsync(SyncFrame frame, ConnectedViewer viewer)
    {
        if (frame is not SyncFrame.StopRequest stopRequest)
        {
            return; // hello/snapshot/ports_list/stop_result/error are viewer-side frames
        }

        if (!_allowRemoteStop)
        {
            await viewer.SendFrameAsync(new SyncFrame.StopResult(
                Ok: false, Pid: stopRequest.Pid, Reason: "Read-only pairing"));
            return;
        }

        var matching = _portMonitor.ListeningPorts().FirstOrDefault(entry => entry.Pid == stopRequest.Pid);
        var processName = matching?.ProcessName ?? $"pid-{stopRequest.Pid}";
        try
        {
            await _portMonitor.TerminateAsync(stopRequest.Pid, processName, allowConfirmedSystem: false);
            await viewer.SendFrameAsync(new SyncFrame.StopResult(
                Ok: true, Pid: stopRequest.Pid, Reason: null));
        }
        catch (TerminationException exception)
        {
            var reason = exception.Kind switch
            {
                TerminationFailureKind.Blocked => exception.Message,
                TerminationFailureKind.ConfirmationRequired => $"Requires confirmation on host: {exception.Message}",
                TerminationFailureKind.SignalFailed => exception.Message,
                _ => exception.Message,
            };
            await viewer.SendFrameAsync(new SyncFrame.StopResult(
                Ok: false, Pid: stopRequest.Pid, Reason: reason));
        }
        catch (Exception exception)
        {
            await viewer.SendFrameAsync(new SyncFrame.StopResult(
                Ok: false, Pid: stopRequest.Pid, Reason: exception.Message));
        }
    }

    private Task CloseAllConnectionsAsync()
    {
        List<ConnectedViewer> viewers;
        lock (_connectionsLock)
        {
            viewers = [.. _activeConnections.Values];
            _activeConnections.Clear();
        }
        return Task.WhenAll(viewers.Select(viewer => viewer.CloseAsync()));
    }

    // MARK: Supporting types

    /// <summary>Request line + lowercase header names.</summary>
    private sealed record HttpRequestHead(string Method, string Path, IReadOnlyDictionary<string, string> Headers)
    {
        public static HttpRequestHead Parse(string head)
        {
            var parts = head.Split("\r\n\r\n", 2, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0) throw new FormatException("empty request head");
            var lines = parts[0].Split("\r\n");
            if (lines.Length == 0) throw new FormatException("empty request head");
            var requestLine = lines[0].Split(' ');
            if (requestLine.Length < 2) throw new FormatException("malformed request line");

            var headers = new Dictionary<string, string>(StringComparer.Ordinal);
            for (var i = 1; i < lines.Length; i++)
            {
                var separator = lines[i].IndexOf(':', StringComparison.Ordinal);
                if (separator <= 0) continue;
                headers[lines[i][..separator].Trim().ToLowerInvariant()] =
                    lines[i][(separator + 1)..].Trim();
            }
            // The request target may carry a query string; the sync path is exact.
            var path = requestLine[1].Split('?', 2)[0];
            return new HttpRequestHead(requestLine[0], path, headers);
        }
    }

    private sealed class ConnectedViewer
    {
        private readonly System.Net.WebSockets.WebSocket _webSocket;

        public ConnectedViewer(System.Net.WebSockets.WebSocket webSocket)
        {
            Id = Guid.NewGuid();
            _webSocket = webSocket;
        }

        public Guid Id { get; }

        public async Task SendAsync(byte[] payload)
        {
            if (_webSocket.State != System.Net.WebSockets.WebSocketState.Open) return;
            try
            {
                await _webSocket.SendAsync(
                    payload.AsMemory(),
                    System.Net.WebSockets.WebSocketMessageType.Text,
                    endOfMessage: true,
                    CancellationToken.None);
            }
            catch (System.Net.WebSockets.WebSocketException)
            {
                // per-viewer failures never take the host down
            }
        }

        public Task SendFrameAsync(SyncFrame frame) =>
            SendAsync(Encoding.UTF8.GetBytes(frame.EncodeToJson()));

        public async Task CloseAsync()
        {
            try
            {
                if (_webSocket.State == System.Net.WebSockets.WebSocketState.Open)
                {
                    await _webSocket.CloseAsync(
                        System.Net.WebSockets.WebSocketCloseStatus.NormalClosure,
                        "host shutting down",
                        CancellationToken.None);
                }
            }
            catch (Exception)
            {
                // best-effort close
            }
        }
    }
}
