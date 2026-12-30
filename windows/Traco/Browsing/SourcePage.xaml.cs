using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>The manga of a source.</summary>
internal sealed partial class SourcePage : UserControl, IScreen
{
    /// <summary>With as many cards or less after the ones on the screen, the next page is asked for.</summary>
    private const int CardsAhead = 24;

    private readonly SourceModel source;
    private readonly IShell shell;
    private readonly ObservableCollection<MangaCard> cards = [];
    private bool isUpdating;

    public SourcePage(SourceModel source, IShell shell)
    {
        (this.source, this.shell) = (source, shell);
        InitializeComponent();
        var name = Strings.Name(source.Source);
        TitleText.Text = source.Source.IsLocal ? name : $"{name} · {Strings.Language(source.Source.Lang)}";
        AutomationProperties.SetName(Cards, TitleText.Text);
        SearchBox.Text = source.Search;
        if (!source.Source.SupportsLatest) Tabs.Items.Remove(LatestTab);
        Cards.ItemsSource = cards;
        source.Restarted += cards.Clear;
    }

    public void Enter()
    {
        source.Changed += Update;
        Update();
    }

    public void Leave() => source.Changed -= Update;

    /// <summary>What came stays: it may be many pages.</summary>
    public void Load()
    {
        if (!source.IsLoaded) More();
    }

    public void Refresh() => _ = shell.Load(source, source.Restart());
    public bool FocusSearch() => SearchBox.Focus(FocusState.Keyboard);

    private void More() => _ = shell.Load(source, source.LoadMore());

    private void Update()
    {
        foreach (var manga in source.Mangas.Skip(cards.Count)) cards.Add(new(manga.Id, manga.Title, manga.Cover, ""));
        isUpdating = true;
        Tabs.SelectedItem = source.List switch { SourceList.Popular => PopularTab, SourceList.Latest => LatestTab, _ => null };
        isUpdating = false;
        MoreProgress.IsIndeterminate = source.IsLoadingMore && cards.Count > 0;
        MoreProgress.Visibility = MoreProgress.IsIndeterminate ? Visibility.Visible : Visibility.Collapsed;
        if (source.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoadSource"), Strings.Reason(failure), Refresh);
        else if (cards.Count > 0) Status.Hide();
        else if (!source.IsLoaded || source.IsLoadingMore) Status.ShowBusy();
        else Status.ShowMessage("\uE721", Strings.Get("NothingFound"), "");
    }

    private void TabWasChosen(SelectorBar sender, SelectorBarSelectionChangedEventArgs e)
    {
        if (isUpdating || sender.SelectedItem is null) return;
        SearchBox.Text = "";
        _ = shell.Load(source, source.Show(sender.SelectedItem == LatestTab ? SourceList.Latest : SourceList.Popular));
    }

    /// <summary>Without a text, it is back to the popular ones.</summary>
    private void SearchWasAsked(AutoSuggestBox sender, AutoSuggestBoxQuerySubmittedEventArgs e)
    {
        var text = e.QueryText.Trim();
        _ = shell.Load(source, text.Length > 0 ? source.Show(SourceList.Search, text) : source.Show(SourceList.Popular));
    }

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
