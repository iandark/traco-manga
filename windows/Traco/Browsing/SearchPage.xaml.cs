using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>What each source found.</summary>
internal sealed partial class SearchPage : UserControl, IScreen
{
    private readonly SearchModel search;
    private readonly LibraryMarks marks;
    private readonly IShell shell;
    private readonly ObservableCollection<SearchRow> rows = [];
    private readonly bool isReady;

    public SearchPage(SearchModel search, LibraryMarks marks, IShell shell)
    {
        (this.search, this.marks, this.shell) = (search, marks, shell);
        InitializeComponent();
        Bar.Title = $"“{search.Text}”";
        AutomationProperties.SetName(GroupList, Bar.Title);
        AdultSwitch.IsOn = search.ShowsAdult;
        foreach (var order in Enum.GetValues<SearchOrder>()) OrderBox.Items.Add(Strings.Get($"Order{order}"));
        OrderBox.SelectedIndex = 0;
        GroupList.ItemsSource = rows;
        isReady = true;
    }

    public HeaderBar Header => Bar;

    public void Enter()
    {
        marks.Changed += Update;
        search.Changed += Update;
        Update();
    }

    public void Leave()
    {
        search.Changed -= Update;
        marks.Changed -= Update;
        search.Pause();
    }

    public void Load() => search.Resume();

    private void Update()
    {
        rows.Update([.. search.Groups.Where(group => group.Shown.Length > 0).Select(Create)]);
        var isSearching = search.Done < search.Total;
        // With all of them there, the first time: the options are about the results.
        if (!isSearching) OptionsButton.IsEnabled = true;
        ProgressArea.Visibility = isSearching || search.Checking > 0 ? Visibility.Visible : Visibility.Collapsed;
        ProgressText.Text = isSearching ? Strings.Format("SearchingSources", search.Total - search.Done, search.Total) : Strings.Count("CheckingResults", search.Checking);
        // Hidden, it would go on moving.
        Progress.IsIndeterminate = !isSearching && search.Checking > 0;
        (Progress.Maximum, Progress.Value) = (Math.Max(1, search.Total), search.Done);
        SummaryText.Text = Summary(isSearching);
    }

    private SearchRow Create(SearchGroup group)
    {
        List<string> parts = [Strings.Language(group.Source.Lang), Strings.Count("Results", group.Shown.Length)];
        if (group.Counts.Adult > 0) parts.Add(Strings.Count("HiddenAdults", group.Counts.Adult));
        if (group.Counts.Unchecked > 0) parts.Add(Strings.Format("AwaitingCheck", group.Counts.Unchecked));
        if (group.Counts.Unanswered > 0) parts.Add(Strings.Format("Unanswered", group.Counts.Unanswered));
        return new(group.Source, Strings.Name(group.Source), string.Join(" · ", parts), [.. group.Shown.Select(manga =>
            new MangaCard(manga.Id, manga.Title, manga.Cover, "", InLibrary: marks.Has(manga), Caption: search.ChaptersOf(manga) is { } count ? Strings.Count("Chapters", count) : ""))]);
    }

    private string Summary(bool isSearching)
    {
        List<string> lines = [];
        if (!isSearching && search.Checking == 0 && rows.Count == 0) lines.Add(Strings.Get("NoResults"));
        if (search.Empty.Count > 0) lines.Add(Strings.Format("NoResultsIn", string.Join(", ", search.Empty.Select(Strings.Name))));
        // By reason: the many languages of a source that is down make a single line.
        lines.AddRange(search.Failed.GroupBy(failed => Strings.Reason(failed.Failure), failed => Strings.Name(failed.Source))
            .Select(group => $"{string.Join(", ", group)}: {group.Key}"));
        return string.Join('\n', lines);
    }

    private void OptionWasChanged(object sender, RoutedEventArgs e)
    {
        if (isReady) search.Choose(AdultSwitch.IsOn, ChaptersSwitch.IsOn, (SearchOrder)OrderBox.SelectedIndex);
    }

    private void OptionsWereClicked(object sender, RoutedEventArgs e) => Split.IsPaneOpen = OptionsButton.IsChecked == true;
    private void PaneWasClosed(SplitView sender, object e) => OptionsButton.IsChecked = false;
    private void SizeWasChanged(object sender, SizeChangedEventArgs e) => Layouts.Fit(Split, e.NewSize.Width);
    private void AddWasAsked(MangaCard card) => shell.AddToLibrary(card);
    private void MangaWasAsked(MangaCard card) => shell.OpenManga(card.Id, card.Title);
    private void SourceWasAsked(Source source) => shell.OpenSource(source, search.Text);

    private void GroupIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (e.InRecycleQueue || e.Item is not SearchRow row) return;
        // What is chosen is inside it.
        e.ItemContainer.IsTabStop = false;
        AutomationProperties.SetName(e.ItemContainer, $"{row.Name}, {row.Subtitle}");
    }
}
