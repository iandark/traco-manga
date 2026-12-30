using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;

namespace Traco.Browsing;

/// <summary>The new chapters of the library, by day.</summary>
internal sealed partial class UpdatesPage : UserControl, IScreen
{
    private readonly UpdatesModel updates;
    private readonly DownloadsModel downloads;
    private readonly IShell shell;
    private readonly ObservableCollection<Row> rows = [];

    public UpdatesPage(UpdatesModel updates, DownloadsModel downloads, IShell shell)
    {
        (this.updates, this.downloads, this.shell) = (updates, downloads, shell);
        InitializeComponent();
        Layouts.Center(ChapterList, 900);
        ChapterList.ItemsSource = rows;
    }

    public HeaderBar Header => Bar;

    public void Enter()
    {
        updates.Changed += Update;
        Update();
    }

    public void Leave() => updates.Changed -= Update;
    public void Load() => _ = shell.Load(updates, updates.Load());
    public void Refresh() => _ = shell.Try(updates.Update);

    private void Update()
    {
        rows.Update(ListedRow.ByDay(updates.Chapters, chapter => chapter.FetchTime, (chapter, subtitle) =>
            new(chapter, subtitle, "\uE896", chapter.IsDownloaded ? null : Strings.Get("Download"))));
        UpdateButton.IsEnabled = !updates.IsUpdating;
        ProgressArea.Visibility = updates.Jobs is null ? Visibility.Collapsed : Visibility.Visible;
        if (updates.Jobs is { } jobs)
        {
            ProgressText.Text = Strings.Format("UpdatingOf", jobs.FinishedJobs, jobs.TotalJobs);
            (Progress.Maximum, Progress.Value) = (Math.Max(1, jobs.TotalJobs), jobs.FinishedJobs);
        }
        if (updates.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!updates.IsLoaded) Status.ShowBusy();
        else if (rows.Count == 0) Status.ShowMessage("\uE895", Strings.Get("NoUpdates"), Strings.Get("NoUpdatesHelp"));
        else Status.Hide();
    }

    private void UpdateWasClicked(object sender, RoutedEventArgs e) => Refresh();
    private void MangaWasAsked(ListedRow row) => shell.OpenManga(row.Chapter.Manga.Id, row.Title);

    private async void DownloadWasAsked(ListedRow row)
    {
        if (await shell.Try(() => downloads.Add([row.Chapter.Id]))) shell.Notice(Strings.Format("SeeDownloads", Strings.Count("QueuedChapters", 1)));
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
