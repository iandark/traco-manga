using Traco.Server;

namespace Traco.Browsing;

/// <summary>The manga of a source: the popular ones, the latest or those of a search. They come page by page.</summary>
public sealed class SourceModel(Func<Api?> api, Source source, string search = "") : Loader
{
    /// <summary>After as many pages in a row without anything new, the list ends: some sources send the same one forever.</summary>
    private const int MaxRepeatedPages = 3;

    private readonly HashSet<int> known = [];
    private int page, repeated, number;
    private bool hasMore = true;

    public Source Source => source;
    public SourceList List { get; private set; } = search.Length > 0 ? SourceList.Search : SourceList.Popular;
    public string Search { get; private set; } = search;
    public List<SourceManga> Mangas { get; } = [];
    public bool IsLoadingMore { get; private set; }

    /// <summary>It is another list, from its start.</summary>
    public event Action? Restarted;

    public Task<Exception?> Show(SourceList list, string search = "")
    {
        (List, Search) = (list, search);
        return Restart();
    }

    public Task<Exception?> Restart()
    {
        number++;
        (page, repeated, hasMore, IsLoadingMore) = (0, 0, true, false);
        known.Clear();
        Mangas.Clear();
        Reset();
        Restarted?.Invoke();
        return LoadMore();
    }

    /// <summary>The next page, unless it is already coming or there is none.</summary>
    public async Task<Exception?> LoadMore()
    {
        if (IsLoadingMore || !hasMore || api() is not { } server) return null;
        var mine = number;
        IsLoadingMore = true;
        Notify();
        while (true)
        {
            var (list, text, next, count) = (List, Search, page + 1, Mangas.Count);
            var failure = await Load(() => server.Browse(source.Id, list, text, next), found =>
            {
                page = next;
                Mangas.AddRange(found.Mangas.Where(manga => known.Add(manga.Id)));
                repeated = Mangas.Count > count ? 0 : repeated + 1;
                hasMore = found.HasNextPage && repeated < MaxRepeatedPages;
            });
            // Another list took its place.
            if (mine != number) return null;
            if (failure is null && Mangas.Count == count && hasMore) continue;
            // What failed is not asked for again just by scrolling.
            if (failure is not null) hasMore = false;
            IsLoadingMore = false;
            Notify();
            return failure;
        }
    }
}
