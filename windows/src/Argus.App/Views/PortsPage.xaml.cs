using Argus.Core.DevTools;
using Argus.Core.Models;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Argus.App.Views;

/// <summary>
/// Ports (ADR-004): listening sockets with project labels and the two-step
/// stop flow. The confirmation <see cref="ContentDialog"/> names the process,
/// PID and port with the safe choice as the default button.
/// </summary>
public sealed partial class PortsPage : Page
{
    private ContentDialog? _dialog;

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

    private async void OnStopClicked(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: PortEntry port })
        {
            return;
        }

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
}
