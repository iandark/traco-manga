using System.Text.Json;
using System.Text.Json.Nodes;

namespace Traco.Server;

// Updates, history and downloads.
public sealed partial class Api
{
    /// <summary>What is fetched this long after the manga entered the library is not new: in seconds.</summary>
    private const long NewChapterMargin = 300;

    /// <summary>
    /// New chapters of the library, the newest first. One is new if it was fetched after the manga entered the library: those
    /// that came with it are left out.
    /// </summary>
    public async Task<ListedChapter[]> Updates(int limit)
    {
        const int PageSize = 300, MaxPages = 5;
        var query = $$"""
            query($offset: Int!, $first: Int!) {
                chapters(filter: { inLibrary: { equalTo: true } }, orderBy: FETCHED_AT, orderByType: DESC, first: $first, offset: $offset) {
                    nodes { {{ListedChapter.Fields}} }
                }
            }
            """;
        List<ListedChapter> found = [];
        Dictionary<int, long?> firsts = [];
        for (var page = 0; page < MaxPages && found.Count < limit; page++)
        {
            var data = await Query(query, new() { ["offset"] = page * PageSize, ["first"] = PageSize });
            var chapters = Field(data, "chapters", ServerFormat.Default.NodesListedChapter).Items;
            ListedChapter[] later = [.. chapters.Where(chapter => chapter.Fetched > chapter.Manga.AddedAt + NewChapterMargin)];
            // The first ones of a manga are not new either, even if they came later than it: the fetch when it was added may
            // have failed.
            await FindFirstFetches([.. later.Select(chapter => chapter.Manga.Id).Distinct().Where(id => !firsts.ContainsKey(id))], firsts);
            found.AddRange(later.Where(chapter => firsts[chapter.Manga.Id] is not { } first || chapter.Fetched > first + NewChapterMargin));
            if (chapters.Length < PageSize) break;
        }
        return [.. found.Take(limit)];
    }

    /// <summary>When each manga first had chapters.</summary>
    private async Task FindFirstFetches(int[] mangas, Dictionary<int, long?> firsts)
    {
        if (mangas.Length == 0) return;
        var data = await Query($"{{ {string.Concat(mangas.Select(id =>
            $"m{id}: chapters(condition: {{ mangaId: {id} }}, orderBy: FETCHED_AT, orderByType: ASC, first: 1) {{ nodes {{ fetchedAt }} }} "))}}}");
        foreach (var id in mangas)
            firsts[id] = Field(data, $"m{id}", ServerFormat.Default.NodesFetchTime).Items is [var first, ..] ? Moment.Number(first.FetchedAt) : null;
    }

    /// <summary>
    /// The last chapter opened of each manga, the newest first, without those that are hidden. It goes on until there are
    /// enough, so that the hidden ones do not take the place of the others.
    /// </summary>
    public async Task<ListedChapter[]> History(int limit, Func<ListedChapter, bool> isShown)
    {
        const int PageSize = 500, MaxPages = 20;
        var query = $$"""
            query($first: Int!, $offset: Int!) {
                chapters(filter: { lastReadAt: { greaterThan: "0" } }, orderBy: LAST_READ_AT, orderByType: DESC, first: $first, offset: $offset) {
                    nodes { {{ListedChapter.Fields}} }
                }
            }
            """;
        List<ListedChapter> found = [];
        HashSet<int> mangas = [];
        for (var page = 0; page < MaxPages && found.Count < limit; page++)
        {
            var data = await Query(query, new() { ["offset"] = page * PageSize, ["first"] = PageSize });
            var chapters = Field(data, "chapters", ServerFormat.Default.NodesListedChapter).Items;
            found.AddRange(chapters.Where(chapter => mangas.Add(chapter.Manga.Id) && isShown(chapter)));
            if (chapters.Length < PageSize) break;
        }
        return [.. found.Take(limit)];
    }

    /// <summary>Asks the sources for new chapters of the library. Returns whether the server says that it is doing it.</summary>
    public async Task<bool> UpdateLibrary() => Field(
        await Query("mutation { updateLibrary(input: {}) { updateStatus { jobsInfo { isRunning } } } }"), "updateLibrary",
        ServerFormat.Default.StartedUpdate).UpdateStatus?.JobsInfo?.IsRunning == true;

    public async Task<UpdateJobs> LibraryUpdate() => Field(
        await Query("{ libraryUpdateStatus { jobsInfo { isRunning finishedJobs totalJobs skippedMangasCount } } }"), "libraryUpdateStatus",
        ServerFormat.Default.UpdateStatus).JobsInfo;

    public async Task<DownloadQueue> Downloads() => Field(await Query("""
        {
            downloadStatus {
                state queue { progress state tries chapter { id name } manga { id title thumbnailUrl } }
            }
        }
        """), "downloadStatus", ServerFormat.Default.DownloadQueue);

    public Task Enqueue(IReadOnlyCollection<int> chapters) => ChangeChapters("enqueueChapterDownloads", chapters);
    public Task Dequeue(IReadOnlyCollection<int> chapters) => ChangeChapters("dequeueChapterDownloads", chapters);
    public Task DeleteDownloads(IReadOnlyCollection<int> chapters) => ChangeChapters("deleteDownloadedChapters", chapters);
    public Task RunDownloads(bool isRunning) => ChangeAll(isRunning ? "startDownloader" : "stopDownloader");
    public Task ClearDownloads() => ChangeAll("clearDownloader");

    private Task ChangeAll(string name) => Change(name, $$"""mutation { {{name}}(input: {}) { clientMutationId } }""", []);

    /// <summary>Without chapters there is no request: the server would wait for a change that never comes.</summary>
    private Task ChangeChapters(string name, IReadOnlyCollection<int> chapters) => chapters.Count == 0 ? Task.CompletedTask
        : Change(name, $$"""mutation($ids: [Int!]!) { {{name}}(input: { ids: $ids }) { clientMutationId } }""",
            new() { ["ids"] = new JsonArray([.. chapters.Select(id => (JsonNode)id)]) });
}
