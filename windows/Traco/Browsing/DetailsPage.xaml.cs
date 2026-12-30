using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Traco.Server;
using Windows.System;
using WinRT;

namespace Traco.Browsing;

/// <summary>A manga: what it is, and its chapters.</summary>
internal sealed partial class DetailsPage : UserControl
{
    /// <summary>With less than this, what it is goes over the chapters.</summary>
    private const double SmallestWidth = 700;

    private readonly DetailsModel details;
    private readonly ObservableCollection<ChapterRow> rows = [];
    private bool isWide = true;

    public DetailsPage(DetailsModel details)
    {
        this.details = details;
        InitializeComponent();
        ChapterList.ItemsSource = rows;
        details.Changed += Update;
        Update();
    }

    /// <summary>To read a chapter, by its place in the list of the manga.</summary>
    public event Action<int>? ReadAsked;
    public event Action? ReloadAsked;
    public event Action? RefreshAsked;
    public event Action? LibraryAsked;
    /// <summary>To mark chapters as read, or not.</summary>
    public event Action<int[], bool>? MarkAsked;

    private void Update()
    {
        RefreshProgress.Visibility = VisibleIf(details.IsRefreshing);
        RefreshButton.IsEnabled = !details.IsRefreshing;
        Body.Visibility = VisibleIf(details.Manga is not null);
        if (details.Manga is { } manga)
        {
            Status.Hide();
            Fill(manga);
        }
        else if (details.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), () => ReloadAsked?.Invoke());
        else Status.ShowBusy(details.Title);
    }

    private void Fill(Manga manga)
    {
        Cover.Path = manga.Cover;
        SetText(TitleText, manga.Title);
        SetText(AuthorText, string.Join(" · ", ((string?[])[manga.Author, manga.Artist]).Where(name => !string.IsNullOrWhiteSpace(name)).Distinct()));
        var status = Strings.Get($"Status{manga.Status}");
        SetText(StatusText, string.Join(" · ", ((string?[])[status.Length > 0 ? status : Strings.Get("StatusUNKNOWN"), manga.Source?.DisplayName]).Where(text => !string.IsNullOrEmpty(text))));
        SetText(GenreText, string.Join(" · ", manga.Genres));
        SetText(DescriptionText, manga.Description?.Trim() ?? "");
        BrowserButton.Visibility = VisibleIf(manga.WebPage is not null);
        LibraryIcon.Glyph = manga.InLibrary ? "\uE735" : "\uE734";
        LibraryText.Text = Strings.Get(manga.InLibrary ? "InLibrary" : "AddToLibrary");

        ReadText.Text = details.Next is not { } next ? Strings.Get("NoChapters")
            : details.Chapters[next] is { IsRead: true } ? Strings.Get("ReadAgain")
            : next == 0 && details.Chapters[next].LastPageRead == 0 ? Strings.Get("StartReading")
            : Strings.Format("Continue", details.Chapters[next].Name);
        ReadButton.IsEnabled = details.Next is not null;

        var unread = details.Chapters.Count(chapter => !chapter.IsRead);
        CountText.Text = Strings.Count("Chapters", details.Chapters.Length) + (unread > 0 ? $" · {Strings.Count("Unread", unread)}" : "");
        UnreadButton.IsChecked = details.ShowsOnlyUnread;
        OrderButton.Content = Strings.Get(details.IsNewestFirst ? "NewestFirst" : "OldestFirst");
        rows.Update([.. details.Shown.Select(chapter => new ChapterRow(chapter))]);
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
        InfoColumn.Width = new(isWide ? Math.Clamp(e.NewSize.Width * 0.36, 290, 460) : 0);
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
        if (details.Next is { } next) ReadAsked?.Invoke(next);
    }

    private void LibraryWasClicked(object sender, RoutedEventArgs e) => LibraryAsked?.Invoke();
    private void RefreshWasClicked(object sender, RoutedEventArgs e) => RefreshAsked?.Invoke();
    private void UnreadWasClicked(object sender, RoutedEventArgs e) => details.ShowsOnlyUnread = UnreadButton.IsChecked == true;
    private void OrderWasClicked(object sender, RoutedEventArgs e) => details.IsNewestFirst = !details.IsNewestFirst;

    private async void BrowserWasClicked(object sender, RoutedEventArgs e)
    {
        if (details.Manga?.WebPage is { } page) await Launcher.LaunchUriAsync(page);
    }

    private void ChapterWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is ChapterRow row) ReadAsked?.Invoke(details.IndexOf(row.Chapter));
    }

    private void MarkWasClicked(object sender, RoutedEventArgs e)
    {
        if (RowOf(sender) is { } row) MarkAsked?.Invoke([row.Chapter.Id], !row.Chapter.IsRead);
    }

    private void ChapterIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (!e.InRecycleQueue && e.Item is ChapterRow row) AutomationProperties.SetName(e.ItemContainer, row.HasSubtitle ? $"{row.Name}, {row.Subtitle}" : row.Name);
    }

    private void MenuWasAsked(UIElement sender, ContextRequestedEventArgs e)
    {
        if (RowOf(e.OriginalSource) is not { } row) return;
        var menu = new MenuFlyout();
        Add(row.ReadHelp, [row.Chapter.Id], !row.Chapter.IsRead);
        Add(Strings.Get("MarkPreviousRead"), details.UnreadBefore(row.Chapter), true);
        e.Handled = true;
        // By the keyboard there is no point.
        if (e.TryGetPosition(sender, out var point)) menu.ShowAt(sender, point);
        else menu.ShowAt(e.OriginalSource.As<FrameworkElement>());

        void Add(string text, int[] chapters, bool isRead)
        {
            var item = new MenuFlyoutItem { Text = text, IsEnabled = chapters.Length > 0 };
            item.Click += (_, _) => MarkAsked?.Invoke(chapters, isRead);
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
