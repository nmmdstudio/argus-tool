using Argus.Core.DevTools;
using Argus.Core.Models;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;

namespace Argus.App;

/// <summary>
/// System-tray flyout (DESIGN.md §3.2): 360 × 560, Desktop Acrylic backdrop,
/// light-dismiss, fully keyboard operable (Esc dismisses; the Fluent focus
/// visuals are never suppressed). Stop is two-step: the row button, then a
/// <see cref="ContentDialog"/> naming the process, PID and port with the
/// safe choice as the default button.
/// </summary>
public sealed partial class TrayFlyoutWindow : Window
{
    private const int FlyoutWidth = 360;
    private const int FlyoutHeight = 560;

    private ContentDialog? _dialog;

    public TrayFlyoutWindow()
    {
        InitializeComponent();
        SystemBackdrop = new DesktopAcrylicBackdrop();
        Title = "Argus";

        // Light-dismiss: losing focus closes the flyout — unless a
        // confirmation dialog owns the focus (showing it deactivates us).
        Deactivated += (_, _) => CloseIfOpen();

        // Keyboard: Esc dismisses (DESIGN.md §3.2).
        if (Content is UIElement root)
        {
            root.KeyDown += OnRootKeyDown;
        }
    }

    /// <summary>x:Bind source for the port list and tiles.</summary>
    public AppRuntime Runtime => App.Runtime;

    /// <summary>Shows the flyout anchored above/near the tray icon click point (physical px).</summary>
    public void ShowNear(int cursorX, int cursorY)
    {
        Show();
        var scale = Content?.XamlRoot?.RasterizationScale ?? 1.0;
        var width = (int)(FlyoutWidth * scale);
        var height = (int)(FlyoutHeight * scale);
        AppWindow.Resize(new SizeInt32(width, height));

        // Grow up and left from the click point; clamp so the flyout stays on
        // the monitor (the shell guarantees the cursor is on-screen).
        var x = cursorX - width + (int)(24 * scale);
        var y = cursorY - height;
        if (y < 0)
        {
            y = cursorY; // click near the top edge: grow down instead
        }
        if (x < 0)
        {
            x = cursorX;
        }
        AppWindow.Move(new PointInt32(x, y));
        Activate();
    }

    private void CloseIfOpen()
    {
        if (_dialog is not null)
        {
            return; // the confirmation dialog owns focus; closing now would cancel it
        }
        Close();
    }

    private void OnRootKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key == Windows.System.VirtualKey.Escape)
        {
            args.Handled = true;
            Close();
        }
    }

    /// <summary>Two-step stop (DESIGN.md §3.2): confirmation dialog for system processes.</summary>
    private async void OnStopClicked(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: PortEntry port })
        {
            return;
        }

        // The tray only offers the current user's ports; the decision that
        // matters here is whether this is a critical process.
        var requiresConfirmation = PortMonitor.EvaluateTermination(
            port.Pid, port.ProcessName,
            isCurrentUser: true,
            selfPid: Environment.ProcessId)
            is TerminationDecision.RequiresConfirmation;

        if (requiresConfirmation)
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Content?.XamlRoot,
                Title = $"Stop {port.ProcessName}?",
                Content = $"{port.ProcessName} (PID {port.Pid}) is listening on :{port.Port}. " +
                          "This is a system or critical desktop process; stopping it may " +
                          "close windows or destabilize your session.",
                PrimaryButtonText = "Stop process",
                CloseButtonText = "Cancel",
                DefaultButton = ContentDialogButton.Close, // safe choice wins
            };
            _dialog = dialog;
            var result = await dialog.ShowAsync();
            _dialog = null;
            if (result != ContentDialogResult.Primary)
            {
                return;
            }
        }

        await Runtime.StopPortProcessAsync(port, userConfirmedSystemProcess: requiresConfirmation);
    }

    private void OnOpenDashboardClicked(object sender, RoutedEventArgs e)
    {
        Close();
        var app = Application.Current as App;
        app?.ShowDashboard();
    }

    private void OnSettingsClicked(object sender, RoutedEventArgs e)
    {
        Close();
        var app = Application.Current as App;
        app?.ShowSettings();
    }
}
