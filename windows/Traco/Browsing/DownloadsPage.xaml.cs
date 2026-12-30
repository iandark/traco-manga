using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>The queue of the downloads, as it goes.</summary>
internal sealed partial class DownloadsPage : UserControl, IScreen
{
    private readonly DownloadsModel downloads;
    private readonly IShell shell;
    private readonly ObservableCollection<DownloadRow> rows = [];

    public DownloadsPage(DownloadsModel downloads, IShell shell)
    {
        (this.downloads, this.shell) = (downloads, shell);
        InitializeComponent();
        Layouts.Center(Queue, 900);
        Queue.ItemsSource = rows;
    }

    public HeaderBar Header => Bar;

    public void Enter()
    {
        downloads.Changed += Update;
        downloads.CheckFailed += Tell;
        Update();
    }

    public void Leave()
    {
        downloads.Changed -= Update;
        downloads.CheckFailed -= Tell;
        downloads.Rest();
    }

    public void Load() => downloads.Watch();

    private void Tell(Exception failure) => shell.Notice(Strings.Format("ErrorWith", Strings.Reason(failure)));

    private void Update()
    {
        UpdateRows(downloads.Queue);
        var pending = downloads.Pending;
        RunIcon.Glyph = downloads.IsRunning ? "\uE769" : "\uE768";
        var help = Strings.Get(downloads.IsRunning ? "PauseDownloads" : "ResumeDownloads");
        AutomationProperties.SetName(RunButton, help);
        ToolTipService.SetToolTip(RunButton, help);
        (RunButton.IsEnabled, ClearButton.IsEnabled) = (pending > 0, rows.Count > 0);
        SummaryText.Text = rows.Count == 0 ? "" : pending == 0 ? Strings.Get("QueueFinished") : Strings.Count(downloads.IsRunning ? "DownloadingChapters" : "PausedChapters", pending);
        if (downloads.Failure is { } failure) Status.ShowFailure(Strings.Get("CouldNotLoad"), Strings.Reason(failure), Load);
        else if (!downloads.IsLoaded) Status.ShowBusy();
        else if (rows.Count == 0) Status.ShowMessage("\uE896", Strings.Get("NoDownloads"), Strings.Get("NoDownloadsHelp"));
        else Status.Hide();
    }

    /// <summary>What goes on in the queue keeps its row.</summary>
    private void UpdateRows(Download[] queue)
    {
        for (var index = rows.Count - 1; index >= 0; index--)
            if (queue.All(download => download.Chapter.Id != rows[index].Id)) rows.RemoveAt(index);
        for (var index = 0; index < queue.Length; index++)
        {
            var download = queue[index];
            var place = index;
            while (place < rows.Count && rows[place].Id != download.Chapter.Id) place++;
            if (place == rows.Count) rows.Insert(index, new(download));
            else if (place != index) rows.Move(place, index);
            rows[index].Update(download, downloads.IsRunning, Row.EndsAt(index, queue.Length));
        }
    }

    private void RunWasClicked(object sender, RoutedEventArgs e) => _ = shell.Try(() => downloads.Run(!downloads.IsRunning));
    private void ClearWasClicked(object sender, RoutedEventArgs e) => _ = shell.Try(downloads.Clear);

    private void RemoveWasClicked(object sender, RoutedEventArgs e)
    {
        if (((Button)sender).Tag is DownloadRow row) _ = shell.Try(() => downloads.Remove(row.Id));
    }

    private void RowIsShown(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (!e.InRecycleQueue && e.Item is DownloadRow row) AutomationProperties.SetName(e.ItemContainer, $"{row.Title}, {row.Chapter}");
    }
}
