using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Traco.Look;

/// <summary>Its child at the center, as wide as Clamp says.</summary>
public sealed partial class ClampPanel : Panel
{
    public double Maximum { get; set; } = 600;

    protected override Size MeasureOverride(Size availableSize)
    {
        double width = double.IsInfinity(availableSize.Width) ? Maximum : availableSize.Width, height = 0;
        foreach (var child in Children)
        {
            child.Measure(new(Clamp.Width(width, Maximum), availableSize.Height));
            height = Math.Max(height, child.DesiredSize.Height);
        }
        return new(width, height);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var width = Clamp.Width(finalSize.Width, Maximum);
        foreach (var child in Children) child.Arrange(new(Math.Floor((finalSize.Width - width) / 2), 0, width, finalSize.Height));
        return finalSize;
    }
}
