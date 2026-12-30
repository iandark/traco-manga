using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;
using Windows.Graphics;

namespace Traco.Look;

/// <summary>
/// The top of a screen, in the bar of the window: its title at the center and what can be done at the end, before the buttons of
/// the window. Its own buttons are taken out of the area that moves the window.
/// </summary>
public sealed partial class HeaderBar : Panel
{
    /// <summary>As the buttons of the window.</summary>
    public const double BarHeight = 48;
    private const double Edge = 6, Spacing = 6, UsualCaptionWidth = 138, SmallestSearch = 90, WidestSearch = 313, KeptTitle = 200;

    /// <summary>The one on the screen: the window has a single list of what is not to be dragged.</summary>
    private static HeaderBar? current;

    private readonly TextBlock title = new() { FontWeight = FontWeights.Bold, TextTrimming = TextTrimming.CharacterEllipsis, HorizontalAlignment = HorizontalAlignment.Center };
    private readonly TextBlock subtitle = new() { FontSize = 12, Opacity = 0.55, TextTrimming = TextTrimming.CharacterEllipsis, HorizontalAlignment = HorizontalAlignment.Center, Visibility = Visibility.Collapsed };
    private readonly FontIcon startIcon = new() { FontSize = 16 };
    private readonly Button start;
    private readonly StackPanel texts;
    private UIElement center;
    private Action? startAction;
    private RectInt32[] regions = [];

    public HeaderBar()
    {
        Height = BarHeight;
        VerticalAlignment = VerticalAlignment.Top;
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        center = texts = new() { Children = { title, subtitle }, VerticalAlignment = VerticalAlignment.Center };
        start = new() { Content = startIcon, Style = (Style)Application.Current.Resources["FlatIconButton"], Visibility = Visibility.Collapsed };
        start.Click += (_, _) => startAction?.Invoke();
        Children.Add(texts);
        Children.Add(start);
        Loaded += (_, _) =>
        {
            current = this;
            regions = [];
            UpdateRegions();
        };
        Unloaded += (_, _) =>
        {
            if (current != this) return;
            current = null;
            SetRegions([]);
        };
    }

    public string Title { get => title.Text; set => title.Text = value; }

    public string Subtitle
    {
        get => subtitle.Text;
        set => (subtitle.Text, subtitle.Visibility) = (value, value.Length > 0 ? Visibility.Visible : Visibility.Collapsed);
    }

    /// <summary>In the place of the title.</summary>
    public UIElement? TitleContent
    {
        get => center == texts ? null : center;
        set
        {
            if (value is null) return;
            Children[0] = center = value;
        }
    }

    /// <summary>The button before the title, if there is one.</summary>
    public void SetStart(string? glyph, string help = "", Action? action = null)
    {
        startAction = action;
        start.Visibility = glyph is null ? Visibility.Collapsed : Visibility.Visible;
        if (glyph is null) return;
        startIcon.Glyph = glyph;
        AutomationProperties.SetName(start, help);
        ToolTipService.SetToolTip(start, help);
    }

    private double CaptionWidth
    {
        get
        {
            if (Window is not { } window) return UsualCaptionWidth;
            return window.Presenter.Kind == AppWindowPresenterKind.FullScreen ? 0
                : window.TitleBar.RightInset is > 0 and var inset ? inset / XamlRoot.RasterizationScale : UsualCaptionWidth;
        }
    }

    private AppWindow? Window => XamlRoot?.ContentIslandEnvironment is { } environment ? AppWindow.GetFromWindowId(environment.AppWindowId) : null;

    protected override Size MeasureOverride(Size availableSize)
    {
        var width = double.IsInfinity(availableSize.Width) ? 1000 : availableSize.Width;
        start.Measure(new(width, BarHeight));
        var used = start.DesiredSize.Width + 2 * Edge + CaptionWidth + 2 * Spacing;
        SearchEntry? search = null;
        for (var index = 2; index < Children.Count; index++)
        {
            used += Spacing;
            search ??= Children[index] as SearchEntry;
            if (Children[index] is SearchEntry) continue;
            Children[index].Measure(new(width, BarHeight));
            used += Children[index].DesiredSize.Width;
        }
        center.Measure(new(Math.Max(0, width - used - (search is null ? 0 : SmallestSearch)), BarHeight));
        // What is left is for the search, but without taking a short title away.
        if (search is not null)
        {
            var place = Math.Clamp(width - used - Math.Min(center.DesiredSize.Width, KeptTitle), SmallestSearch, WidestSearch);
            search.Width = place;
            search.Measure(new(place, BarHeight));
            center.Measure(new(Math.Max(0, width - used - place), BarHeight));
        }
        return new(width, BarHeight);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var right = finalSize.Width - CaptionWidth - Edge;
        for (var index = Children.Count - 1; index >= 2; index--)
        {
            var width = Children[index].DesiredSize.Width;
            if (width == 0)
            {
                Children[index].Arrange(default);
                continue;
            }
            right -= width;
            Children[index].Arrange(new(right, 0, width, BarHeight));
            right -= Spacing;
        }
        start.Arrange(new(Edge, 0, start.DesiredSize.Width, BarHeight));
        var left = Edge + start.DesiredSize.Width + Spacing;
        var titleWidth = Math.Min(center.DesiredSize.Width, Math.Max(0, right - left));
        // At the center of the whole bar, if there is place.
        center.Arrange(new(Math.Clamp((finalSize.Width - titleWidth) / 2, left, Math.Max(left, right - titleWidth)), 0, titleWidth, BarHeight));
        DispatcherQueue.TryEnqueue(UpdateRegions);
        return finalSize;
    }

    private void UpdateRegions()
    {
        if (current != this || XamlRoot is null) return;
        var scale = XamlRoot.RasterizationScale;
        List<RectInt32> wanted = [];
        foreach (var child in Children)
        {
            if (child == texts || child.Visibility == Visibility.Collapsed || child.ActualSize.X == 0) continue;
            var place = child.TransformToVisual(null).TransformBounds(new(0, 0, child.ActualSize.X, child.ActualSize.Y));
            wanted.Add(new((int)(place.X * scale), (int)(place.Y * scale), (int)Math.Ceiling(place.Width * scale), (int)Math.Ceiling(place.Height * scale)));
        }
        if (wanted.SequenceEqual(regions)) return;
        SetRegions(regions = [.. wanted]);
    }

    private void SetRegions(RectInt32[] places)
    {
        if (Window is { } window) InputNonClientPointerSource.GetForWindowId(window.Id).SetRegionRects(NonClientRegionKind.Passthrough, places);
    }
}
