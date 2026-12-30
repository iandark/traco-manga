using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco.Look;

/// <summary>A section in the bar at the side.</summary>
public sealed partial class SideItem : RadioButton
{
    public SideItem() => Style = (Style)Application.Current.Resources["SideItemStyle"];

    public string Glyph { get; set; } = "";
    public string Text { get; set; } = "";

    /// <summary>It was asked for while it was already the chosen one.</summary>
    public event Action? ChosenAgain;

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        ((FontIcon)GetTemplateChild("Icon")).Glyph = Glyph;
        ((TextBlock)GetTemplateChild("Label")).Text = Text;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(this, Text);
    }

    protected override void OnToggle()
    {
        if (IsChecked == true) ChosenAgain?.Invoke();
        base.OnToggle();
    }
}
