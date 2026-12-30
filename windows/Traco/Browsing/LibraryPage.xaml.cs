using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco.Browsing;

/// <summary>The manga of the library, by category.</summary>
internal sealed partial class LibraryPage : UserControl, IScreen
{
    private readonly LibraryModel library;
    private readonly UpdatesModel updates;
    private readonly IShell shell;
    private readonly ObservableCollection<MangaCard> cards = [];
    private (LibraryFilter Filter, string? Name, int Count)[] filters = [];
    private bool isUpdating;

    public LibraryPage(LibraryModel library, UpdatesModel updates, IShell shell)
    {
        (this.library, this.updates, this.shell) = (library, updates, shell);
        InitializeComponent();
        SearchBox.Text = library.Search;
        Cards.ItemsSource = cards;
    }

    public void Enter()
    {
        library.Changed += Update;
        updates.Changed += UpdateButtons;
        Update();
    }

    public void Leave()
    {
        library.Changed -= Update;
        updates.Changed -= UpdateButtons;
    }

    public void Load() => _ = shell.Load(library, library.Load());

    /// <summary>Asks the sources for new chapters. The progress is in the updates.</summary>
    public async void Refresh()
    {
        if (!updates.IsUpdating && await shell.Try(updates.Update)) shell.Notice(Strings.Get("LookingForChapters"));
    }

    public bool FocusSearch() => SearchBox.Focus(FocusState.Keyboard);

    private void UpdateButtons() => (SearchBox.IsEnabled, UpdateButton.IsEnabled) = (!library.IsEmpty, !library.IsEmpty && !updates.IsUpdating);

    private void Update()
    {
        MangaCard[] shown = [.. library.Shown.Select(MangaCard.Of)];
        cards.Update(shown);
        UpdateFilters();
        UpdateButtons();
        if (library.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!library.IsLoaded) Status.ShowBusy();
        else if (library.IsEmpty) Status.ShowMessage("\uE8F1", Strings.Get("EmptyLibrary"), Strings.Get("EmptyLibraryHelp"));
        else if (shown.Length == 0) Status.ShowMessage("\uE721", Strings.Get("NothingFound"), Strings.Get("NothingFoundHelp"));
        else Status.Hide();
    }

    private void UpdateFilters()
    {
        FilterArea.Visibility = library.Filters.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (library.Filters.SequenceEqual(filters)) return;
        filters = library.Filters;
        isUpdating = true;
        FilterBar.Items.Clear();
        foreach (var (filter, name, count) in filters)
        {
            var item = new SelectorBarItem { Text = $"{name ?? Strings.Get(filter == LibraryFilter.All ? "All" : "Uncategorized")}  {count}" };
            FilterBar.Items.Add(item);
            if (filter == library.Filter) FilterBar.SelectedItem = item;
        }
        isUpdating = false;
    }

    private void FilterWasChosen(SelectorBar sender, SelectorBarSelectionChangedEventArgs e)
    {
        if (!isUpdating && sender.SelectedItem is { } item && sender.Items.IndexOf(item) is >= 0 and var index) library.Choose(filters[index].Filter);
    }

    private void SearchWasChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs e) => library.Find(sender.Text);
    private void UpdateWasClicked(object sender, RoutedEventArgs e) => Refresh();

    private void CardWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is MangaCard card) shell.OpenManga(card.Id, card.Title);
    }

    private void CardIsShown(ListViewBase sender, ContainerContentChangingEventArgs e) => MangaCardView.Prepare(e);
}
