using System.Collections.ObjectModel;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>A manga in the grid.</summary>
public sealed partial record MangaCard(int Id, string Title, string Cover, string Source, int Unread, int Downloads)
{
    public static MangaCard Of(LibraryManga manga) =>
        new(manga.Id, manga.Title, manga.Cover, manga.Source?.DisplayName ?? "", manga.UnreadCount, manga.DownloadCount);

    public string Tip => Source.Length == 0 ? Title : $"{Title}\n{Source}";
    public string Description => Unread == 0 ? Title : $"{Title}, {Strings.Count("Unread", Unread)}";
    public bool HasUnread => Unread > 0;
    public bool HasDownloads => Downloads > 0;
}

/// <summary>A chapter in the list.</summary>
public sealed partial record ChapterRow(Chapter Chapter)
{
    public string Name => Chapter.Name;
    public double Opacity => Chapter.IsRead ? 0.5 : 1;
    public string Subtitle => string.Join(" · ", ((string?[])[
        Chapter.Uploaded is { } date ? Strings.Day(date) : null, Chapter.Scanlator,
        !Chapter.IsRead && Chapter.LastPageRead > 0 ? Strings.Format("PageNumber", Chapter.LastPageRead + 1) : null]).Where(text => !string.IsNullOrWhiteSpace(text)));
    public bool HasSubtitle => Subtitle.Length > 0;
    public bool IsBookmarked => Chapter.IsBookmarked;
    public bool IsDownloaded => Chapter.IsDownloaded;
    public string ReadGlyph => Chapter.IsRead ? "\uE73E" : "\uECCA";
    public string ReadHelp => Strings.Get(Chapter.IsRead ? "MarkUnread" : "MarkRead");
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
}
