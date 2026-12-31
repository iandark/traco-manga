using Traco.Server;

namespace Traco.Browsing;

public enum SearchOrder
{
    /// <summary>The one of the source.</summary>
    Relevance,
    Chapters,
    Year,
    Updated,
}

/// <summary>What a source found.</summary>
public sealed record SearchGroup(Source Source, SourceManga[] Mangas)
{
    public SourceManga[] Shown { get; init; } = [];
    /// <summary>Hidden for being adult, not checked yet, and without an answer.</summary>
    public (int Adult, int Unchecked, int Unanswered) Counts { get; init; }
}

/// <summary>
/// The same search in many sources, some at a time. The rules are those of linux/src/search.rs: what is asked of each manga, which
/// may go to the site of its source, is asked only once and only if an option needs it.
/// </summary>
public sealed class SearchModel
{
    private const int SourcesAtOnce = 5, FactsAtOnce = 3;

    private readonly Func<Api?> api;
    private readonly List<Source> waiting, adult;
    private readonly List<(Source Source, SourceManga[] Mangas)> found = [];
    private readonly Dictionary<int, MangaFacts?> facts = [];
    private readonly HashSet<int> asking = [];
    private int searching;
    private bool isActive;

    /// <param name="showsAdult">While it is not, the sources for adults are not even asked.</param>
    public SearchModel(Func<Api?> api, string text, IEnumerable<Source> sources, bool showsAdult)
    {
        (this.api, Text, ShowsAdult) = (api, text, showsAdult);
        waiting = [.. sources.Where(source => showsAdult || !source.IsNsfw)];
        adult = [.. sources.Except(waiting)];
        Total = waiting.Count;
    }

    public string Text { get; }
    public bool ShowsAdult { get; private set; }
    public bool ShowsChapters { get; private set; }
    public SearchOrder Order { get; private set; }

    /// <summary>In the order in which the sources answered, with the ones that have nothing to show.</summary>
    public SearchGroup[] Groups { get; private set; } = [];
    public List<Source> Empty { get; } = [];
    public List<(Source Source, Exception Failure)> Failed { get; } = [];
    public int Total { get; private set; }
    public int Done => found.Count + Empty.Count + Failed.Count;
    /// <summary>Manga still to ask about, for the options.</summary>
    public int Checking => asking.Count + Unknown().Count();

    public event Action? Changed;

    public int? ChaptersOf(SourceManga manga) => ShowsChapters ? facts.GetValueOrDefault(manga.Id)?.Chapters : null;

    /// <summary>Goes on from where it was: it is on the screen.</summary>
    public void Resume()
    {
        isActive = true;
        Advance();
        Arrange();
    }

    /// <summary>Nothing more is asked for, but what was asked is kept.</summary>
    public void Pause() => isActive = false;

    public void Choose(bool showsAdult, bool showsChapters, SearchOrder order)
    {
        if (showsAdult != ShowsAdult)
        {
            var (from, to) = showsAdult ? (adult, waiting) : (waiting, adult);
            var moved = from.Where(source => source.IsNsfw).ToArray();
            to.AddRange(moved);
            from.RemoveAll(source => source.IsNsfw);
            Total += showsAdult ? moved.Length : -moved.Length;
        }
        (ShowsAdult, ShowsChapters, Order) = (showsAdult, showsChapters, order);
        Advance();
        Arrange();
    }

    /// <summary>Starts what may start now.</summary>
    private void Advance()
    {
        while (isActive && searching < SourcesAtOnce && waiting.Count > 0)
        {
            var source = waiting[0];
            waiting.RemoveAt(0);
            Search(source);
        }
        while (isActive && asking.Count < FactsAtOnce && Unknown().FirstOrDefault() is { } manga) AskAbout(manga.Id);
    }

    /// <summary>
    /// The manga to ask about, if an option needs it. While adult content is hidden, not those that only a source for adults
    /// found.
    /// </summary>
    private IEnumerable<SourceManga> Unknown() => ShowsAdult && !ShowsChapters && Order == SearchOrder.Relevance ? []
        : found.Where(group => ShowsAdult || !group.Source.IsNsfw).SelectMany(group => group.Mangas)
            .Where(manga => !facts.ContainsKey(manga.Id) && !asking.Contains(manga.Id)).DistinctBy(manga => manga.Id);

    private async void Search(Source source)
    {
        searching++;
        try
        {
            var page = await Ask(server => server.Browse(source.Id, SourceList.Search, Text, 1));
            if (page.Mangas.Length > 0) found.Add((source, [.. page.Mangas.DistinctBy(manga => manga.Id)]));
            else Empty.Add(source);
        }
        catch (ServerException e) { Failed.Add((source, e)); }
        searching--;
        Advance();
        Arrange();
    }

    private async void AskAbout(int manga)
    {
        asking.Add(manga);
        MangaFacts? answer = null;
        try { answer = await Ask(server => server.Facts(manga)); }
        // It is told in the count of the group.
        catch (ServerException) { }
        asking.Remove(manga);
        facts[manga] = answer;
        Advance();
        // All at once in the end, without the manga changing places at each answer.
        if (asking.Count == 0) Arrange(); else Changed?.Invoke();
    }

    private Task<T> Ask<T>(Func<Api, Task<T>> request) =>
        api() is { } server ? Task.Run(() => request(server)) : Task.FromException<T>(new ServerException(ServerError.NotAnswering));

    private void Arrange()
    {
        Groups = [.. found.Select(group =>
        {
            var mangas = group.Mangas.Where(manga => ShowsAdult || facts.GetValueOrDefault(manga.Id) is { IsAdult: false });
            // The sort is stable: the order of the source among equals, and those without an answer last.
            if (Order != SearchOrder.Relevance) mangas = mangas.OrderByDescending(manga => Rank(facts.GetValueOrDefault(manga.Id)) ?? long.MinValue);
            return new SearchGroup(group.Source, group.Mangas)
            {
                Shown = [.. mangas],
                Counts = (ShowsAdult ? 0 : group.Mangas.Count(manga => facts.GetValueOrDefault(manga.Id) is { IsAdult: true }),
                    ShowsAdult ? 0 : group.Mangas.Count(manga => !facts.ContainsKey(manga.Id)),
                    ShowsAdult && !ShowsChapters && Order == SearchOrder.Relevance ? 0 : group.Mangas.Count(manga => facts.TryGetValue(manga.Id, out var known) && known is null)),
            };
        })];
        Changed?.Invoke();
    }

    private long? Rank(MangaFacts? facts) => Order switch
    {
        SearchOrder.Chapters => facts?.Chapters,
        SearchOrder.Year => facts?.FirstUpload?.Year,
        _ => facts?.LastUpload?.Ticks,
    };
}
