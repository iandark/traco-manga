using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;

namespace Traco.Look;

/// <summary>Rows about the same thing, in a card with a title over it.</summary>
[ContentProperty(Name = nameof(Rows))]
public sealed partial class PreferenceGroup : UserControl
{
    private readonly TextBlock title = new() { FontWeight = FontWeights.Bold, TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly TextBlock description = new() { FontSize = 12, Opacity = 0.55, TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly StackPanel list = new() { Margin = new(0, 6, 0, 0) };

    public PreferenceGroup()
    {
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
        Content = new StackPanel { Spacing = 2, Children = { title, description, list } };
        Loaded += (_, _) => Update();
    }

    public UIElementCollection Rows => list.Children;

    public string Title
    {
        get => title.Text;
        set => (title.Text, title.Visibility) = (value, value.Length > 0 ? Visibility.Visible : Visibility.Collapsed);
    }

    public string Description
    {
        get => description.Text;
        set => (description.Text, description.Visibility) = (value, value.Length > 0 ? Visibility.Visible : Visibility.Collapsed);
    }

    /// <summary>After its rows change.</summary>
    public void Update()
    {
        RowPanel[] rows = [.. list.Children.Where(row => row.Visibility == Visibility.Visible).Select(row => row as RowPanel ?? (row as RowButton)?.Row).OfType<RowPanel>()];
        for (var index = 0; index < rows.Length; index++)
            rows[index].Ends = (index == 0 ? RowEnds.First : 0) | (index == rows.Length - 1 ? RowEnds.Last : 0);
    }
}
