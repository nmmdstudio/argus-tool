using Argus.Core.Models;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Argus.App.Views;

/// <summary>
/// Overview: live KPI cards + range selector + sustained-pressure InfoBar
/// (DESIGN.md §1.1, §3.1). The InfoBar is driven from code-behind because
/// its <c>IsOpen</c>/<c>Severity</c> pair has no XAML trigger path.
/// </summary>
public sealed partial class OverviewPage : Page
{
    public OverviewPage()
    {
        InitializeComponent();
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public AppRuntime Runtime => App.Runtime;

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        Runtime.PropertyChanged += OnRuntimePropertyChanged;
        SyncSelectorFromRuntime();
        UpdatePressureInfoBar();
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        Runtime.PropertyChanged -= OnRuntimePropertyChanged;
    }

    private void OnRuntimePropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(AppRuntime.LatestSnapshot))
        {
            UpdatePressureInfoBar();
        }
        else if (e.PropertyName == nameof(AppRuntime.SelectedRange))
        {
            SyncSelectorFromRuntime();
        }
    }

    private void UpdatePressureInfoBar()
    {
        var pressure = Runtime.LatestSnapshot?.Memory.Pressure;
        switch (pressure)
        {
            case MemoryPressure.Critical:
                PressureInfoBar.Severity = InfoBarSeverity.Error;
                PressureInfoBar.Title = "Critical memory pressure";
                PressureInfoBar.IsOpen = true;
                break;
            case MemoryPressure.Warning:
                PressureInfoBar.Severity = InfoBarSeverity.Warning;
                PressureInfoBar.Title = "Elevated memory pressure";
                PressureInfoBar.IsOpen = true;
                break;
            default:
                PressureInfoBar.IsOpen = false;
                break;
        }
    }

    private void OnRangeSelectionChanged(SelectorBar sender, SelectorBarSelectionChangedEventArgs args)
    {
        var index = sender.Items.IndexOf(sender.SelectedItem);
        Runtime.SelectedRange = index switch
        {
            1 => RangeOption.OneHour,
            2 => RangeOption.TwentyFourHours,
            3 => RangeOption.SevenDays,
            4 => RangeOption.ThirtyDays,
            _ => RangeOption.Live,
        };
    }

    private void SyncSelectorFromRuntime()
    {
        var index = Runtime.SelectedRange switch
        {
            RangeOption.OneHour => 1,
            RangeOption.TwentyFourHours => 2,
            RangeOption.SevenDays => 3,
            RangeOption.ThirtyDays => 4,
            _ => 0,
        };
        if (RangeSelector.SelectedItem != RangeSelector.Items[index])
        {
            RangeSelector.SelectedItem = RangeSelector.Items[index];
        }
    }
}
