using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Argus.App.Views;

/// <summary>Updates: outdated winget/scoop packages, checked on demand.</summary>
public sealed partial class UpdatesPage : Page
{
    public UpdatesPage() => InitializeComponent();

    public AppRuntime Runtime => App.Runtime;

    private async void OnCheckUpdatesClicked(object sender, RoutedEventArgs e) =>
        await Runtime.CheckForUpdatesAsync();
}
