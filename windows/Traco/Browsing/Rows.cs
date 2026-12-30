using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>A manga in the grid.</summary>
/// <param name="InLibrary">Only told in what a source has.</param>
public sealed partial record MangaCard(int Id, string Title, string Cover, string Source, int Unread = 0, int Downloads = 0, string Caption = "", bool? InLibrary = null)
{
    public static MangaCard Of(LibraryManga manga) =>
        new(manga.Id, manga.Title, manga.Cover, manga.Source?.DisplayName ?? "", manga.UnreadCount, manga.DownloadCount);

    public string Tip => Source.Length == 0 ? Title : $"{Title}\n{Source}";
    public string Description => Unread == 0 ? HasCaption ? $"{Title}, {Caption}" : Title : $"{Title}, {Strings.Count("Unread", Unread)}";
    public bool HasCaption => Caption.Length > 0;
    public bool HasUnread => Unread > 0;
    public bool HasDownloads => Downloads > 0;
}

/// <summary>A chapter in the list.</summary>
public sealed partial record ChapterRow(Chapter Chapter)
{
    public string Name => Chapter.Name;
    public double Opacity => Chapter.IsRead ? 0.45 : 1;
    public string Subtitle => string.Join(" · ", ((string?[])[
        Chapter.Uploaded is { } date ? Strings.Day(date) : null, Chapter.Scanlator,
        !Chapter.IsRead && Chapter.LastPageRead > 0 ? Strings.Format("PageNumber", Chapter.LastPageRead + 1) : null]).Where(text => !string.IsNullOrWhiteSpace(text)));
    public bool HasSubtitle => Subtitle.Length > 0;
    public bool IsBookmarked => Chapter.IsBookmarked;
    public bool IsDownloaded => Chapter.IsDownloaded;
    /// <summary>Of the button to mark it, which only the read ones always show.</summary>
    public double MarkOpacity => Chapter.IsRead ? 1 : 0;
    public Style MarkStyle => (Style)Application.Current.Resources[Chapter.IsRead ? "ReadMark" : "UnreadMark"];
    public string ReadHelp => Strings.Get(Chapter.IsRead ? "MarkUnread" : "MarkRead");
}

/// <summary>In a list with titles between its rows.</summary>
public abstract record Row
{
    /// <summary>Where it is in its group.</summary>
    public RowEnds Ends { get; init; }

    public static RowEnds EndsAt(int index, int count) => (index == 0 ? RowEnds.First : 0) | (index == count - 1 ? RowEnds.Last : 0);

    /// <summary>The title of a group and its rows.</summary>
    public static IEnumerable<Row> Group(string title, IReadOnlyCollection<Row> rows) =>
        rows.Select((row, index) => row with { Ends = EndsAt(index, rows.Count) }).Prepend(new TitleRow(title));
}

public sealed partial record TitleRow(string Title) : Row;

/// <summary>A chapter of any manga, in the updates or in the history.</summary>
/// <param name="Action">What its button does; without it there is no button.</param>
public sealed partial record ListedRow(ListedChapter Chapter, string Subtitle, string Glyph, string? Action) : Row
{
    public string Title => Chapter.Manga.Title;
    public string Cover => Chapter.Manga.Cover;
    public string OpenManga => Strings.Format("OpenManga", Title);
    public double Opacity => Chapter.IsRead ? 0.5 : 1;
    public bool HasAction => Action is not null;

    /// <summary>By day, the newest first, as they come.</summary>
    public static Row[] ByDay(IEnumerable<ListedChapter> chapters, Func<ListedChapter, DateTimeOffset?> time, Func<ListedChapter, string, ListedRow> create)
    {
        List<(DateTime Moment, Row Row)> rows = [];
        foreach (var chapter in chapters)
        {
            if (time(chapter)?.LocalDateTime is not { } moment) continue;
            rows.Add((moment, create(chapter, $"{chapter.Name} · {moment.ToString("t", CultureInfo.CurrentCulture)}")));
        }
        return [.. rows.GroupBy(row => row.Moment.Date).SelectMany(day => Group(Strings.Day(day.First().Moment), [.. day.Select(row => row.Row)]))];
    }
}

public sealed partial record SourceRow(Source Source, string Name, string Subtitle) : Row
{
    public string Icon => Source.IconUrl ?? "";
    public bool IsAdult => Source.IsNsfw;
    public bool HasSubtitle => Subtitle.Length > 0;
}

public sealed partial record ExtensionRow(Extension Extension, bool IsBusy) : Row
{
    public string Name => Extension.Name;
    public string Icon => Extension.IconUrl ?? "";
    public bool IsAdult => Extension.IsNsfw;
    public string Subtitle => $"{Strings.Language(Extension.Lang)} · v{Extension.VersionName}" + (Extension.IsObsolete ? $" · {Strings.Get("Obsolete")}" : "");
    public bool CanInstall => !IsBusy && !Extension.IsInstalled;
    public bool CanUpdate => !IsBusy && Extension is { IsInstalled: true, HasUpdate: true };
    public bool CanRemove => !IsBusy && Extension.IsInstalled;
}

/// <summary>What a source found in a search.</summary>
public sealed partial record SearchRow(Source Source, string Name, string Subtitle, MangaCard[] Cards)
{
    // By what is in it, not to build again what is the same.
    public bool Equals(SearchRow? other) => other is not null && (Source, Name, Subtitle) == (other.Source, other.Name, other.Subtitle) && Cards.SequenceEqual(other.Cards);
    public override int GetHashCode() => HashCode.Combine(Source, Subtitle);
}

/// <summary>A chapter in the queue of the downloads. It changes at each second, in its place.</summary>
public sealed partial class DownloadRow(Download download) : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    public int Id { get; } = download.Chapter.Id;
    public string Title { get; } = download.Manga.Title;
    public string Chapter { get; } = download.Chapter.Name;
    public string Cover { get; } = download.Manga.Cover;
    public double Progress { get; private set; }
    public string State { get; private set; } = "";
    public bool HasFailed { get; private set; }

    public RowEnds Ends { get; private set; }

    public void Update(Download download, bool isRunning, RowEnds ends)
    {
        var state = download.State switch
        {
            DownloadState.Downloading => download.Progress.ToString("P0", CultureInfo.CurrentCulture),
            DownloadState.Queued => Strings.Get(isRunning ? "Queued" : "Paused"),
            DownloadState.Finished => Strings.Get("Finished"),
            _ => download.Tries > 0 ? Strings.Format("FailedAttempts", download.Tries) : Strings.Get("Failed"),
        };
        var (progress, hasFailed) = (Math.Clamp(download.Progress, 0, 1), download.State == DownloadState.Error);
        if ((progress, state, hasFailed, ends) == (Progress, State, HasFailed, Ends)) return;
        (Progress, State, HasFailed, Ends) = (progress, state, hasFailed, ends);
        // All of them.
        PropertyChanged?.Invoke(this, new(null));
    }
}

/// <summary>For a list with titles between its rows.</summary>
public sealed partial class RowSelector : DataTemplateSelector
{
    public DataTemplate? Title { get; set; }
    public DataTemplate? Item { get; set; }

    protected override DataTemplate? SelectTemplateCore(object item) => item is TitleRow ? Title : Item;
    protected override DataTemplate? SelectTemplateCore(object item, DependencyObject container) => SelectTemplateCore(item);
}

internal static class Rows
{
    /// <summary>
    /// Changes only the rows that are others: the list stays where it was scrolled to, and what did not change is not built
    /// again.
    /// </summary>
    public static void Update<T>(this ObservableCollection<T> rows, IReadOnlyList<T> wanted) where T : class
    {
        for (var index = 0; index < wanted.Count; index++)
        {
            if (index == rows.Count) rows.Add(wanted[index]);
            else if (!rows[index].Equals(wanted[index])) rows[index] = wanted[index];
        }
        while (rows.Count > wanted.Count) rows.RemoveAt(rows.Count - 1);
    }

    /// <summary>Titles are neither chosen nor reached by the keyboard, and each row has a name for who hears it.</summary>
    public static void Prepare(ContainerContentChangingEventArgs e, string name)
    {
        var isTitle = e.Item is TitleRow;
        (e.ItemContainer.IsHitTestVisible, e.ItemContainer.IsTabStop) = (!isTitle, !isTitle);
        AutomationProperties.SetName(e.ItemContainer, name);
        AutomationProperties.SetHeadingLevel(e.ItemContainer, isTitle ? Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2 : Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.None);
    }
}
