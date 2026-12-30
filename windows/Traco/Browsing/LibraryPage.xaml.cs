using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;

namespace Traco.Browsing;

/// <summary>The manga of the library, by category.</summary>
internal sealed partial class LibraryPage : UserControl, IScreen
{
    private readonly LibraryModel library;
    private readonly UpdatesModel updates;
    private readonly IShell shell;
    private readonly ObservableCollection<MangaCard> cards = [];
    private (LibraryFilter Filter, string? Name, int Count)[] filters = [];

    public LibraryPage(LibraryModel library, UpdatesModel updates, IShell shell)
    {
        (this.library, this.updates, this.shell) = (library, updates, shell);
        InitializeComponent();
        SearchBox.Text = library.Search;
        SearchBox.Changed += library.Find;
        Bar.Children.Insert(2, new OpenButton(shell));
        Layouts.Spread(Cards);
        Cards.ItemsSource = cards;
    }

    public HeaderBar Header => Bar;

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

    public bool FocusSearch() => SearchBox.FocusText();

    private void UpdateButtons() => (SearchBox.IsEnabled, UpdateButton.IsEnabled) = (!library.IsEmpty, !library.IsEmpty && !updates.IsUpdating);

    private void Update()
    {
        MangaCard[] shown = [.. library.Shown.Select(MangaCard.Of)];
        cards.Update(shown);
        UpdateFilters();
        UpdateButtons();
        if (library.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!library.IsLoaded) Status.ShowBusy();
        else if (library.IsEmpty) Status.ShowMessage("\uF0E2", Strings.Get("EmptyLibrary"), Strings.Get("EmptyLibraryHelp"));
        else if (shown.Length == 0) Status.ShowMessage("\uE721", Strings.Get("NothingFound"), Strings.Get("NothingFoundHelp"));
        else Status.Hide();
    }

    private void UpdateFilters()
    {
        FilterArea.Visibility = library.Filters.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (library.Filters.SequenceEqual(filters)) return;
        filters = library.Filters;
        FilterBar.Children.Clear();
        foreach (var (filter, name, count) in filters)
        {
            var text = name ?? Strings.Get(filter == LibraryFilter.All ? "All" : "Uncategorized");
            var tab = new RadioButton
            {
                Style = (Style)Application.Current.Resources["PillTab"], IsChecked = filter == library.Filter,
                Content = new StackPanel
                {
                    Orientation = Orientation.Horizontal, Spacing = 8,
                    Children = { new TextBlock { Text = text }, new TextBlock { Text = $"{count}", FontSize = 12, Opacity = 0.7, VerticalAlignment = VerticalAlignment.Center } },
                },
            };
            AutomationProperties.SetName(tab, $"{text}, {count}");
            tab.Checked += (_, _) => library.Choose(filter);
            FilterBar.Children.Add(tab);
        }
    }

    private void CategoriesWasClicked(object sender, RoutedEventArgs e) => shell.ManageCategories();
    private void UpdateWasClicked(object sender, RoutedEventArgs e) => Refresh();

    private void CardWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is MangaCard card) shell.OpenManga(card.Id, card.Title);
    }

    private void CardIsShown(ListViewBase sender, ContainerContentChangingEventArgs e) => MangaCardView.Prepare(e);
}
