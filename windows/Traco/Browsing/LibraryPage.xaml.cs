using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Traco.Browsing;

/// <summary>The manga of the library, by category.</summary>
internal sealed partial class LibraryPage : UserControl
{
    private readonly LibraryModel library;
    private readonly ObservableCollection<MangaCard> cards = [];
    private (LibraryFilter Filter, string? Name, int Count)[] filters = [];
    private bool isUpdating;

    public LibraryPage(LibraryModel library)
    {
        this.library = library;
        InitializeComponent();
        Cards.ItemsSource = cards;
        library.Changed += Update;
        Update();
    }

    public event Action<MangaCard>? Chosen;
    public event Action? ReloadAsked;

    private void Update()
    {
        MangaCard[] shown = [.. library.Shown.Select(MangaCard.Of)];
        cards.Update(shown);
        UpdateFilters();
        SearchBox.IsEnabled = !library.IsEmpty;
        if (library.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), () => ReloadAsked?.Invoke());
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
    private void ReloadWasClicked(object sender, RoutedEventArgs e) => ReloadAsked?.Invoke();

    private void SearchWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e) => e.Handled = SearchBox.Focus(FocusState.Keyboard);

    private void CardWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is MangaCard card) Chosen?.Invoke(card);
    }

    private void CardIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (e.InRecycleQueue || e.Item is not MangaCard card) return;
        AutomationProperties.SetName(e.ItemContainer, card.Description);
        ToolTipService.SetToolTip(e.ItemContainer, card.Tip);
    }
}
