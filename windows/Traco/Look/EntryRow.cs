using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Traco.Look;

/// <summary>A row where something is written. It only counts with Enter or with the button that appears once it changes.</summary>
public sealed partial class EntryRow : RowPanel
{
    private readonly TextBox box = new() { Style = (Style)Application.Current.Resources["BareTextBox"], Padding = new(0, 1, 0, 1) };
    private readonly Button apply;
    private readonly string saved;

    public EntryRow(string title, string text = "")
    {
        saved = text;
        (MinHeight, ColumnSpacing, Padding) = (54, 4, new(14, 6, 10, 6));
        Style = (Style)Application.Current.Resources["EntryRowStyle"];
        ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        Children.Add(new StackPanel { VerticalAlignment = VerticalAlignment.Center, Children = { new TextBlock { Text = title, FontSize = 12, Opacity = 0.55 }, box } });
        AutomationProperties.SetName(box, title);
        apply = AddButton("\uE73E", Strings.Get("Save"), Apply);
        apply.Visibility = Visibility.Collapsed;
        box.Text = text;
        box.TextChanged += (_, _) => apply.Visibility = Wanted.Length > 0 && Wanted != saved ? Visibility.Visible : Visibility.Collapsed;
        box.KeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter) return;
            e.Handled = true;
            if (apply.Visibility == Visibility.Visible) Apply();
        };
    }

    /// <summary>With what was written, without spaces around.</summary>
    public event Action<string>? Applied;

    private string Wanted => box.Text.Trim();

    public void Clear() => box.Text = "";

    /// <summary>After the others.</summary>
    public Button AddButton(string glyph, string help, Action act, bool isEnabled = true)
    {
        var button = new Button { Style = (Style)Application.Current.Resources["FlatIconButton"], Content = new FontIcon { Glyph = glyph, FontSize = 15 }, IsEnabled = isEnabled };
        AutomationProperties.SetName(button, help);
        ToolTipService.SetToolTip(button, help);
        button.Click += (_, _) => act();
        ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        SetColumn(button, ColumnDefinitions.Count - 1);
        Children.Add(button);
        return button;
    }

    private void Apply() => Applied?.Invoke(Wanted);
}
