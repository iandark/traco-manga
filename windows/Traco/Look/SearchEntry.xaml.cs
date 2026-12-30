using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Traco.Look;

/// <summary>Where a search is written.</summary>
public sealed partial class SearchEntry : UserControl
{
    public SearchEntry() => InitializeComponent();

    public event Action<string>? Changed;
    /// <summary>With Enter, without spaces around.</summary>
    public event Action<string>? Submitted;

    public string Text { get => Box.Text; set => Box.Text = value; }

    public string Placeholder
    {
        get => Box.PlaceholderText;
        set
        {
            Box.PlaceholderText = value;
            AutomationProperties.SetName(Box, value);
        }
    }

    public bool FocusText()
    {
        Box.SelectAll();
        return Box.Focus(FocusState.Keyboard);
    }

    private void TextWasChanged(object sender, TextChangedEventArgs e) => Changed?.Invoke(Box.Text);

    private void KeyWasPressed(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter) return;
        e.Handled = true;
        Submitted?.Invoke(Box.Text.Trim());
    }

    private void FocusHasCome(object sender, RoutedEventArgs e) => Ring.Opacity = 1;
    private void FocusHasGone(object sender, RoutedEventArgs e) => Ring.Opacity = 0;
    private void EnabledWasChanged(object sender, DependencyPropertyChangedEventArgs e) => Root.Opacity = IsEnabled ? 1 : 0.5;
}
