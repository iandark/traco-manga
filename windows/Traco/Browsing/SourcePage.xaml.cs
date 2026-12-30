using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>The manga of a source.</summary>
internal sealed partial class SourcePage : UserControl, IScreen
{
    /// <summary>With as many cards or less after the ones on the screen, the next page is asked for.</summary>
    private const int CardsAhead = 24;

    private readonly SourceModel source;
    private readonly LibraryMarks marks;
    private readonly IShell shell;
    private readonly ObservableCollection<MangaCard> cards = [];
    private bool isUpdating;

    public SourcePage(SourceModel source, LibraryMarks marks, IShell shell)
    {
        (this.source, this.marks, this.shell) = (source, marks, shell);
        InitializeComponent();
        Bar.Title = Strings.Name(source.Source);
        if (!source.Source.IsLocal) Bar.Subtitle = Strings.Language(source.Source.Lang);
        AutomationProperties.SetName(Cards, Bar.Title);
        SearchBox.Submitted += SearchWasAsked;
        Layouts.Spread(Cards);
        SearchBox.Text = source.Search;
        if (!source.Source.SupportsLatest) LatestTab.Visibility = Visibility.Collapsed;
        Cards.ItemsSource = cards;
        source.Restarted += cards.Clear;
    }

    public HeaderBar Header => Bar;

    public void Enter()
    {
        marks.Changed += UpdateMarks;
        UpdateMarks();
        source.Changed += Update;
        Update();
    }

    public void Leave()
    {
        source.Changed -= Update;
        marks.Changed -= UpdateMarks;
    }

    /// <summary>What came stays: it may be many pages.</summary>
    public void Load()
    {
        if (!source.IsLoaded) More();
    }

    public void Refresh() => _ = shell.Load(source, source.Restart());
    public bool FocusSearch() => SearchBox.FocusText();

    private void More() => _ = shell.Load(source, source.LoadMore());

    private void Update()
    {
        foreach (var manga in source.Mangas.Skip(cards.Count)) cards.Add(new(manga.Id, manga.Title, manga.Cover, "", InLibrary: marks.Has(manga)));
        isUpdating = true;
        // A search is none of them.
        (PopularTab.IsChecked, LatestTab.IsChecked) = (source.List == SourceList.Popular, source.List == SourceList.Latest);
        isUpdating = false;
        MoreProgress.IsIndeterminate = source.IsLoadingMore && cards.Count > 0;
        MoreProgress.Visibility = MoreProgress.IsIndeterminate ? Visibility.Visible : Visibility.Collapsed;
        if (source.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoadSource"), Strings.Reason(failure), Refresh);
        else if (cards.Count > 0) Status.Hide();
        else if (!source.IsLoaded || source.IsLoadingMore) Status.ShowBusy();
        else Status.ShowMessage("\uE721", Strings.Get("NothingFound"), "");
    }

    /// <summary>What is in the library may have changed in another screen.</summary>
    private void UpdateMarks()
    {
        for (var index = 0; index < cards.Count; index++)
            if (marks.Has(source.Mangas[index]) is var isThere && cards[index].InLibrary != isThere) cards[index] = cards[index] with { InLibrary = isThere };
    }

    private void AddWasAsked(MangaCard card) => shell.AddToLibrary(card);

    private void TabWasChosen(object sender, RoutedEventArgs e)
    {
        if (isUpdating) return;
        SearchBox.Text = "";
        _ = shell.Load(source, source.Show(LatestTab.IsChecked == true ? SourceList.Latest : SourceList.Popular));
    }

    /// <summary>Without a text, it is back to the popular ones.</summary>
    private void SearchWasAsked(string text) =>
        _ = shell.Load(source, text.Length > 0 ? source.Show(SourceList.Search, text) : source.Show(SourceList.Popular));

    private void CardWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is MangaCard card) shell.OpenManga(card.Id, card.Title);
    }

    private void CardIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        MangaCardView.Prepare(e);
        if (!e.InRecycleQueue && e.ItemIndex + CardsAhead >= cards.Count) DispatcherQueue.TryEnqueue(More);
    }
}
