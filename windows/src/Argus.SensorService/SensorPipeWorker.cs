using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using Argus.Core.Sensors;

namespace Argus.SensorService;

/// <summary>
/// Hosted service that owns <c>ArgusSensorPipe</c>: an ACL-restricted Named
/// Pipe serving a **read-only telemetry allowlist** (ADR-0005).
///
/// Security contract:
/// <list type="bullet">
/// <item>Pipe ACL grants read/write to **authenticated local users** only —
/// no anonymous, no network access (named pipes are local-only by default).</item>
/// <item>The only accepted operations are <c>version</c> and <c>sensors</c>
/// (see <see cref="SensorPipe"/>). There are no arbitrary commands, no
/// writes, and no process control over the wire — unknown operations get a
/// structured error, never an execution path.</item>
/// <item>Nothing the service can do is destructive: it reads hardware
/// counters and returns numbers.</item>
/// </list>
/// </summary>
public sealed class SensorPipeWorker : BackgroundService
{
    private readonly ILogger<SensorPipeWorker> _logger;
    private readonly CancellationTokenSource _shutdown = new();

    public SensorPipeWorker(ILogger<SensorPipeWorker> logger) => _logger = logger;

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        if (!OperatingSystem.IsWindows())
        {
            _logger.LogWarning("ArgusSensorPipe requires Windows; service standing by.");
            try { await Task.Delay(Timeout.Infinite, stoppingToken); }
            catch (OperationCanceledException) { }
            return;
        }

        _logger.LogInformation("ArgusSensorService starting; pipe {PipeName}", SensorPipe.PipeName);
        var acceptTasks = new List<Task>();
        try
        {
            while (!stoppingToken.IsCancellationRequested)
            {
                var serverStream = CreateAclPipe();
                await serverStream.WaitForConnectionAsync(stoppingToken);
                // Hand the connected client to its own task and keep accepting.
                acceptTasks.Add(Task.Run(
                    () => ServeClientAsync(serverStream, stoppingToken),
                    stoppingToken));
                acceptTasks.RemoveAll(task => task.IsCompleted);
            }
        }
        catch (OperationCanceledException)
        {
            // graceful stop
        }
        catch (Exception exception)
        {
            _logger.LogError(exception, "sensor pipe accept loop failed");
        }
        finally
        {
            _shutdown.Cancel();
            await Task.WhenAll(acceptTasks.Where(task => !task.IsCompleted));
            _logger.LogInformation("ArgusSensorService stopped");
        }
    }

    /// <summary>
    /// Creates the pipe with an explicit ACL: authenticated local users get
    /// read/write; SYSTEM/administrators keep full control (the service runs
    /// as LocalSystem). Inheritance is replaced, so nothing wider leaks in.
    /// </summary>
    private static NamedPipeServerStream CreateAclPipe()
    {
        var pipeSecurity = new PipeSecurity();
        pipeSecurity.AddAccessRule(new PipeAccessRule(
            new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null),
            PipeAccessRights.ReadWrite,
            AccessControlType.Allow));
        pipeSecurity.AddAccessRule(new PipeAccessRule(
            new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            PipeAccessRights.FullControl,
            AccessControlType.Allow));

        return NamedPipeServerStreamAcl.Create(
            pipeName: SensorPipe.PipeName,
            direction: PipeDirection.InOut,
            maxNumberOfServerInstances: NamedPipeServerStream.MaxAllowedServerInstances,
            transmissionMode: PipeTransmissionMode.Byte,
            // NOTE: no CurrentUserOnly — the service runs as LocalSystem while
            // clients run as the interactive user; the PipeSecurity ACL above
            // is the authorization boundary.
            options: PipeOptions.Asynchronous,
            inBufferSize: 0,
            outBufferSize: 0,
            pipeSecurity: pipeSecurity);
    }

    /// <summary>One request/response exchange per connection; never throws out.</summary>
    private async Task ServeClientAsync(NamedPipeServerStream stream, CancellationToken stoppingToken)
    {
        using (stream)
        {
            try
            {
                using var reader = new StreamReader(stream, leaveOpen: true);
                using var writer = new StreamWriter(stream, leaveOpen: true) { AutoFlush = true };
                var requestLine = await reader.ReadLineAsync(stoppingToken);
                if (string.IsNullOrWhiteSpace(requestLine))
                {
                    return;
                }

                var request = SensorPipeDecodeRequest(requestLine);
                var response = Dispatch(request);
                await writer.WriteLineAsync(SensorPipe.EncodeResponse(response));
            }
            catch (OperationCanceledException)
            {
                // shutting down
            }
            catch (IOException exception)
            {
                _logger.LogDebug(exception, "sensor pipe client disconnected mid-exchange");
            }
            catch (Exception exception)
            {
                // The service must survive any single malformed client.
                _logger.LogWarning(exception, "sensor pipe exchange failed");
            }
        }
    }

    /// <summary>Allowlist dispatch: version | sensors; everything else errors out.</summary>
    private PipeResponse Dispatch(string op) => op switch
    {
        SensorPipe.VersionOp => new PipeResponse(
            Ok: true, Version: SensorPipe.ProtocolVersion, Sensors: null, Error: null),

        SensorPipe.SensorsOp => new PipeResponse(
            Ok: true, Version: null, Sensors: ReadSensors(), Error: null),

        _ => new PipeResponse(
            Ok: false, Version: null, Sensors: null,
            Error: $"unsupported op '{op}': only '{SensorPipe.VersionOp}' and '{SensorPipe.SensorsOp}' are allowed"),
    };

    /// <summary>
    /// Reads whatever hardware counters are available to a LocalSystem
    /// service today: ACPI thermal-zone temperatures via WMI. GPU/NPU
    /// utilization (PDH GPU-engine / NPU counters) is a documented seam —
    /// reported as absent until validated on target hardware (ADR-0005).
    /// Values are null-when-unreadable, never zero.
    /// </summary>
    private IReadOnlyDictionary<string, double> ReadSensors()
    {
        var sensors = new Dictionary<string, double>();
        try
        {
            using var searcher = new System.Management.ManagementObjectSearcher(
                @"root\wmi", "SELECT CurrentTemperature FROM MSAcpi_ThermalZoneTemperature");
            foreach (System.Management.ManagementBaseObject result in searcher.Get())
            {
                // ACPI reports tenths of degrees Kelvin.
                var kelvinTenths = Convert.ToDouble(
                    result["CurrentTemperature"], System.Globalization.CultureInfo.InvariantCulture);
                sensors[SensorPipe.CpuTempKey] = Math.Round(kelvinTenths / 10.0 - 273.15, 1);
                break; // v1 carries a single thermal zone; detail table lands later
            }
        }
        catch (Exception exception) when (
            exception is System.Management.ManagementException or
            System.Runtime.InteropServices.COMException or
            InvalidCastException or FormatException or OverflowException)
        {
            _logger.LogDebug(exception, "thermal zone not readable on this host");
        }
        return sensors;
    }

    private static string SensorPipeDecodeRequest(string json)
    {
        try
        {
            var request = System.Text.Json.JsonSerializer.Deserialize<PipeRequest>(json, ArgusJson.Options);
            if (request is { Op: not null })
            {
                return request.Op;
            }
        }
        catch (System.Text.Json.JsonException)
        {
            // fall through to the empty-op error path
        }
        return string.Empty;
    }
}
