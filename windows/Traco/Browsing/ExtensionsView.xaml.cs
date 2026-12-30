using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>The extensions: the ones to update, the installed ones and those that the repositories have.</summary>
internal sealed partial class ExtensionsView : UserControl
{
    private readonly ExtensionsModel extensions;
    private readonly IShell shell;
    private readonly ObservableCollection<Row> rows = [];

    public ExtensionsView(ExtensionsModel extensions, IShell shell)
    {
        (this.extensions, this.shell) = (extensions, shell);
        InitializeComponent();
        ExtensionList.ItemsSource = rows;
        FilterBox.Text = extensions.Search;
    }

    public void Enter()
    {
        extensions.Changed -= Update;
        extensions.Changed += Update;
        Update();
    }

    public void Leave() => extensions.Changed -= Update;
    public void Load() => _ = shell.Load(extensions, extensions.Load());

    /// <summary>Asks the repositories for new versions.</summary>
    public async void Refresh()
    {
        if (!RefreshButton.IsEnabled) return;
        RefreshButton.IsEnabled = false;
        var isDone = await shell.Load(extensions, extensions.Load(isRefreshing: true));
        RefreshButton.IsEnabled = true;
        if (isDone) shell.Notice(extensions.UpdateCount == 0 ? Strings.Get("ExtensionsUpToDate") : Strings.Count("ExtensionUpdates", extensions.UpdateCount));
    }

    private void Update()
    {
        var shown = extensions.Shown;
        rows.Update([.. Enum.GetValues<ExtensionGroup>().Where(shown.Contains).SelectMany(group =>
            shown[group].Select(extension => (Row)new ExtensionRow(extension, extensions.IsBusy(extension)))
                .Prepend(new TitleRow($"{Strings.Get($"Extensions{group}")} · {shown[group].Count()}")))]);
        if (extensions.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!extensions.IsLoaded) Status.ShowBusy();
        else if (rows.Count > 0) Status.Hide();
        else if (extensions.Stores.Length == 0) Status.ShowMessage("\uE7B8", Strings.Get("NoRepositories"), Strings.Get("NoRepositoriesHelp"));
        else Status.ShowMessage("\uE721", Strings.Get("NoExtensions"), Strings.Get("NoExtensionsHelp"));
    }

    private void FilterWasChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs e) => extensions.Find(sender.Text);
    private void RefreshWasClicked(object sender, RoutedEventArgs e) => Refresh();
    private void InstallWasClicked(object sender, RoutedEventArgs e) => Change(sender, ExtensionAction.Install);
    private void UpdateWasClicked(object sender, RoutedEventArgs e) => Change(sender, ExtensionAction.Update);
    private void RemoveWasClicked(object sender, RoutedEventArgs e) => Change(sender, ExtensionAction.Uninstall);

    private async void Change(object sender, ExtensionAction action)
    {
        if (((Button)sender).Tag is ExtensionRow row && await shell.Try(() => extensions.Change(row.Extension, action)))
            shell.Notice(Strings.Format($"Extension{action}Done", row.Name));
    }

    private async void StoresWasClicked(object sender, RoutedEventArgs e) =>
        await new StoresDialog(extensions) { XamlRoot = XamlRoot, RequestedTheme = ActualTheme }.ShowAsync();

    private void RowIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (!e.InRecycleQueue) Rows.Prepare(e, e.Item is ExtensionRow row ? $"{row.Name}, {row.Subtitle}" : ((TitleRow)e.Item).Title);
    }
}
