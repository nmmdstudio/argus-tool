using Argus.Core.Models;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Argus.App.Views;

/// <summary>
/// Ports (ADR-004): listening sockets with project labels. Stop is two-step
/// without a modal (SYSTEM.md §4): the row button reveals an inline
/// confirmation naming the process and PID; the destructive button carries
/// the critical brush and the safe choice starts with focus.
/// </summary>
public sealed partial class PortsPage : Page
{
    public PortsPage()
    {
        InitializeComponent();
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public AppRuntime Runtime => App.Runtime;

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        Runtime.PropertyChanged += OnRuntimePropertyChanged;
        UpdateEmptyState();
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        Runtime.PropertyChanged -= OnRuntimePropertyChanged;
    }

    private void OnRuntimePropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(AppRuntime.Ports))
        {
            UpdateEmptyState();
        }
    }

    private void UpdateEmptyState() =>
        EmptyState.Visibility = Runtime.Ports.Count == 0
            ? Visibility.Visible
            : Visibility.Collapsed;

    private void OnRescanClicked(object sender, RoutedEventArgs e) =>
        Runtime.RescanPorts();

    // MARK: - Inline stop confirmation (SYSTEM.md §4)

    private void OnStopClicked(object sender, RoutedEventArgs e)
    {
        if (FindRowRoot(sender) is not { } row)
        {
            return;
        }
        SetRowMode(row, confirming: true);
        if (FindDescendant(row, "ConfirmCancelButton") is Button cancel)
        {
            cancel.Focus(FocusState.Keyboard); // safe choice has focus; Enter cancels
        }
    }

    private void OnCancelStopClicked(object sender, RoutedEventArgs e)
    {
        if (FindRowRoot(sender) is { } row)
        {
            SetRowMode(row, confirming: false);
        }
    }

    private async void OnConfirmStopClicked(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: PortEntry port })
        {
            return;
        }
        if (FindRowRoot(sender) is { } row)
        {
            SetRowMode(row, confirming: false);
        }
        // The inline confirmation IS the user confirmation, including for
        // system-owned processes; the runtime still enforces its policy.
        await Runtime.StopPortProcessAsync(port, userConfirmedSystemProcess: true);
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
}
