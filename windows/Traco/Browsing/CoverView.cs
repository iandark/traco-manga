using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Traco.Decoding;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>A cover, which loads when it is on the screen. Give it a width and a height.</summary>
public sealed partial class CoverView : Grid
{
    private readonly Image image = new() { Stretch = Stretch.UniformToFill, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly FontIcon missing = new() { Glyph = "\uE8B9", FontSize = 32, Opacity = 0.5, Visibility = Visibility.Collapsed };
    private CancellationTokenSource? loading;
    private string path = "";

    public CoverView()
    {
        Children.Add(missing);
        Children.Add(image);
        // Who uses a screen reader hears the title next to it.
        AutomationProperties.SetAccessibilityView(this, AccessibilityView.Raw);
        Loaded += (_, _) => Show();
        Unloaded += (_, _) => loading?.Cancel();
    }

    /// <summary>Its address in the server.</summary>
    public string Path
    {
        get => path;
        set
        {
            if (value == path) return;
            path = value;
            image.Source = null;
            if (IsLoaded) Show();
        }
    }

    private async void Show()
    {
        loading?.Cancel();
        missing.Visibility = Visibility.Collapsed;
        if (path.Length == 0 || image.Source is not null) return;
        missing.FontSize = Math.Min(32, Width / 2);
        var scale = XamlRoot.RasterizationScale;
        int width = (int)Math.Ceiling(Width * scale), height = (int)Math.Ceiling(Height * scale);
        if (Covers.Find(path, width) is { } known)
        {
            image.Source = known;
            return;
        }
        var cancellation = loading = new();
        try
        {
            var cover = await Covers.Load(path, width, height, cancellation.Token);
            if (!cancellation.IsCancellationRequested) image.Source = cover;
        }
        catch (OperationCanceledException) { }
        catch (Exception e) when (e is ServerException or DecoderException or IOException)
        {
            if (cancellation.IsCancellationRequested) return;
            missing.Visibility = Visibility.Visible;
            Timing.Log($"cover failed: {e.Message}");
        }
    }
}
