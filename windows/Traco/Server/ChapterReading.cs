using Traco.Reading;

namespace Traco.Server;

/// <summary>A chapter ready to be read.</summary>
/// <param name="Pages">The addresses of the pages.</param>
/// <param name="Marks">The manual marks when the position was asked.</param>
public sealed record OpenedChapter(string[] Pages, ReadingPosition Position, int Marks)
{
    private static readonly TimeSpan SaveLimit = TimeSpan.FromSeconds(10);

    /// <summary>
    /// It opens at the position that the server does not have, sent again, or at the one of the server, or at the one of the
    /// list. The marks are counted first, as one saved while the server answers makes that answer out of date.
    /// </summary>
    public static async Task<OpenedChapter> Open(ProgressQueue progress, Chapter chapter)
    {
        // The list may be older than what was just read.
        await progress.Flush(SaveLimit);
        var marks = progress.Marks(chapter.Id);
        var (pages, position) = await progress.Api.Pages(chapter.Id);
        if (pages.Length == 0) throw new ServerException(ServerError.NoPages);
        return new(pages, progress.Resend(chapter.Id) ?? position ?? chapter.Position, marks);
    }
}

/// <summary>The chapter of the server that the reader has open.</summary>
public sealed class ChapterReading : IReading
{
    /// <summary>Pages may be turned fast.</summary>
    private static readonly TimeSpan SaveDelay = TimeSpan.FromMilliseconds(800);

    private readonly Chapter[] chapters;
    private readonly int index;
    private readonly ProgressQueue progress;
    private readonly PreferencesFile file;
    private readonly string key;
    private readonly ReadingSession session;
    private ReadingPosition position;
    private MangaStyle style;
    private readonly Timer timer;

    /// <param name="server">The numbers of the manga are other ones in each server.</param>
    /// <param name="chapters">From the oldest to the newest.</param>
    public ChapterReading(string server, Manga manga, Chapter[] chapters, int index, OpenedChapter opened, ReadingStart start, ProgressQueue progress,
        PreferencesFile file)
    {
        (Manga, this.index, this.progress, this.file) = (manga, index, progress, file);
        this.chapters = [.. chapters];
        this.chapters[index] = Chapter.At(opened.Position);
        session = new(start, opened.Position, opened.Pages.Length, opened.Marks);
        position = new(session.FirstPage, opened.Position.IsRead);
        key = $"{server} {manga.Id}";
        style = file.Values.Styles.GetValueOrDefault(key) ?? MangaStyle.Of(manga.Genre);
        var window = SynchronizationContext.Current!;
        timer = new(_ => window.Post(_ => End(), null));
    }

    public Manga Manga { get; }
    public Chapter Chapter => chapters[index];

    /// <summary>Another chapter was asked for, by its place in the list.</summary>
    public event Action<Chapter[], int, ReadingStart>? Left;

    public int FirstPage => session.FirstPage;
    public bool HasChapters => true;
    public ReadingMode Mode { get => style.Mode; set => Keep(style with { Mode = value }); }
    public ReadingDirection Direction { get => style.Direction; set => Keep(style with { Direction = value }); }

    private void Keep(MangaStyle style) => this.style = file.Values.Styles[key] = style;

    public bool Has(int step) => index + step >= 0 && index + step < chapters.Length;

    public bool Go(int step, bool fromEnd)
    {
        if (!Has(step)) return false;
        End();
        Left?.Invoke(chapters, index + step, fromEnd ? ReadingStart.LastPage : ReadingStart.Resume);
        return true;
    }

    public void Shows(int page, bool isAtEnd)
    {
        ReadingPosition now = new(page, position.IsRead || isAtEnd);
        if (now == position) return;
        position = now;
        timer.Change(SaveDelay, Timeout.InfiniteTimeSpan);
    }

    public void End()
    {
        timer.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        if (session.Shows(position) is not { } unsaved) return;
        chapters[index] = Chapter.At(unsaved);
        progress.Save(Manga.Id, Chapter.Id, unsaved, session.Marks);
    }
}
