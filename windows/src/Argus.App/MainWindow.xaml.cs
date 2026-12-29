using Argus.App.Views;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;

namespace Argus.App;

/// <summary>
/// Dashboard shell (DESIGN.md §3.1): 1200 × 800 default, Mica (BaseAlt)
/// backdrop with the Windows 10 solid fallback handled by the system,
/// TitleBar control, left NavigationView grouped per SYSTEM.md §3.1
/// (Machine · AI · Fleet · Me), and a Ctrl+K quick-jump into the search box.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const int DefaultWidth = 1200;
    private const int DefaultHeight = 800;
    private bool _appliedDefaultSize;

    /// <summary>Quick-jump targets behind Ctrl+K (SYSTEM.md §4 command palette).</summary>
    private static readonly (string Label, string Tag)[] QuickJumpTargets =
    [
        ("Overview", "overview"),
        ("Hardware", "hardware"),
        ("Ports", "ports"),
        ("Updates", "updates"),
        ("Local AI", "localai"),
        ("Devices", "fleet"),
        ("Remote / Host", "remotehost"),
        ("Settings", "settings"),
    ];

    public MainWindow()
    {
        InitializeComponent();

        // Mica is Windows 11 only; on Windows 10 the window falls back to a
        // solid theme colour (DESIGN.md §3.1) — designed for both.
        SystemBackdrop = new MicaBackdrop { Kind = MicaBackdropKind.BaseAlt };
        ExtendsContentIntoTitleBar = true;
        Activated += OnFirstActivated;

        ContentFrame.Navigated += (_, _) => UpdateSelectionFromFrame();
    }

    /// <summary>Applies the 1200×800 default size once, in physical pixels.</summary>
    private void OnFirstActivated(object sender, WindowActivatedEventArgs args)
    {
        if (_appliedDefaultSize || args.WindowActivationState == ActivationState.Deactivated)
        {
            return;
        }
        _appliedDefaultSize = true;
        var scale = Content?.XamlRoot?.RasterizationScale ?? 1.0;
        AppWindow.Resize(new SizeInt32(
            Width: (int)(DefaultWidth * scale),
            Height: (int)(DefaultHeight * scale)));
    }

    private void OnNavItemInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs args)
    {
        if (ReferenceEquals(args.InvokedItem, sender.SettingsItem))
        {
            Navigate(typeof(SettingsPage), "settings");
            return;
        }
        if (args.InvokedItemContainer?.Tag is string tag)
        {
            Navigate(PageForTag(tag), tag);
        }
    }

    private static System.Type PageForTag(string tag) => tag switch
    {
        "overview" => typeof(OverviewPage),
        "hardware" => typeof(HardwarePage),
        "ports" => typeof(PortsPage),
        "updates" => typeof(UpdatesPage),
        "localai" => typeof(LocalAIPage),
        "fleet" => typeof(FleetPage),
        "remotehost" => typeof(RemoteHostPage),
        "settings" => typeof(SettingsPage),
        _ => typeof(OverviewPage),
    };

    public void NavigateToPage(System.Type pageType) =>
        ContentFrame.Navigate(pageType);

    public void NavigateToSettings() =>
        Navigate(typeof(SettingsPage), "settings");

    private void Navigate(System.Type pageType, string tag)
    {
        if (ContentFrame.CurrentSourcePageType == pageType)
        {
            return;
        }
        // Never cache telemetry pages: values update via x:Bind.
        ContentFrame.Navigate(pageType, null, new Microsoft.UI.Xaml.Media.Animation
            .SuppressNavigationTransitionInfo());
    }

    // MARK: - Ctrl+K quick jump (SYSTEM.md §4)

    /// <summary>Ctrl+K lands in the search box; Enter on a match navigates.</summary>
    private void OnQuickJumpInvoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        args.Handled = true;
        SearchBox.Focus(FocusState.Keyboard);
    }

    private void OnSearchQueryChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        if (args.Reason != AutoSuggestionBoxTextChangeReason.UserInput)
        {
            return;
        }
        var query = sender.Text.Trim();
        sender.ItemsSource = query.Length == 0
            ? null
            : QuickJumpTargets
                .Where(target => target.Label.Contains(query, System.StringComparison.OrdinalIgnoreCase))
                .Select(target => target.Label)
                .ToList();
    }

    private void OnSearchQuerySubmitted(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs args)
    {
        if (args.QueryText.Trim() is not { Length: > 0 } query)
        {
            sender.ItemsSource = null;
            return;
        }
        var match = QuickJumpTargets.FirstOrDefault(target =>
            target.Label.Equals(query, System.StringComparison.OrdinalIgnoreCase));
        match ??= QuickJumpTargets.FirstOrDefault(target =>
            target.Label.Contains(query, System.StringComparison.OrdinalIgnoreCase));
        sender.ItemsSource = null;
        sender.Text = string.Empty;
        if (match.Tag is { } tag)
        {
            Navigate(PageForTag(tag), tag);
        }
    }

    private void UpdateSelectionFromFrame()
    {
        var pageType = ContentFrame.CurrentSourcePageType;
        var target = pageType switch
        {
            var type when type == typeof(HardwarePage) => NavHardware,
            var type when type == typeof(PortsPage) => NavPorts,
            var type when type == typeof(UpdatesPage) => NavUpdates,
            var type when type == typeof(LocalAIPage) => NavLocalAI,
            var type when type == typeof(FleetPage) => NavFleet,
            var type when type == typeof(RemoteHostPage) => NavRemoteHost,
            var type when type == typeof(SettingsPage) => (NavigationViewItem?)RootNav.SettingsItem,
            _ => NavOverview,
        };
        if (target is not null && !ReferenceEquals(RootNav.SelectedItem, target))
        {
            RootNav.SelectedItem = target;
        }
    }
}
