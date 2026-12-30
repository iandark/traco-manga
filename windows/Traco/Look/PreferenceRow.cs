using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using WinRT;

namespace Traco.Look;

/// <summary>A title, what explains it and, at the end, what changes it.</summary>
public partial class PreferenceRow : RowPanel
{
    private readonly TextBlock title = new() { TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock subtitle = new() { FontSize = 12, Opacity = 0.55, TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };

    public PreferenceRow()
    {
        (MinHeight, ColumnSpacing, Padding) = (54, 12, new(14, 8, 14, 8));
        Style = (Style)Application.Current.Resources["CardRow"];
        ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        var texts = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2, Children = { title, subtitle } };
        SetColumn(texts, 1);
        // Without anything before it, not even the space between the columns.
        texts.Margin = new(-ColumnSpacing, 0, 0, 0);
        Children.Add(texts);
        Loaded += (_, _) => PlaceControls();
    }

    public string Title { get => title.Text; set => title.Text = value; }

    public string Subtitle
    {
        get => subtitle.Text;
        set => (subtitle.Text, subtitle.Visibility) = (value, value.Length > 0 ? Visibility.Visible : Visibility.Collapsed);
    }

    /// <summary>Before the title.</summary>
    public FrameworkElement? Prefix
    {
        get;
        set
        {
            if (field is not null) Children.Remove(field);
            field = value;
            ((FrameworkElement)Children[0]).Margin = new(value is null ? -ColumnSpacing : 0, 0, 0, 0);
            if (value is null) return;
            value.VerticalAlignment = VerticalAlignment.Center;
            Children.Add(value);
        }
    }

    /// <summary>The other children, each one in its column.</summary>
    private void PlaceControls()
    {
        var column = 2;
        foreach (var other in Children.Skip(1).Where(other => other != Prefix))
        {
            var child = other.As<FrameworkElement>();
            if (ColumnDefinitions.Count == column) ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            SetColumn(child, column++);
            child.VerticalAlignment = VerticalAlignment.Center;
            // Who hears the control hears what it is about. A button says by itself what it does.
            if (AutomationProperties.GetName(child).Length == 0) AutomationProperties.SetName(child, Title);
        }
    }
}

/// <summary>A row that does something as a whole.</summary>
public sealed partial class RowButton : Button
{
    public RowButton()
    {
        Style = (Style)Application.Current.Resources["RowButtonStyle"];
        Content = Row;
        Loaded += (_, _) => AutomationProperties.SetName(this, Row.Subtitle.Length > 0 ? $"{Row.Title}, {Row.Subtitle}" : Row.Title);
    }

    public PreferenceRow Row { get; } = new();
    public string Title { get => Row.Title; set => Row.Title = value; }
    public string Subtitle { get => Row.Subtitle; set => Row.Subtitle = value; }

    /// <summary>What shows at its end what it does.</summary>
    public string Glyph { set => Row.Children.Add(new FontIcon { Glyph = value, FontSize = 14, Opacity = 0.7 }); }
}
