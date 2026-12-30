using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Traco.Server;
using Windows.System;
using WinRT;

namespace Traco.Browsing;

/// <summary>A manga: what it is, and its chapters.</summary>
internal sealed partial class DetailsPage : UserControl, IScreen
{
    /// <summary>With less than this, what it is goes over the chapters.</summary>
    private const double SmallestWidth = 700;

    private readonly DetailsModel details;
    private readonly IShell shell;
    private readonly ObservableCollection<ChapterRow> rows = [];
    private bool isWide = true;
    private string[] shownGenres = [];

    public DetailsPage(DetailsModel details, IShell shell)
    {
        (this.details, this.shell) = (details, shell);
        InitializeComponent();
        ChapterList.ItemsSource = rows;
        AddDownload(Strings.Get("NextChapterOnly"), 1);
        AddDownload(Strings.Format("NextChapters", 5), 5);
        AddDownload(Strings.Format("NextChapters", 10), 10);
        AddDownload(Strings.Get("AllUnread"), int.MaxValue);
    }

    private void AddDownload(string text, int count)
    {
        var item = new MenuFlyoutItem { Text = text };
        item.Click += (_, _) => Download(details.NextToDownload(count));
        DownloadMenu.Items.Add(item);
    }

    public HeaderBar Header => Bar;

    public void Enter()
    {
        details.Changed += Update;
        Update();
    }

    public void Leave() => details.Changed -= Update;
    public void Load() => _ = shell.Load(details, details.Load());

    /// <summary>Asks the source for new chapters.</summary>
    public void Refresh()
    {
        if (!details.IsRefreshing) _ = shell.Load(details, details.Load(isRefreshing: true));
    }

    private void Read(int index)
    {
        if (details.Manga is { } manga) shell.Read(manga, details.Chapters, index);
    }

    private void Mark(int[] chapters, bool isRead) => _ = shell.Try(() => details.SetRead(chapters, isRead));

    /// <summary>What was added to the library for it is told, also if the download then fails.</summary>
    private async void Download(int[] chapters)
    {
        if (chapters.Length == 0)
        {
            shell.Notice(Strings.Get("NothingToDownload"));
            return;
        }
        var wasAdded = false;
        if (!await shell.Try(async () =>
        {
            wasAdded = await details.AddForDownload();
            await details.Download(chapters);
        })) return;
        var queued = Strings.Format("SeeDownloads", Strings.Count("QueuedChapters", chapters.Length));
        shell.Notice(wasAdded ? $"{Strings.Get("AddedToLibrary")}. {queued}" : queued);
    }

    private async void DeleteDownload(int chapter)
    {
        if (await shell.Try(() => details.DeleteDownload(chapter))) shell.Notice(Strings.Get("DownloadDeleted"));
    }

    private void Update()
    {
        (RefreshProgress.IsIndeterminate, RefreshProgress.Visibility) = (details.IsRefreshing, VisibleIf(details.IsRefreshing));
        RefreshButton.IsEnabled = !details.IsRefreshing;
        Body.Visibility = VisibleIf(details.Manga is not null);
        Bar.Title = details.Title;
        if (details.Manga is { } manga)
        {
            Status.Hide();
            Fill(manga);
        }
        else if (details.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else Status.ShowBusy(details.Title);
    }

    private void Fill(Manga manga)
    {
        Cover.Path = manga.Cover;
        SetText(TitleText, manga.Title);
        SetText(AuthorText, string.Join(" · ", ((string?[])[manga.Author, manga.Artist]).Where(name => !string.IsNullOrWhiteSpace(name)).Distinct()));
        var status = Strings.Get($"Status{manga.Status}");
        SetText(StatusText, string.Join(" · ", ((string?[])[status.Length > 0 ? status : Strings.Get("StatusUNKNOWN"), manga.Source?.DisplayName]).Where(text => !string.IsNullOrEmpty(text))));
        FillGenres([.. manga.Genres]);
        Bar.Subtitle = manga.Source?.DisplayName ?? "";
        SetText(DescriptionText, manga.Description?.Trim() ?? "");
        BrowserButton.IsEnabled = manga.WebPage is not null;
        LibraryIcon.Glyph = manga.InLibrary ? "\uE735" : "\uE734";
        LibraryText.Text = Strings.Get(manga.InLibrary ? "InLibrary" : "AddToLibrary");
        AutomationProperties.SetName(LibraryButton, LibraryText.Text);
        LibraryButton.Style = (Style)Application.Current.Resources[manga.InLibrary ? "ChosenPill" : "Pill"];
        CategoriesButton.IsEnabled = manga.InLibrary;

        ReadText.Text = details.Next is not { } next ? Strings.Get("NoChapters")
            : details.Chapters[next] is { IsRead: true } ? Strings.Get("ReadAgain")
            : next == 0 && details.Chapters[next].LastPageRead == 0 ? Strings.Get("StartReading")
            : Strings.Format("Continue", details.Chapters[next].Name);
        ReadButton.IsEnabled = DownloadButton.IsEnabled = details.Next is not null;

        var unread = details.Chapters.Count(chapter => !chapter.IsRead);
        CountText.Text = Strings.Count("Chapters", details.Chapters.Length) + (unread > 0 ? $" · {Strings.Count("Unread", unread)}" : "");
        UnreadButton.IsChecked = details.ShowsOnlyUnread;
        OrderIcon.Glyph = details.IsNewestFirst ? "\uE74B" : "\uE74A";
        var order = Strings.Get(details.IsNewestFirst ? "NewestFirst" : "OldestFirst");
        AutomationProperties.SetName(OrderButton, order);
        ToolTipService.SetToolTip(OrderButton, order);
        rows.Update([.. details.Shown.Select(chapter => new ChapterRow(chapter))]);
    }

    private void FillGenres(string[] genres)
    {
        GenreList.Visibility = VisibleIf(genres.Length > 0);
        if (genres.SequenceEqual(shownGenres)) return;
        shownGenres = genres;
        GenreList.Children.Clear();
        foreach (var genre in genres)
        {
            GenreList.Children.Add(new Border
            {
                Style = (Style)Application.Current.Resources["Chip"], Child = new TextBlock { Text = genre, FontSize = 12 },
            });
        }
    }

    private static void SetText(TextBlock block, string text) => (block.Text, block.Visibility) = (text, VisibleIf(text.Length > 0));
    private static Visibility VisibleIf(bool value) => value ? Visibility.Visible : Visibility.Collapsed;

    private void SizeWasChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width >= SmallestWidth != isWide)
        {
            isWide = !isWide;
            Arrange();
        }
        InfoColumn.Width = new(isWide ? Math.Clamp(e.NewSize.Width * 0.494, 340, 620) : 0);
        InfoBorder.Visibility = VisibleIf(isWide);
    }

    /// <summary>What it is next to the chapters, or over them in the same list.</summary>
    private void Arrange()
    {
        if (isWide)
        {
            ChapterList.Header.As<StackPanel>().Children.Clear();
            ChapterList.Header = null;
            InfoArea.Content = Info;
            ChapterArea.Children.Add(ChapterBar);
        }
        else
        {
            InfoArea.Content = null;
            ChapterArea.Children.Remove(ChapterBar);
            ChapterList.Header = new StackPanel { Children = { Info, ChapterBar } };
        }
    }

    private void DescriptionWasTrimmed(TextBlock sender, IsTextTrimmedChangedEventArgs e)
    {
        if (sender.IsTextTrimmed) MoreButton.Visibility = Visibility.Visible;
    }

    private void MoreWasClicked(object sender, RoutedEventArgs e)
    {
        var isWhole = DescriptionText.MaxLines == 0;
        DescriptionText.MaxLines = isWhole ? 6 : 0;
        MoreButton.Content = Strings.Get(isWhole ? "ShowMore" : "ShowLess");
    }

    private void ReadWasClicked(object sender, RoutedEventArgs e)
    {
        if (details.Next is { } next) Read(next);
    }

    private void CategoriesWasClicked(object sender, RoutedEventArgs e) => shell.ChooseCategories(details.Id);
    private void TrackingWasClicked(object sender, RoutedEventArgs e) => shell.Track(details.Id, details.Title);
    private void LibraryWasClicked(object sender, RoutedEventArgs e) => ToggleLibrary();
    private void RefreshWasClicked(object sender, RoutedEventArgs e) => Refresh();
    private void UnreadWasClicked(object sender, RoutedEventArgs e) => details.ShowsOnlyUnread = UnreadButton.IsChecked == true;
    private void OrderWasClicked(object sender, RoutedEventArgs e) => details.IsNewestFirst = !details.IsNewestFirst;

    private async void ToggleLibrary()
    {
        if (!await shell.Try(details.ToggleLibrary)) return;
        var isAdded = details.Manga?.InLibrary == true;
        shell.Notice(Strings.Get(isAdded ? "AddedToLibrary" : "RemovedFromLibrary"));
        if (isAdded) shell.ChooseCategories(details.Id, onlyIfAny: true);
    }

    private async void BrowserWasClicked(object sender, RoutedEventArgs e)
    {
        if (details.Manga?.WebPage is { } page) await Launcher.LaunchUriAsync(page);
    }

    private void ChapterWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is ChapterRow row) Read(details.IndexOf(row.Chapter));
    }

    private void MarkWasClicked(object sender, RoutedEventArgs e)
    {
        if (RowOf(sender) is { } row) Mark([row.Chapter.Id], !row.Chapter.IsRead);
    }

    private void ChapterIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (!e.InRecycleQueue && e.Item is ChapterRow row) AutomationProperties.SetName(e.ItemContainer, row.HasSubtitle ? $"{row.Name}, {row.Subtitle}" : row.Name);
    }

    private void MenuWasAsked(UIElement sender, ContextRequestedEventArgs e)
    {
        if (RowOf(e.OriginalSource) is not { } row) return;
        var menu = new MenuFlyout();
        var (chapter, previous) = (row.Chapter, details.UnreadBefore(row.Chapter));
        Add(row.ReadHelp, () => Mark([chapter.Id], !chapter.IsRead));
        Add(Strings.Get("MarkPreviousRead"), () => Mark(previous, true), previous.Length > 0);
        menu.Items.Add(new MenuFlyoutSeparator());
        if (chapter.IsDownloaded) Add(Strings.Get("DeleteDownload"), () => DeleteDownload(chapter.Id));
        else Add(Strings.Get("Download"), () => Download([chapter.Id]));
        e.Handled = true;
        // By the keyboard there is no point.
        if (e.TryGetPosition(sender, out var point)) menu.ShowAt(sender, point);
        else menu.ShowAt(e.OriginalSource.As<FrameworkElement>());

        void Add(string text, Action act, bool isEnabled = true)
        {
            var item = new MenuFlyoutItem { Text = text, IsEnabled = isEnabled };
            item.Click += (_, _) => act();
            menu.Items.Add(item);
        }
    }

    /// <summary>The chapter that an element of the list belongs to.</summary>
    private ChapterRow? RowOf(object source)
    {
        for (var element = source.As<DependencyObject>(); element is not null; element = VisualTreeHelper.GetParent(element))
            if (ChapterList.ItemFromContainer(element) is ChapterRow row) return row;
        return null;
    }
}
