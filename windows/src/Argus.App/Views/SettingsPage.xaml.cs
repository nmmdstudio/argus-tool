using Argus.Core.Storage;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;

namespace Argus.App.Views;

/// <summary>Settings: launch-at-login, analytics opt-out, storage + export.</summary>
public sealed partial class SettingsPage : Page
{
    private bool _syncingToggles;

    public SettingsPage()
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
        if (e.PropertyName is nameof(AppRuntime.AnalyticsOptOut)
            or nameof(AppRuntime.LaunchAtLoginEnabled)
            or nameof(AppRuntime.Density))
        {
            SyncToggles();
        }
    }

    private void SyncToggles()
    {
        _syncingToggles = true;
        AnalyticsToggle.IsOn = Runtime.AnalyticsOptOut;
        LaunchAtLoginToggle.IsOn = Runtime.LaunchAtLoginEnabled;
        DensitySelector.SelectedIndex = Runtime.Density == DensityOption.Dense ? 1 : 0;
        _syncingToggles = false;
    }

    private void OnAnalyticsToggled(object sender, RoutedEventArgs e)
    {
        if (_syncingToggles)
        {
            return;
        }
        Runtime.AnalyticsOptOut = ((ToggleSwitch)sender).IsOn;
        // The runtime persists the choice (app_config.analytics_opt_out).
        SyncToggles();
    }

    private void OnLaunchAtLoginToggled(object sender, RoutedEventArgs e)
    {
        if (_syncingToggles)
        {
            return;
        }
        Runtime.SetLaunchAtLogin(((ToggleSwitch)sender).IsOn);
        SyncToggles();
    }

    /// <summary>Density (SYSTEM.md §6): Calm default, Dense packs rows; persisted via AppRuntime.</summary>
    private void OnDensitySelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingToggles)
        {
            return;
        }
        Runtime.Density = DensitySelector.SelectedIndex == 1
            ? DensityOption.Dense
            : DensityOption.Calm;
    }

    private async void OnExportCsvClicked(object sender, RoutedEventArgs e) =>
        await ExportAsync(asJson: false);

    private async void OnExportJsonClicked(object sender, RoutedEventArgs e) =>
        await ExportAsync(asJson: true);

    private async Task ExportAsync(bool asJson)
    {
        var content = await Runtime.ExportAsync(asJson);
        var extension = asJson ? "json" : "csv";
        var picker = new FileSavePicker { SuggestedFileName = Runtime.SuggestedExportFilename(extension) };
        picker.FileTypeChoices.Add(asJson ? "JSON export" : "CSV export", [extension]);
        // WinUI 3 needs a window handle for the picker (unpackaged).
        var handle = WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindow);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, handle);
        var file = await picker.PickSaveFileAsync();
        if (file is not null)
        {
            await Windows.Storage.FileIO.WriteTextAsync(file, content);
        }
    }
}
