using Argus.App.Tray;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Argus.App;

/// <summary>
/// WinUI 3 application entry (ADR-0005): single-instance lifecycle, owns the
/// main window, the tray icon contract, and the shared
/// <see cref="AppRuntime"/> view model.
/// </summary>
public sealed partial class App : Application
{
    private const string SingleInstanceMutexName = @"Local\Argus.App.SingleInstance";

    private static Mutex? _singleInstanceMutex;
    private MainWindow? _window;
    private TrayIconController? _trayIcon;
    private TrayFlyoutWindow? _trayFlyout;
    private bool _exiting;

    /// <summary>Shared runtime wired to every page (x:Bind via <c>App.Runtime</c>).</summary>
    public static AppRuntime Runtime { get; } = new();

    public App()
    {
        InitializeComponent();
        UnhandledException += OnUnhandledException;
    }

    /// <summary>The primary dashboard window (null before launch or when running headless).</summary>
    public MainWindow? MainWindow => _window;

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _singleInstanceMutex = new Mutex(initiallyOwned: true, SingleInstanceMutexName, out var createdNew);
        if (!createdNew)
        {
            // Another instance owns the tray + dashboard; leave quietly.
            // TODO(Argus.App): activate the existing window via a small IPC
            // handshake rather than exiting silently.
            Exit();
            return;
        }

        _window = new MainWindow();
        _window.Activate();
        _window.Closed += (_, _) =>
        {
            if (!_exiting)
            {
                _ = Runtime.StopAsync();
            }
        };

        RegisterTrayIcon();

        _ = Runtime.StartAsync(DispatcherQueue.GetForCurrentThread());
    }

    private void RegisterTrayIcon()
    {
        _trayIcon = new TrayIconController
        {
            FlyoutRequested = ShowTrayFlyout,
            OpenDashboardRequested = ShowDashboard,
            SettingsRequested = ShowSettings,
            QuitRequested = ExitApplication,
        };
        _trayIcon.Initialize();
    }

    private void ShowTrayFlyout(int cursorX, int cursorY)
    {
        if (_trayFlyout is null)
        {
            _trayFlyout = new TrayFlyoutWindow();
        }
        _trayFlyout.ShowNear(cursorX, cursorY);
    }

    /// <summary>Brings the dashboard window to the foreground (tray menu / flyout).</summary>
    public void ShowDashboard()
    {
        if (_window is null)
        {
            return;
        }
        _window.Activate();
    }

    /// <summary>Brings the dashboard forward and navigates to Settings.</summary>
    public void ShowSettings()
    {
        if (_window is null)
        {
            return;
        }
        _window.NavigateToSettings();
        _window.Activate();
    }

    private void ExitApplication()
    {
        _exiting = true;
        _ = Runtime.StopAsync();
        _trayIcon?.Dispose();
        _trayIcon = null;
        _window?.Close();
        Exit();
    }

    private void OnUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        // Fire-and-forget by design: telemetry never breaks the shell.
        System.Diagnostics.Debug.WriteLine($"Argus unhandled exception: {e.Message}");
        e.Handled = true;
    }
}
