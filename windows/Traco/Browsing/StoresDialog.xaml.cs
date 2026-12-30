using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>The repositories where the extensions come from.</summary>
internal sealed partial class StoresDialog : ContentDialog
{
    private readonly ExtensionsModel extensions;

    public StoresDialog(ExtensionsModel extensions)
    {
        this.extensions = extensions;
        InitializeComponent();
        Update();
    }

    private void Update()
    {
        List.Children.Clear();
        foreach (var store in extensions.Stores) List.Children.Add(Create(store));
    }

    private Grid Create(ExtensionStore store)
    {
        var name = new TextBlock { Text = string.IsNullOrWhiteSpace(store.Name) ? Strings.Get("Repository") : store.Name, TextTrimming = TextTrimming.CharacterEllipsis };
        var address = new TextBlock
        {
            Text = store.IndexUrl, TextTrimming = TextTrimming.CharacterEllipsis, IsTextSelectionEnabled = true, Opacity = 0.7,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], TextWrapping = TextWrapping.NoWrap,
        };
        var remove = new Button { Content = Strings.Get("Remove") };
        AutomationProperties.SetName(remove, $"{Strings.Get("Remove")}, {name.Text}");
        remove.Click += (_, _) => Change(() => extensions.RemoveStore(store.IndexUrl));
        Grid.SetColumn(remove, 1);
        return new()
        {
            ColumnSpacing = 8, ColumnDefinitions = { new() { Width = new(1, GridUnitType.Star) }, new() { Width = GridLength.Auto } },
            Children = { new StackPanel { Children = { name, address } }, remove },
        };
    }

    private async void Change(Func<Task> change)
    {
        SetBusy(true);
        FailureText.Visibility = Visibility.Collapsed;
        try
        {
            await change();
            AddressBox.Text = "";
        }
        catch (ServerException e) { (FailureText.Text, FailureText.Visibility) = (Strings.Format("ErrorWith", Strings.Reason(e)), Visibility.Visible); }
        SetBusy(false);
        Update();
    }

    private void SetBusy(bool isBusy)
    {
        Progress.Visibility = isBusy ? Visibility.Visible : Visibility.Collapsed;
        (AddressBox.IsEnabled, AddButton.IsEnabled) = (!isBusy, !isBusy);
        foreach (var row in List.Children) row.IsHitTestVisible = !isBusy;
    }

    private void Add()
    {
        if (AddressBox.Text.Trim() is { Length: > 0 } address) Change(() => extensions.AddStore(address));
    }

    private void AddWasClicked(object sender, RoutedEventArgs e) => Add();

    private void KeyWasPressed(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Enter) return;
        e.Handled = true;
        Add();
    }
}
