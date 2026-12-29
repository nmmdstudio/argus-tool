using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Argus.App.Views;

/// <summary>Hardware: GPU / NPU / thermal / brightness cards (§1.3 metric.neutral).</summary>
public sealed partial class HardwarePage : Page
{
    public HardwarePage() => InitializeComponent();

    public AppRuntime Runtime => App.Runtime;
}
