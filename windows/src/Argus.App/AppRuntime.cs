using System.ComponentModel;
using System.Runtime.CompilerServices;
using Argus.Core.Analytics;
using Argus.Core.Collectors;
using Argus.Core.DevTools;
using Argus.Core.Export;
using Argus.Core.Models;
using Argus.Core.Storage;
using Argus.Core.Sync;
using Microsoft.UI.Dispatching;

namespace Argus.App;

/// <summary>
/// UI-thread-marshalled observable base. Background loops mutate state freely;
/// <see cref="PropertyChanged"/> is raised on the captured
/// <see cref="DispatcherQueue"/> so x:Bind updates never hit the wrong thread.
/// </summary>
public abstract class ObservableObject : INotifyPropertyChanged
{
    private DispatcherQueue? _dispatcher;

    public event PropertyChangedEventHandler? PropertyChanged;

    protected void ConfigureDispatcher(DispatcherQueue? dispatcher) => _dispatcher = dispatcher;

    protected void RaisePropertyChanged([CallerMemberName] string? propertyName = null)
    {
        var handlers = PropertyChanged;
        if (handlers is null)
        {
            return;
        }
        if (_dispatcher is not null && !_dispatcher.HasThreadAccess)
        {
            _dispatcher.TryEnqueue(() => handlers.Invoke(this, new PropertyChangedEventArgs(propertyName)));
        }
        else
        {
            handlers.Invoke(this, new PropertyChangedEventArgs(propertyName));
        }
    }

    protected bool SetProperty<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
        {
            return false;
        }
        field = value;
        RaisePropertyChanged(propertyName);
        return true;
    }
}

/// <summary>Time-range options for the history chart (macOS parity).</summary>
public enum RangeOption
{
    Live,
    OneHour,
    TwentyFourHours,
    SevenDays,
    ThirtyDays,
}

/// <summary>
/// Data density (SYSTEM.md §6): Calm is the default; Dense packs more rows
/// into the same space. Type sizes never change between modes.
/// </summary>
public enum DensityOption
{
    Calm,
    Dense,
}

/// <summary>
/// Central runtime shared by the dashboard pages and the tray flyout
/// (Windows counterpart of the macOS <c>AppRuntime</c>): runs the 1s
/// collector cycle, the 5s SQLite flush, the 10-minute rollup/prune
/// maintenance, the 10s port scan, Host Mode, update checks, and the
/// analytics heartbeat.
/// </summary>
public sealed class AppRuntime : ObservableObject
{
    private const int LiveHistoryMax = 300; // 5 minutes at 1s cadence
    private static readonly TimeSpan TelemetryInterval = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan FlushInterval = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan MaintenanceInterval = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan PortScanInterval = TimeSpan.FromSeconds(10);

    private readonly IReadOnlyList<ICollector> _collectors;
    private readonly PortMonitor _portMonitor = new();
    private readonly HostSyncServer _hostServer = new();
    private readonly PackageUpdateChecker _updateChecker = new();
    private readonly MetricsStore _metricsStore;
    private readonly CancellationTokenSource _shutdown = new();

    private SystemSnapshot? _latestSnapshot;
    private readonly object _historyLock = new();
    private List<SystemSnapshot> _liveHistory = [];
    private IReadOnlyList<PortEntry> _ports = [];
    private RangeOption _selectedRange = RangeOption.Live;
    private IReadOnlyList<MetricsStore.HistoryPoint> _historyPoints = [];
    private MetricsStore.StoreStats? _storeStats;
    private string? _storeError;
    private bool _isHostModeEnabled;
    private bool _allowRemoteStop;
    private string? _pairingJson;
    private int _connectedViewers;
    private string? _hostError;
    private IReadOnlyList<OutdatedPackage> _outdatedPackages = [];
    private bool _isCheckingUpdates;
    private string? _updatesError;
    private bool _analyticsOptOut;
    private bool _launchAtLoginEnabled;
    private DensityOption _density = DensityOption.Calm;
    private string? _lastActionMessage;

    public AppRuntime()
    {
        _collectors =
        [
            new CpuMemoryCollector(),
            new GpuNpuSensorClient(),
            new NetworkCollector(),
            new BrightnessCollector(),
        ];

        try
        {
            _metricsStore = new MetricsStore(MetricsStore.DefaultDatabasePath());
        }
        catch (Exception exception)
        {
            // Degraded mode: keep buffering in memory so the UI stays alive.
            _metricsStore = new MetricsStore(databasePath: null);
            _storeError = $"Using in-memory store: {exception.Message}";
        }
    }

    // MARK: - Bound state

    public SystemSnapshot? LatestSnapshot
    {
        get => _latestSnapshot;
        private set => SetProperty(ref _latestSnapshot, value);
    }

    public IReadOnlyList<PortEntry> Ports
    {
        get => _ports;
        private set => SetProperty(ref _ports, value);
    }

    public RangeOption SelectedRange
    {
        get => _selectedRange;
        set
        {
            if (SetProperty(ref _selectedRange, value))
            {
                RefreshHistory();
            }
        }
    }

    public IReadOnlyList<MetricsStore.HistoryPoint> HistoryPoints
    {
        get => _historyPoints;
        private set => SetProperty(ref _historyPoints, value);
    }

    public MetricsStore.StoreStats? StoreStats
    {
        get => _storeStats;
        private set => SetProperty(ref _storeStats, value);
    }

    public string? StoreError
    {
        get => _storeError;
        private set => SetProperty(ref _storeError, value);
    }

    public bool IsHostModeEnabled
    {
        get => _isHostModeEnabled;
        private set => SetProperty(ref _isHostModeEnabled, value);
    }

    public bool AllowRemoteStop
    {
        get => _allowRemoteStop;
        private set => SetProperty(ref _allowRemoteStop, value);
    }

    public string? PairingJson
    {
        get => _pairingJson;
        private set => SetProperty(ref _pairingJson, value);
    }

    public int ConnectedViewers
    {
        get => _connectedViewers;
        private set => SetProperty(ref _connectedViewers, value);
    }

    public string? HostError
    {
        get => _hostError;
        private set => SetProperty(ref _hostError, value);
    }

    public IReadOnlyList<OutdatedPackage> OutdatedPackages
    {
        get => _outdatedPackages;
        private set => SetProperty(ref _outdatedPackages, value);
    }

    public bool IsCheckingUpdates
    {
        get => _isCheckingUpdates;
        private set => SetProperty(ref _isCheckingUpdates, value);
    }

    public string? UpdatesError
    {
        get => _updatesError;
        private set => SetProperty(ref _updatesError, value);
    }

    public bool AnalyticsOptOut
    {
        get => _analyticsOptOut;
        set
        {
            if (SetProperty(ref _analyticsOptOut, value))
            {
                _ = PersistAnalyticsOptOutAsync(value);
            }
        }
    }

    public bool LaunchAtLoginEnabled
    {
        get => _launchAtLoginEnabled;
        private set => SetProperty(ref _launchAtLoginEnabled, value);
    }

    /// <summary>UI density (SYSTEM.md §6): Calm by default; persisted in app_config.</summary>
    public DensityOption Density
    {
        get => _density;
        set
        {
            if (SetProperty(ref _density, value))
            {
                _ = PersistDensityAsync(value);
            }
        }
    }

    public string? LastActionMessage
    {
        get => _lastActionMessage;
        private set => SetProperty(ref _lastActionMessage, value);
    }

    /// <summary>Tray summary: <c>CPU 42% · RAM 63%</c>.</summary>
    public string TraySummary
    {
        get
        {
            if (LatestSnapshot is not { } snapshot)
            {
                return "Argus";
            }
            var cpu = (int)Math.Round(snapshot.Cpu.UsagePercent);
            var memPct = (int)Math.Round(TelemetryFormat.MemoryPercent(snapshot.Memory));
            return $"CPU {cpu}% · RAM {memPct}%";
        }
    }

    // MARK: - Lifecycle

    public async Task StartAsync(DispatcherQueue? dispatcher = null)
    {
        ConfigureDispatcher(dispatcher);
        LaunchAtLoginEnabled = IsLaunchAtLoginRegistered();
        await LoadConfigAsync();
        _ = SendAnalyticsPingAsync();
        await RefreshStoreStatsAsync();

        var token = _shutdown.Token;
        _ = RunTelemetryLoopAsync(token);
        _ = RunFlushLoopAsync(token);
        _ = RunMaintenanceLoopAsync(token);
        _ = RunPortScanLoopAsync(token);
        _ = RunPeriodicRefreshLoopAsync(token);
    }

    public async Task StopAsync()
    {
        _shutdown.Cancel();
        try
        {
            await _hostServer.DisposeAsync();
        }
        catch (Exception)
        {
            // best effort
        }
        await _metricsStore.DisposeAsync();
    }

    private async Task LoadConfigAsync()
    {
        AnalyticsOptOut = await _metricsStore.GetConfigAsync(ActiveDevicePing.OptOutKey) == "true";
        var hostMode = await _metricsStore.GetConfigAsync("host_mode_enabled") == "true";
        if (hostMode)
        {
            await ToggleHostModeAsync(true);
        }
        AllowRemoteStop = await _metricsStore.GetConfigAsync("allow_remote_stop") == "true";
        Density = await _metricsStore.GetConfigAsync("ui_density") == "dense"
            ? DensityOption.Dense
            : DensityOption.Calm;
    }

    // MARK: - Loops

    private async Task RunTelemetryLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                var result = await CollectorBus.RunOnceAsync(_collectors, token);
                var snapshot = CollectorBus.AggregateSnapshot(result);
                if (snapshot is not null)
                {
                    LatestSnapshot = snapshot;
                    lock (_historyLock)
                    {
                        _liveHistory.Add(snapshot);
                        if (_liveHistory.Count > LiveHistoryMax)
                        {
                            _liveHistory.RemoveRange(0, _liveHistory.Count - LiveHistoryMax);
                        }
                    }
                    _metricsStore.Record(snapshot);
                    if (IsHostModeEnabled)
                    {
                        _hostServer.BroadcastSnapshot(snapshot);
                        ConnectedViewers = _hostServer.ConnectedViewerCount;
                    }
                }
                await Task.Delay(TelemetryInterval, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private async Task RunFlushLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await _metricsStore.FlushSnapshotsAsync(token);
                await Task.Delay(FlushInterval, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private async Task RunMaintenanceLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await _metricsStore.RunRollupsAsync(now: null, cancellationToken: token);
                await _metricsStore.PruneAsync(now: null, cancellationToken: token);
                await RefreshStoreStatsAsync();
                await Task.Delay(MaintenanceInterval, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private async Task RunPortScanLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await ScanPortsAsync(token);
                await Task.Delay(PortScanInterval, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    /// <summary>Runs one port scan immediately (Rescan button).</summary>
    public async Task RescanPorts()
    {
        try
        {
            await ScanPortsAsync(_shutdown.Token);
        }
        catch (OperationCanceledException)
        {
            // shutting down
        }
        catch (Exception)
        {
            // a failed scan keeps the previous list; never surfaces a modal
        }
    }

    private async Task ScanPortsAsync(CancellationToken token)
    {
        var ports = await Task.Run(() => _portMonitor.ListeningPorts(), token);
        Ports = ports;
        if (IsHostModeEnabled)
        {
            _hostServer.BroadcastPorts(ports);
        }
    }

    /// <summary>Refreshes chart history + viewer count when a range is active.</summary>
    private async Task RunPeriodicRefreshLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                if (SelectedRange != RangeOption.Live)
                {
                    RefreshHistory();
                }
                if (IsHostModeEnabled)
                {
                    ConnectedViewers = _hostServer.ConnectedViewerCount;
                }
                await Task.Delay(TimeSpan.FromSeconds(15), token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    // MARK: - History + export

    public void RefreshHistory()
    {
        _ = Task.Run(async () =>
        {
            try
            {
                IReadOnlyList<MetricsStore.HistoryPoint> points = SelectedRange switch
                {
                    RangeOption.OneHour => await _metricsStore.QueryHistoryAsync(MetricsStore.HistoryWindow.OneHour),
                    RangeOption.TwentyFourHours => await _metricsStore.QueryHistoryAsync(MetricsStore.HistoryWindow.TwentyFourHours),
                    RangeOption.SevenDays => await _metricsStore.QueryHistoryAsync(MetricsStore.HistoryWindow.SevenDays),
                    RangeOption.ThirtyDays => await _metricsStore.QueryHistoryAsync(MetricsStore.HistoryWindow.ThirtyDays),
                    _ => [],
                };
                HistoryPoints = points;
            }
            catch (Exception exception)
            {
                StoreError = exception.Message;
            }
        });
    }

    /// <summary>Exports the current range as CSV or JSON (export-v1).</summary>
    public async Task<string> ExportAsync(bool asJson)
    {
        var end = DateTimeOffset.UtcNow;
        var start = SelectedRange switch
        {
            RangeOption.OneHour => end.AddHours(-1),
            RangeOption.TwentyFourHours => end.AddHours(-24),
            RangeOption.SevenDays => end.AddDays(-7),
            RangeOption.ThirtyDays => end.AddDays(-30),
            _ => end.AddMinutes(-5),
        };
        var snapshots = await _metricsStore.QueryRawSnapshotsAsync(start, end);
        return asJson
            ? MetricsExporter.ExportEnvelopeJson(snapshots, MetricsStore.ExportTier.Raw, start, end)
            : MetricsExporter.Csv(snapshots);
    }

    public string SuggestedExportFilename(string extension) =>
        MetricsExporter.SuggestedFilename(
            MetricsStore.ExportTier.Raw, extension,
            DateTimeOffset.UtcNow.AddMinutes(-5), DateTimeOffset.UtcNow);

    // MARK: - Host mode

    public async Task ToggleHostModeAsync(bool enabled)
    {
        if (enabled == IsHostModeEnabled)
        {
            return;
        }
        try
        {
            if (enabled)
            {
                _hostServer.SetAllowRemoteStop(AllowRemoteStop);
                await _hostServer.StartAsync(_shutdown.Token);
                IsHostModeEnabled = true;
                PairingJson = _hostServer.GetPairingPayload()?.EncodeCompactJson();
                await _metricsStore.SetConfigAsync("host_mode_enabled", "true");
            }
            else
            {
                await _hostServer.StopAsync();
                IsHostModeEnabled = false;
                ConnectedViewers = 0;
                PairingJson = null;
                await _metricsStore.SetConfigAsync("host_mode_enabled", "false");
            }
            HostError = null;
        }
        catch (Exception exception)
        {
            HostError = exception.Message;
        }
    }

    public async Task SetAllowRemoteStopAsync(bool allowed)
    {
        AllowRemoteStop = allowed;
        _hostServer.SetAllowRemoteStop(allowed);
        await _metricsStore.SetConfigAsync("allow_remote_stop", allowed ? "true" : "false");
        if (IsHostModeEnabled)
        {
            PairingJson = _hostServer.GetPairingPayload()?.EncodeCompactJson();
        }
    }

    public async Task<string?> RotatePairingTokenAsync()
    {
        if (!IsHostModeEnabled)
        {
            return null;
        }
        var payload = await _hostServer.RotateTokenAsync();
        PairingJson = payload?.EncodeCompactJson();
        return PairingJson;
    }

    // MARK: - Ports (ADR-004 stop flow)

    /// <summary>
    /// Two-step stop: the UI shows a confirmation dialog for any process
    /// that requires one; this executes the confirmed decision.
    /// </summary>
    public async Task<string> StopPortProcessAsync(PortEntry port, bool userConfirmedSystemProcess)
    {
        try
        {
            await _portMonitor.TerminateAsync(port.Pid, port.ProcessName, userConfirmedSystemProcess);
            LastActionMessage = $"Stopped {port.ProcessName} (PID {port.Pid}) on :{port.Port}";
            return LastActionMessage;
        }
        catch (TerminationException exception)
        {
            LastActionMessage = exception.Kind == TerminationFailureKind.ConfirmationRequired
                ? $"Confirmation required: {exception.Message}"
                : exception.Message;
            return LastActionMessage;
        }
        catch (Exception exception)
        {
            LastActionMessage = exception.Message;
            return LastActionMessage;
        }
    }

    // MARK: - Updates

    public async Task CheckForUpdatesAsync()
    {
        if (IsCheckingUpdates)
        {
            return;
        }
        IsCheckingUpdates = true;
        try
        {
            var packages = new List<OutdatedPackage>();
            try
            {
                packages.AddRange(await _updateChecker.CheckWingetAsync(_shutdown.Token));
            }
            catch (Exception exception)
            {
                UpdatesError = exception.Message;
            }
            try
            {
                packages.AddRange(await _updateChecker.CheckScoopAsync(_shutdown.Token));
            }
            catch (Exception exception)
            {
                UpdatesError = exception.Message;
            }
            OutdatedPackages = packages
                .OrderBy(package => package.Name, StringComparer.OrdinalIgnoreCase)
                .ToList();
        }
        finally
        {
            IsCheckingUpdates = false;
        }
    }

    // MARK: - Analytics + settings

    private async Task SendAnalyticsPingAsync()
    {
        var endpoint = await _metricsStore.GetConfigAsync("analytics_endpoint");
        Uri? parsed = null;
        if (endpoint is not null)
        {
            Uri.TryCreate(endpoint, UriKind.Absolute, out parsed);
        }
        // Fire-and-forget: never throws, never blocks launch.
        _ = ActiveDevicePing.SendIfDueAsync(
            endpoint: parsed,
            platform: ActiveDevicePing.Platform.Windows,
            readConfig: _metricsStore.GetConfigAsync,
            writeConfig: (key, value) => _metricsStore.SetConfigAsync(key, value));
    }

    private async Task PersistAnalyticsOptOutAsync(bool optOut) =>
        await _metricsStore.SetConfigAsync(ActiveDevicePing.OptOutKey, optOut ? "true" : "false");

    private async Task PersistDensityAsync(DensityOption density) =>
        await _metricsStore.SetConfigAsync("ui_density", density == DensityOption.Dense ? "dense" : "calm");

    private async Task RefreshStoreStatsAsync()
    {
        try
        {
            StoreStats = await _metricsStore.GetStatsAsync();
        }
        catch (Exception exception)
        {
            StoreError = exception.Message;
        }
    }

    // MARK: - Launch at login (HKCU Run key — unpackaged apps don't get SMAppService)

    private static bool IsLaunchAtLoginRegistered()
    {
        try
        {
            using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Run", writable: false);
            return key?.GetValue("Argus") is not null;
        }
        catch
        {
            return false;
        }
    }

    public void SetLaunchAtLogin(bool enabled)
    {
        try
        {
            using var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Run", writable: true);
            if (key is null)
            {
                return;
            }
            if (enabled)
            {
                var exePath = Environment.ProcessPath;
                if (exePath is not null)
                {
                    key.SetValue("Argus", $"\"{exePath}\"");
                }
            }
            else
            {
                key.DeleteValue("Argus", throwOnMissingValue: false);
            }
            LaunchAtLoginEnabled = enabled;
        }
        catch
        {
            LaunchAtLoginEnabled = IsLaunchAtLoginRegistered();
        }
    }
}
