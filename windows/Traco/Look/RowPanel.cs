using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace Traco.Look;

/// <summary>Where a row is in its group: the ends are rounded, and there is a line between two of them.</summary>
[Flags]
public enum RowEnds { None = 0, First = 1, Last = 2, Both = First | Last }

/// <summary>A row that shows when the pointer is over it. Its style says whether it is part of a card.</summary>
public partial class RowPanel : Grid
{
    private const double Radius = 12;

    public static readonly DependencyProperty HoverBackgroundProperty =
        DependencyProperty.Register(nameof(HoverBackground), typeof(Brush), typeof(RowPanel), new(null));

    private bool isOver, hasFocus;

    public RowPanel()
    {
        PointerEntered += (_, _) => Show(isOver: true, hasFocus);
        PointerExited += (_, _) => Show(isOver: false, hasFocus);
        PointerCanceled += (_, _) => Show(isOver: false, hasFocus);
        PointerCaptureLost += (_, _) => Show(isOver: false, hasFocus);
        GotFocus += (_, _) => Show(isOver, hasFocus: true);
        LostFocus += (_, _) => Show(isOver, hasFocus: false);
        // It may be used again for another row.
        Unloaded += (_, _) => Show(isOver: false, hasFocus: false);
    }

    public Brush? HoverBackground
    {
        get => (Brush?)GetValue(HoverBackgroundProperty);
        set => SetValue(HoverBackgroundProperty, value);
    }

    public RowEnds Ends
    {
        get;
        set
        {
            field = value;
            var (top, bottom) = (value.HasFlag(RowEnds.First) ? Radius : 0, value.HasFlag(RowEnds.Last) ? Radius : 0);
            CornerRadius = new(top, top, bottom, bottom);
            BorderThickness = new(0, 0, 0, value.HasFlag(RowEnds.Last) ? 0 : 1);
        }
    }

    /// <summary>Its last child only appears while the row is under the pointer or has the focus.</summary>
    public bool HidesLast
    {
        get;
        set
        {
            field = value;
            UpdateRevealed();
        }
    }

    /// <summary>How visible it is the rest of the time.</summary>
    public double RestOpacity
    {
        get;
        set
        {
            field = value;
            UpdateRevealed();
        }
    }

    private void Show(bool isOver, bool hasFocus)
    {
        if (isOver != this.isOver)
        {
            if (isOver && HoverBackground is { } hover) Background = hover;
            // Back to the one of the style.
            else ClearValue(BackgroundProperty);
        }
        (this.isOver, this.hasFocus) = (isOver, hasFocus);
        UpdateRevealed();
    }

    private void UpdateRevealed()
    {
        if (HidesLast && Children.Count > 0) Children[^1].Opacity = isOver || hasFocus ? 1 : RestOpacity;
    }
}
