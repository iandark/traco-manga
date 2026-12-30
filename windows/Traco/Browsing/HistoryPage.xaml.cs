using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>What was read last, by day, to go on from there.</summary>
internal sealed partial class HistoryPage : UserControl, IScreen
{
    private readonly HistoryModel history;
    private readonly IShell shell;
    private readonly ObservableCollection<Row> rows = [];

    public HistoryPage(HistoryModel history, IShell shell)
    {
        (this.history, this.shell) = (history, shell);
        InitializeComponent();
        Layouts.Center(ChapterList, 900);
        ChapterList.ItemsSource = rows;
    }

    public HeaderBar Header => Bar;

    public void Enter()
    {
        history.Changed += Update;
        Update();
    }

    public void Leave() => history.Changed -= Update;
    public void Load() => _ = shell.Load(history, history.Load());

    private void Update()
    {
        rows.Update(ListedRow.ByDay(history.Chapters, chapter => chapter.ReadTime, Create));
        ClearButton.IsEnabled = rows.Count > 0;
        if (history.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!history.IsLoaded) Status.ShowBusy();
        else if (rows.Count == 0) Status.ShowMessage("\uE81C", Strings.Get("NoHistory"), Strings.Get("NoHistoryHelp"));
        else Status.Hide();
    }

    private static ListedRow Create(ListedChapter chapter, string subtitle)
    {
        if (chapter is { IsRead: false, LastPageRead: > 0 }) subtitle += $" · {Strings.Format("PageNumber", chapter.LastPageRead + 1)}";
        // What was read is what this list is about: it is not dimmed.
        return new(chapter with { IsRead = false }, subtitle, "\uE74D", Strings.Get("RemoveFromHistory"));
    }

    private void MangaWasAsked(ListedRow row) => shell.OpenManga(row.Chapter.Manga.Id, row.Title);
    private void HidingWasAsked(ListedRow row) => history.Hide(row.Chapter);

    private void ClearWasClicked(object sender, RoutedEventArgs e)
    {
        ClearFlyout.Hide();
        history.Clear();
    }

    private void ChapterWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is ListedRow row) shell.Read(row.Chapter);
    }

    private void RowIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (!e.InRecycleQueue) Rows.Prepare(e, e.Item is ListedRow row ? $"{row.Title}, {row.Subtitle}" : ((TitleRow)e.Item).Title);
    }
}
