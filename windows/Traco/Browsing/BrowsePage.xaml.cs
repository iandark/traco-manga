using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco.Browsing;

/// <summary>The sources, by language, and the extensions that bring them.</summary>
internal sealed partial class BrowsePage : UserControl, IScreen
{
    private readonly SourcesModel sources;
    private readonly ExtensionsModel extensions;
    private readonly SourceFilter filter;
    private readonly string localFolder;
    private readonly IShell shell;
    private readonly ObservableCollection<Row> rows = [];
    private ExtensionsView? extensionsView;
    private bool isActive, isUpdating;

    /// <param name="localFolder">Where the server looks for the manga of the computer.</param>
    public BrowsePage(Sections sections, string localFolder, IShell shell)
    {
        (sources, extensions, filter, this.localFolder, this.shell) = (sections.Sources, sections.Extensions, sections.Filter, localFolder, shell);
        InitializeComponent();
        SourceList.ItemsSource = rows;
    }

    private bool ShowsExtensions => Tabs.SelectedItem == ExtensionsTab;

    public void Enter()
    {
        isActive = true;
        sources.Changed += Update;
        Update();
        if (ShowsExtensions) extensionsView!.Enter();
    }

    public void Leave()
    {
        isActive = false;
        sources.Changed -= Update;
        extensionsView?.Leave();
    }

    public void Load()
    {
        _ = shell.Load(sources, sources.Load());
        if (ShowsExtensions) extensionsView!.Load();
    }

    public void Refresh()
    {
        if (ShowsExtensions) extensionsView!.Refresh(); else Load();
    }

    public bool FocusSearch() => SearchBox.Focus(FocusState.Keyboard);

    private void Update()
    {
        List<Row> wanted = [];
        // The sources come by name, with the one of the computer first.
        foreach (var group in sources.Shown.GroupBy(source => source.Lang).OrderBy(group => !group.First().IsLocal)
            .ThenBy(group => Strings.Language(group.Key), StringComparer.CurrentCultureIgnoreCase))
        {
            wanted.Add(new TitleRow(Strings.Language(group.Key)));
            wanted.AddRange(group.Select(source => new SourceRow(source, Strings.Name(source),
                source.IsLocal ? Strings.Format("FilesIn", localFolder) : source.SupportsLatest ? Strings.Get("PopularAndLatest") : "")));
        }
        rows.Update(wanted);
        if (sources.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!sources.IsLoaded) Status.ShowBusy();
        else if (rows.Count == 0) Status.ShowMessage("\uE774", Strings.Get("NoSources"), Strings.Get("NoSourcesHelp"));
        else Status.Hide();
    }

    private void TabWasChosen(SelectorBar sender, SelectorBarSelectionChangedEventArgs e)
    {
        if (ExtensionArea is null) return;
        (SourceArea.Visibility, ExtensionArea.Visibility) = ShowsExtensions ? (Visibility.Collapsed, Visibility.Visible) : (Visibility.Visible, Visibility.Collapsed);
        if (!isActive) return;
        extensionsView?.Leave();
        if (!ShowsExtensions)
        {
            Load();
            return;
        }
        if (extensionsView is null) ExtensionArea.Children.Add(extensionsView = new(extensions, shell));
        extensionsView.Enter();
        extensionsView.Load();
    }

    private void SearchWasAsked(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs e)
    {
        var text = e.QueryText.Trim();
        if (text.Length == 0 || !sources.IsLoaded) return;
        if (sources.Shown is { Length: > 0 } asked) shell.OpenSearch(text, asked);
        else shell.Notice(Strings.Get("NoSources"));
    }

    private void SourceWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is SourceRow row) shell.OpenSource(row.Source);
    }

    private void FilterIsOpening(object? sender, object e)
    {
        isUpdating = true;
        AdultSwitch.IsOn = filter.ShowsAdult;
        LanguageList.Children.Clear();
        foreach (var language in filter.Choices(sources.Languages.Concat(extensions.Languages)))
        {
            var box = new CheckBox { Content = Strings.Language(language), IsChecked = filter.Languages.Contains(language) };
            box.Click += (_, _) => filter.Show(language, box.IsChecked == true);
            LanguageList.Children.Add(box);
        }
        isUpdating = false;
    }

    private void AdultWasToggled(object sender, RoutedEventArgs e)
    {
        if (!isUpdating) filter.ShowsAdult = AdultSwitch.IsOn;
    }

    private void RowIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (!e.InRecycleQueue) Rows.Prepare(e, e.Item is SourceRow row ? row.Name : ((TitleRow)e.Item).Title);
    }
}
