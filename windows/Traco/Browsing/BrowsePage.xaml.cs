using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;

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
        SearchBox.Submitted += SearchWasAsked;
        Layouts.Center(SourceList, 860);
        SourceList.ItemsSource = rows;
    }

    private bool ShowsExtensions => ExtensionsTab.IsChecked == true;

    public HeaderBar Header => Bar;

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

    public bool FocusSearch() => SearchBox.FocusText();

    private void Update()
    {
        List<Row> wanted = [];
        // The sources come by name, with the one of the computer first.
        foreach (var group in sources.Shown.GroupBy(source => source.Lang).OrderBy(group => !group.First().IsLocal)
            .ThenBy(group => Strings.Language(group.Key), StringComparer.CurrentCultureIgnoreCase))
        {
            wanted.AddRange(Row.Group(Strings.Language(group.Key), [.. group.Select(source => new SourceRow(source, Strings.Name(source),
                source.IsLocal ? Strings.Format("FilesIn", localFolder) : source.SupportsLatest ? Strings.Get("PopularAndLatest") : ""))]));
        }
        rows.Update(wanted);
        if (sources.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!sources.IsLoaded) Status.ShowBusy();
        else if (rows.Count == 0) Status.ShowMessage("\uE774", Strings.Get("NoSources"), Strings.Get("NoSourcesHelp"));
        else Status.Hide();
    }

    private void TabWasChosen(object sender, RoutedEventArgs e)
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

    private void SearchWasAsked(string text)
    {
        if (text.Length == 0 || !sources.IsLoaded) return;
        if (sources.Shown is { Length: > 0 } asked) shell.OpenSearch(text, asked);
        else shell.Notice(Strings.Get("NoSources"));
    }

    private void SourceWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is SourceRow row) shell.OpenSource(row.Source);
    }

    private void FilterWasClicked(object sender, RoutedEventArgs e)
    {
        if (FilterButton.IsChecked == true) FillFilter();
        Split.IsPaneOpen = FilterButton.IsChecked == true;
    }

    private void PaneWasClosed(SplitView sender, object e) => FilterButton.IsChecked = false;
    private void SizeWasChanged(object sender, SizeChangedEventArgs e) => Layouts.Fit(Split, e.NewSize.Width);

    private void FillFilter()
    {
        isUpdating = true;
        AdultSwitch.IsOn = filter.ShowsAdult;
        LanguageGroup.Rows.Clear();
        foreach (var language in filter.Choices(sources.Languages.Concat(extensions.Languages)))
        {
            var box = new CheckBox { MinWidth = 0, IsChecked = filter.Languages.Contains(language) };
            AutomationProperties.SetName(box, Strings.Language(language));
            box.Click += (_, _) => filter.Show(language, box.IsChecked == true);
            LanguageGroup.Rows.Add(new PreferenceRow { Title = Strings.Language(language), Prefix = box });
        }
        LanguageGroup.Update();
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
