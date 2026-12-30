using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using WinRT;

namespace Traco.Look;

/// <summary>Where the lists put what they have.</summary>
internal static class Layouts
{
    private const double RowEdge = 16, CardEdge = 16;
    private const double CardSpace = 176, CardHeight = 268;

    /// <summary>The rows at the center, with the bar to scroll at the edge.</summary>
    public static void Center(ListView list, double maximum, double top = 0) => list.SizeChanged += (_, e) =>
    {
        var side = Math.Floor((e.NewSize.Width - Clamp.Width(e.NewSize.Width, maximum)) / 2) + RowEdge;
        list.Padding = new(side, top, side, 24);
    };

    private const double SmallestForPane = 700;

    /// <summary>In a narrow window, what is at the side goes over the rest.</summary>
    public static void Fit(SplitView view, double width) => view.DisplayMode = width < SmallestForPane ? SplitViewDisplayMode.Overlay : SplitViewDisplayMode.Inline;

    /// <summary>As many columns as fit, which share the width.</summary>
    public static void Spread(GridView grid)
    {
        grid.Padding = new(CardEdge, 8, CardEdge, 24);
        grid.SizeChanged += (_, _) => Update();
        // The panel only exists after the first card.
        grid.Loaded += (_, _) => Update();

        void Update()
        {
            if (grid.ItemsPanelRoot is null) return;
            var panel = grid.ItemsPanelRoot.As<ItemsWrapGrid>();
            var width = Math.Max(CardSpace, grid.ActualWidth - 2 * CardEdge);
            (panel.ItemWidth, panel.ItemHeight) = (Math.Floor(width / Math.Floor(width / CardSpace)), CardHeight);
        }
    }
}
