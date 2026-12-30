using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Traco.Look;

/// <summary>One after the other, in as many lines as needed.</summary>
public sealed partial class WrapPanel : Panel
{
    private const double Spacing = 6;

    protected override Size MeasureOverride(Size availableSize)
    {
        foreach (var child in Children) child.Measure(availableSize);
        return Place(availableSize.Width, isArranging: false);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        Place(finalSize.Width, isArranging: true);
        return finalSize;
    }

    private Size Place(double width, bool isArranging)
    {
        double x = 0, y = 0, line = 0, widest = 0;
        foreach (var child in Children)
        {
            var size = child.DesiredSize;
            if (x > 0 && x + size.Width > width)
            {
                y += line + Spacing;
                (x, line) = (0, 0);
            }
            if (isArranging) child.Arrange(new(x, y, Math.Min(size.Width, width), size.Height));
            x += size.Width + Spacing;
            line = Math.Max(line, size.Height);
            widest = Math.Max(widest, x - Spacing);
        }
        return new(widest, y + line);
    }
}
