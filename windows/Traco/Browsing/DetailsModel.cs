using Traco.Server;

namespace Traco.Browsing;

/// <summary>A manga and its chapters.</summary>
/// <param name="title">What is known of it before it loads.</param>
/// <param name="server">None while the server is not running.</param>
public sealed class DetailsModel(int id, string title, Func<ProgressQueue?> server) : Loader
{
    private bool isNewestFirst = true, showsOnlyUnread;

    public int Id => id;
    public string Title => Manga?.Title ?? title;
    public Manga? Manga { get; private set; }
    /// <summary>From the oldest to the newest.</summary>
    public Chapter[] Chapters { get; private set; } = [];
    /// <summary>The source is being asked.</summary>
    public bool IsRefreshing { get; private set; }

    public bool IsNewestFirst
    {
        get => isNewestFirst;
        set { isNewestFirst = value; Notify(); }
    }

    public bool ShowsOnlyUnread
    {
        get => showsOnlyUnread;
        set { showsOnlyUnread = value; Notify(); }
    }

    public Chapter[] Shown
    {
        get
        {
            var chapters = showsOnlyUnread ? Chapters.Where(chapter => !chapter.IsRead) : Chapters;
            return [.. isNewestFirst ? chapters.Reverse() : chapters];
        }
    }

    /// <summary>The first one not read; the first of all, to read again, when there is none.</summary>
    public int? Next => Chapters.Length == 0 ? null : Math.Max(0, Array.FindIndex(Chapters, chapter => !chapter.IsRead));

    public int IndexOf(Chapter chapter) => Array.FindIndex(Chapters, other => other.Id == chapter.Id);

    public async Task<Exception?> Load(bool isRefreshing = false)
    {
        if (server()?.Api is not { } api) return null;
        if (isRefreshing) SetRefreshing(true);
        try { return await Load(() => Ask(api, isRefreshing), found => (Manga, Chapters) = found); }
        finally { if (isRefreshing) SetRefreshing(false); }
    }

    private async Task<(Manga, Chapter[])> Ask(Api api, bool isRefreshing)
    {
        var isFirst = Manga is null;
        var (manga, chapters) = await api.Manga(id, isRefreshing);
        // Outside the library, the server only has what the list of the source brought.
        var isIncomplete = chapters.Length == 0 || isFirst && !manga.InLibrary;
        return isIncomplete && !isRefreshing ? await api.Manga(id, isRefreshing: true) : (manga, chapters);
    }

    private void SetRefreshing(bool value)
    {
        IsRefreshing = value;
        Notify();
    }

    public int[] UnreadBefore(Chapter chapter) =>
        [.. Chapters.Where(other => other.SourceOrder < chapter.SourceOrder && !other.IsRead).Select(other => other.Id)];

    /// <summary>By the queue of the progress: a page saved just before must not undo it.</summary>
    public async Task SetRead(int[] ids, bool isRead)
    {
        if (server() is not { } progress || ids.Length == 0) return;
        await progress.SetRead(ids, isRead);
        Chapters = [.. Chapters.Select(chapter => ids.Contains(chapter.Id) ? chapter.At(new(0, isRead)) : chapter)];
        Notify();
    }

    public async Task ToggleLibrary()
    {
        if (server()?.Api is not { } api || Manga is not { } manga) return;
        await api.SetInLibrary(id, !manga.InLibrary);
        Manga = Manga with { InLibrary = !manga.InLibrary };
        Notify();
    }
}
