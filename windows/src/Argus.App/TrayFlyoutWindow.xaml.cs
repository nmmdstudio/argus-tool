using Argus.Core.Models;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Argus.App;

/// <summary>
/// System-tray flyout (DESIGN.md §3.2): 360 × 560, Desktop Acrylic backdrop,
/// light-dismiss, fully keyboard operable. Esc cancels an inline stop
/// confirmation first, then dismisses the flyout. Stop is two-step without a
/// modal (SYSTEM.md §4): the row button reveals an inline confirmation naming
/// the process and PID; the safe choice starts with focus.
/// </summary>
public sealed partial class TrayFlyoutWindow : Window
{
    private const int FlyoutWidth = 360;
    private const int FlyoutHeight = 560;

    private FrameworkElement? _confirmingRow;

    public TrayFlyoutWindow()
    {
        InitializeComponent();
        SystemBackdrop = new DesktopAcrylicBackdrop();
        Title = "Argus";

        // Light-dismiss: losing focus closes the flyout. The inline stop
        // confirmation lives inside this window, so focus never leaves it
        // while confirming.
        Deactivated += (_, _) => Close();

        // Keyboard: Esc cancels a pending stop confirmation, else dismisses.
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

    private void OnRootKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != Windows.System.VirtualKey.Escape)
        {
            return;
        }
        args.Handled = true;
        if (_confirmingRow is { } row)
        {
            CancelConfirmation(row);
            return;
        }
        Close();
    }

    // MARK: - Inline stop confirmation (SYSTEM.md §4)

    private void OnStopClicked(object sender, RoutedEventArgs e)
    {
        if (FindRowRoot(sender) is not { } row)
        {
            return;
        }
        _confirmingRow = row;
        SetRowMode(row, confirming: true);
        if (FindDescendant(row, "ConfirmCancelButton") is Button cancel)
        {
            cancel.Focus(FocusState.Keyboard); // safe choice has focus; Enter cancels
        }
    }

    private void OnCancelStopClicked(object sender, RoutedEventArgs e)
    {
        if (_confirmingRow is { } row)
        {
            CancelConfirmation(row);
        }
    }

    private async void OnConfirmStopClicked(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: PortEntry port })
        {
            return;
        }
        if (_confirmingRow is { } row)
        {
            CancelConfirmation(row);
        }
        // The inline confirmation IS the user confirmation, including for
        // system-owned processes; the runtime still enforces its policy.
        await Runtime.StopPortProcessAsync(port, userConfirmedSystemProcess: true);
    }

    private void CancelConfirmation(FrameworkElement row)
    {
        _confirmingRow = null;
        SetRowMode(row, confirming: false);
    }

    private static void SetRowMode(DependencyObject rowRoot, bool confirming)
    {
        if (FindDescendant(rowRoot, "RowContent") is FrameworkElement content)
        {
            content.Visibility = confirming ? Visibility.Collapsed : Visibility.Visible;
        }
        if (FindDescendant(rowRoot, "RowConfirm") is FrameworkElement confirm)
        {
            confirm.Visibility = confirming ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    /// <summary>Walks up from the clicked control to the row's template root.</summary>
    private static DependencyObject? FindRowRoot(object? clicked)
    {
        if (clicked is not DependencyObject start)
        {
            return null;
        }
        var current = start;
        while (current is not null)
        {
            if (current is FrameworkElement { Name: "PortRowRoot" })
            {
                return current;
            }
            current = VisualTreeHelper.GetParent(current);
        }
        return null;
    }

    private static DependencyObject? FindDescendant(DependencyObject root, string name)
    {
        var count = VisualTreeHelper.GetChildrenCount(root);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is FrameworkElement { Name: var childName } && childName == name)
            {
                return child;
            }
            if (FindDescendant(child, name) is { } match)
            {
                return match;
            }
        }
        return null;
    }

    // MARK: - Footer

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
