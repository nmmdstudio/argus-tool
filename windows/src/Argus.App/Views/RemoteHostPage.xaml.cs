using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Argus.App.Views;

/// <summary>Remote / Host: Tier-1 Host Mode toggles + pairing payload (sync-v1).</summary>
public sealed partial class RemoteHostPage : Page
{
    private bool _syncingToggles;

    public RemoteHostPage()
    {
        InitializeComponent();
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public AppRuntime Runtime => App.Runtime;

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        Runtime.PropertyChanged += OnRuntimePropertyChanged;
        SyncToggles();
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        Runtime.PropertyChanged -= OnRuntimePropertyChanged;
    }

    private void OnRuntimePropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppRuntime.IsHostModeEnabled) or nameof(AppRuntime.AllowRemoteStop))
        {
            SyncToggles();
        }
    }

    private void SyncToggles()
    {
        _syncingToggles = true;
        HostModeToggle.IsOn = Runtime.IsHostModeEnabled;
        AllowStopToggle.IsOn = Runtime.AllowRemoteStop;
        _syncingToggles = false;
    }

    private async void OnHostModeToggled(object sender, RoutedEventArgs e)
    {
        if (_syncingToggles)
        {
            return;
        }
        var toggle = (ToggleSwitch)sender;
        await Runtime.ToggleHostModeAsync(toggle.IsOn);
        SyncToggles(); // reflect the authoritative runtime state
    }

    private async void OnAllowStopToggled(object sender, RoutedEventArgs e)
    {
        if (_syncingToggles)
        {
            return;
        }
        var toggle = (ToggleSwitch)sender;
        await Runtime.SetAllowRemoteStopAsync(toggle.IsOn);
        SyncToggles();
    }

    private async void OnRotateTokenClicked(object sender, RoutedEventArgs e) =>
        await Runtime.RotatePairingTokenAsync();

    private void OnCopyPayloadClicked(object sender, RoutedEventArgs e)
    {
        if (Runtime.PairingJson is not { } json)
        {
            return;
        }
        var package = new DataPackage();
        package.SetText(json);
        package.RequestedOperation = DataPackageOperation.Copy;
        Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
    }
}
