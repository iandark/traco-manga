using System.Globalization;
using System.Text.Json.Nodes;
using Traco.Browsing;
using Traco.Server;

namespace Traco.Tests;

/// <summary>Updates, history, downloads, sources and the search in all of them, without a window.</summary>
[TestClass]
public sealed class ListTests : IDisposable
{
    private readonly FakeServer server = new();
    private readonly string folder = Directory.CreateTempSubdirectory("traco-tests-").FullName;
    private readonly PreferencesFile file;

    public ListTests() => file = new(Path.Combine(folder, "preferences.json"));

    public void Dispose()
    {
        server.Dispose();
        file.Dispose();
        Directory.Delete(folder, recursive: true);
    }

    private static string Data(string content) => $$$"""{"data":{{{{content}}}}}""";

    private static string Listed(int id, int manga, long fetched = 0, long read = 0, long added = 0) => $$$"""
        {"id":{{{id}}},"name":"C{{{id}}}","isRead":false,"isDownloaded":false,"lastPageRead":0,"fetchedAt":"{{{fetched}}}","lastReadAt":"{{{read}}}",
         "manga":{"id":{{{manga}}},"title":"M{{{manga}}}","thumbnailUrl":null,"inLibraryAt":"{{{added}}}"}}
        """;

    private static string Ids(IEnumerable<ListedChapter> chapters) => string.Join(' ', chapters.Select(chapter => chapter.Id));

    // Updates

    [TestMethod]
    public async Task ChaptersThatCameWithTheMangaAreNotNew()
    {
        var first = new Dictionary<string, string> { ["m1"] = """[{"fetchedAt":"1000"}]""", ["m2"] = """[{"fetchedAt":"5000"}]""", ["m3"] = "[]" };
        server.Answers = (query, _) => query.Contains("m1:") || query.Contains("m2:")
            ? Data(string.Join(',', first.Where(pair => query.Contains(pair.Key + ":")).Select(pair => $$"""
                "{{pair.Key}}":{"nodes":{{pair.Value}}}
                """)))
            // 5: after the manga and its first ones; 4: with them; 3: with the first ones, which came late; 2: without first ones known.
            : Data($$"""
                "chapters":{"nodes":[{{Listed(5, 1, 9000, added: 1000)}},{{Listed(4, 1, 1300, added: 1000)}},{{Listed(3, 2, 5300, added: 1000)}},{{Listed(2, 3, 5000, added: 1000)}}]}
                """);
        Assert.AreEqual("5 2", Ids(await server.Api.Updates(200)));
        Assert.AreEqual("5", Ids(await server.Api.Updates(1)));
    }

    /// <summary>The checks of an update, one answer after another; what the user asks for goes between them.</summary>
    private static async Task<(UpdateResult Result, int Checks, int Shown)> Follow(string answers, Action<LibraryUpdate, int>? before = null)
    {
        var (checks, shown) = (0, 0);
        LibraryUpdate? update = null;
        update = new(() =>
        {
            before?.Invoke(update!, checks);
            var answer = answers[Math.Min(checks++, answers.Length - 1)];
            return answer switch
            {
                'x' => Task.FromException<UpdateJobs>(new ServerException(ServerError.NotAnswering)),
                'r' => Task.FromResult(new UpdateJobs(true, 1, 3, 0)),
                's' => Task.FromResult(new UpdateJobs(false, 3, 3, 2)),
                'c' => Task.FromResult(new UpdateJobs(false, 1, 3, 0)),
                _ => Task.FromResult(new UpdateJobs(false, 3, 3, 0)),
            };
        }, () => Task.CompletedTask);
        if (before is not null) before(update, -1);
        var result = await update.Follow(_ => shown++);
        return (result, checks, shown);
    }

    [TestMethod]
    [DataRow("i", UpdateEnd.None, 1)]
    [DataRow("rri", UpdateEnd.Done, 3)]
    [DataRow("rs", UpdateEnd.Skipped, 2)]
    [DataRow("rc", UpdateEnd.Stopped, 2)]
    [DataRow("rxxxxri", UpdateEnd.Done, 7)]
    [DataRow("rx", UpdateEnd.Lost, 6)]
    [DataRow("x", UpdateEnd.None, 5)]
    public async Task AnUpdateIsFollowedToItsEnd(string answers, UpdateEnd end, int checks)
    {
        var (result, made, _) = await Follow(answers);
        Assert.AreEqual((end, checks), (result.End, made));
    }

    [TestMethod]
    [DataRow("i", false, UpdateEnd.Unconfirmed, 4)]
    [DataRow("s", false, UpdateEnd.Skipped, 4)]
    [DataRow("i", true, UpdateEnd.Done, 1)]
    [DataRow("iiri", false, UpdateEnd.Done, 4)]
    [DataRow("x", false, UpdateEnd.Lost, 5)]
    public async Task AnUpdateAskedForMayTakeToStart(string answers, bool isRunning, UpdateEnd end, int checks)
    {
        var (result, made, _) = await Follow(answers, (update, check) => { if (check == -1) update.WasAsked(isRunning); });
        Assert.AreEqual((end, checks), (result.End, made));
    }

    [TestMethod]
    public async Task AnUpdateAskedForDuringTheLastFailureIsFollowed()
    {
        // The fifth failure in a row is of a check made before the request, which has a count of its own.
        var (result, checks, shown) = await Follow("rxxxxxxxri", (update, check) => { if (check == 5) update.WasAsked(true); });
        Assert.AreEqual((UpdateEnd.Done, 10, 2), (result.End, checks, shown));
    }

    // History

    [TestMethod]
    public async Task TheHistoryHasOneChapterOfEachMangaAndHidesThem()
    {
        var history = new HistoryModel(() => server.Api, "local", file);
        var last = Listed(9, 1, read: 900);
        server.Answers = (_, _) => Data($$"""
            "chapters":{"nodes":[{{last}},{{Listed(8, 2, read: 800)}},{{Listed(7, 1, read: 700)}},{{Listed(6, 3, read: 600)}}]}
            """);
        Assert.IsNull(await history.Load());
        Assert.AreEqual("9 8 6", Ids(history.Chapters));
        history.Hide(history.Chapters[0]);
        Assert.AreEqual("8 6", Ids(history.Chapters));
        await history.Load();
        Assert.AreEqual("8 6", Ids(history.Chapters), "Not the older chapter in its place.");
        last = Listed(9, 1, read: 901);
        await history.Load();
        Assert.AreEqual("9 8 6", Ids(history.Chapters), "Read again.");
        history.Clear();
        await history.Load();
        Assert.IsEmpty(history.Chapters);
        Assert.IsEmpty(file.Values.HistoryHidden);
    }

    [TestMethod]
    public async Task HiddenHistoryDoesNotTakeThePlaceOfTheRest()
    {
        server.Answers = (_, variables) => (int)variables["offset"]! == 0
            ? Data($$"""
                "chapters":{"nodes":[{{string.Join(',', Enumerable.Range(1, 500).Select(id => Listed(id, id, read: 5000 - id)))}}]}
                """)
            : Data($$"""
                "chapters":{"nodes":[{{Listed(777, 777, read: 10)}}]}
                """);
        Assert.AreEqual("500 777", Ids(await server.Api.History(3, chapter => chapter.Id >= 500)));
    }

    // Downloads

    [TestMethod]
    public async Task TheQueueIsAskedAgainAfterAChange()
    {
        List<string> asked = [];
        server.Answers = (query, variables) =>
        {
            var name = query.Contains("downloadStatus") ? "downloadStatus" : query.Contains("dequeue") ? "dequeueChapterDownloads" : "stopDownloader";
            asked.Add(name);
            return name != "downloadStatus" ? Data($$"""
                "{{name}}":{"clientMutationId":null}
                """) : Data("""
                "downloadStatus":{"state":"STARTED","queue":[
                  {"progress":0.4,"state":"DOWNLOADING","tries":0,"chapter":{"id":1,"name":"C1"},"manga":{"id":2,"title":"M","thumbnailUrl":null}},
                  {"progress":1,"state":"FINISHED","tries":0,"chapter":{"id":3,"name":"C3"},"manga":{"id":2,"title":"M","thumbnailUrl":null}}]}
                """);
        };
        var downloads = new DownloadsModel(() => server.Api);
        await downloads.Remove(5);
        await downloads.Run(false);
        Assert.AreEqual((true, 1, DownloadState.Downloading), (downloads.IsRunning, downloads.Pending, downloads.Queue[0].State));
        CollectionAssert.AreEqual((string[])["dequeueChapterDownloads", "downloadStatus", "stopDownloader", "downloadStatus"], asked);
        // The server would wait for a change that never comes.
        await server.Api.Enqueue([]);
        Assert.HasCount(4, asked);
    }

    // Sources

    private static Source Site(string id, bool isAdult = false, string language = "en") => new(id, language, $"S{id}", null, isAdult, true);

    private static string Page(bool hasNext, params int[] ids) => Data($$"""
        "fetchSourceManga":{"hasNextPage":{{(hasNext ? "true" : "false")}},"mangas":[{{string.Join(',', ids.Select(id => $$"""{"id":{{id}},"title":"M{{id}}","thumbnailUrl":null}"""))}}]}
        """);

    [TestMethod]
    public async Task ASourceComesPageByPageWithoutRepeating()
    {
        List<string> asked = [];
        server.Answers = (_, variables) =>
        {
            var (type, page) = ((string)variables["type"]!, (int)variables["page"]!);
            asked.Add($"{type} {page} {variables["query"]}");
            // From the third page on, always the same one.
            return type == "SEARCH" ? Page(false) : page switch { 1 => Page(true, 1, 2), 2 => Page(true, 2, 3), _ => Page(true, 3) };
        };
        var source = new SourceModel(() => server.Api, Site("9"));
        await source.LoadMore();
        await source.LoadMore();
        Assert.AreEqual("1 2 3", string.Join(' ', source.Mangas.Select(manga => manga.Id)));
        await source.LoadMore();
        await source.LoadMore();
        Assert.AreEqual((3, 5, false), (source.Mangas.Count, asked.Count, source.IsLoadingMore), "Three in a row without anything new end it.");
        await source.Show(SourceList.Search, "x");
        Assert.AreEqual(("SEARCH 1 x", 0, true), (asked[^1], source.Mangas.Count, source.IsLoaded));
        // A failure is told, and only asked again when the user does it.
        server.Response = FakeServer.Http("500 Oops", []);
        Assert.IsNotNull(await source.Show(SourceList.Latest));
        Assert.IsNotNull(source.Failure);
        Assert.IsNull(await source.LoadMore());
    }

    [TestMethod]
    public void SourcesAreOfTheChosenLanguages()
    {
        var filter = new SourceFilter(file);
        filter.Show("ja", true);
        Assert.IsTrue(filter.Has("ja", false) && filter.Has("all", false) && filter.Has("localsourcelang", false));
        Assert.IsFalse(filter.Has("ja", true));
        filter.ShowsAdult = true;
        Assert.IsTrue(filter.Has("ja", true));
        filter.Show("ja", false);
        Assert.IsFalse(filter.Has("ja", false));
        CollectionAssert.DoesNotContain(filter.Choices(["all", "ja"]), "all");
        CollectionAssert.AreEqual((string[])["pt-BR", "pt", "en"], SourceFilter.Usual(new("pt-BR")));
        CollectionAssert.AreEqual((string[])["en"], SourceFilter.Usual(new("en-US")));
        Assert.AreEqual("not a language", SourceFilter.Name("not a language"));
        Assert.AreEqual(char.ToUpper(new CultureInfo("ja").DisplayName[0]), SourceFilter.Name("ja")![0]);
    }

    [TestMethod]
    public async Task ExtensionsAreInGroups()
    {
        static string Node(string name, string language, bool isInstalled, bool hasUpdate) => new JsonObject
        {
            ["pkgName"] = $"x.{name}", ["name"] = name, ["lang"] = language, ["versionName"] = "1", ["iconUrl"] = null, ["isInstalled"] = isInstalled,
            ["hasUpdate"] = hasUpdate, ["isObsolete"] = false, ["isNsfw"] = false,
        }.ToJsonString();
        var isKnown = false;
        server.Answers = (query, _) =>
        {
            if (query.Contains("extensionStores")) return Data("""
                "extensionStores":{"nodes":[{"indexUrl":"https://example.org/index.min.json","name":null}]}
                """);
            var list = string.Join(',', Node("B", "xx", true, false), Node("A", "en", false, false), Node("C", "xx", false, false), Node("D", "en", true, true));
            isKnown |= query.Contains("fetchExtensions");
            return query.Contains("fetchExtensions") ? Data($$"""
                "fetchExtensions":{"extensions":[{{list}}]}
                """) : Data($$"""
                "extensions":{"nodes":[{{(isKnown ? list : "")}}]}
                """);
        };
        var filter = new SourceFilter(file);
        filter.Show("en", true);
        var extensions = new ExtensionsModel(() => server.Api, filter);
        Assert.IsNull(await extensions.Load());
        Assert.IsTrue(isKnown, "Without any known, the repositories are read.");
        Assert.AreEqual("Updates D, Installed B, Available A", string.Join(", ", Enum.GetValues<ExtensionGroup>()
            .Select(group => $"{group} {string.Join(' ', extensions.Shown[group].Select(extension => extension.Name))}")));
        extensions.Find("x.b");
        Assert.AreEqual("B", extensions.Shown.Single().Single().Name);
    }

    [TestMethod]
    [DataRow("Action|Ecchi", "", false, false)]
    [DataRow("Action| hentai ", "", false, true)]
    [DataRow("", "| Female | x |", false, true)]
    [DataRow("Doujinshi", "", false, false)]
    [DataRow("Doujinshi", "", true, true)]
    [DataRow("Action", "A story", true, false)]
    public void AdultMangaAreKnownByTheirSigns(string genres, string description, bool isSourceForAdults, bool isAdult) =>
        Assert.AreEqual(isAdult, AdultContent.Has(genres.Split('|'), description, isSourceForAdults));

    // Search

    private static string Facts(string genre, params long[] uploads) => Data($$"""
        "manga":{"genre":["{{genre}}"],"description":null,"initialized":true,"source":null},"chapters":{"nodes":[{{string.Join(',', uploads.Select(date => $$"""{"uploadDate":"{{date}}"}"""))}}]}
        """);

    private static async Task Until(Func<bool> isDone)
    {
        for (var tries = 0; !isDone(); tries++)
        {
            Assert.IsLessThan(500, tries, "It took too long.");
            await Task.Delay(10);
        }
    }

    private static string Shown(SearchModel search) =>
        string.Join(" | ", search.Groups.OrderBy(group => group.Source.Id).Select(group => $"{group.Source.Id}: {string.Join(' ', group.Shown.Select(manga => manga.Id))}"));

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ASearchHidesAdultsAndSorts()
    {
        List<string> sources = [];
        List<int> facts = [];
        server.Answers = (query, variables) =>
        {
            lock (sources)
            {
                if (query.Contains("fetchSourceManga"))
                {
                    sources.Add((string)variables["source"]!);
                    return (string)variables["source"]! switch
                    {
                        "1" => Page(true, 11, 12, 13), "2" => Page(false, 21, 11), "3" => Page(false),
                        _ => """{"errors":[{"message":"HTTP error 404"}]}""",
                    };
                }
                facts.Add((int)variables["id"]!);
                return (int)variables["id"]! switch
                {
                    11 => Facts("Action", 1_000), 12 => Facts("Action", 1_000, 2_000, long.MaxValue), 21 => Facts("Hentai", 1_000), _ => """{"errors":[{"message":"no"}]}""",
                };
            }
        };
        var search = new SearchModel(() => server.Api, "x", [Site("1"), Site("2", isAdult: true), Site("3"), Site("4")], showsAdult: false);
        search.Resume();
        await Until(() => search.Done == 3 && search.Checking == 0);
        Assert.AreEqual("1: 11 12", Shown(search));
        Assert.AreEqual((0, 0, 1), search.Groups[0].Counts);
        Assert.AreEqual(("3", ServerError.SitePageNotFound), (search.Empty.Single().Id, ((ServerException)search.Failed.Single().Failure).Error));
        CollectionAssert.DoesNotContain(sources, "2");
        CollectionAssert.AreEquivalent((int[])[11, 12, 13], facts);

        search.Choose(showsAdult: true, showsChapters: false, SearchOrder.Relevance);
        await Until(() => search.Done == 4);
        Assert.AreEqual("1: 11 12 13 | 2: 21 11", Shown(search));
        Assert.HasCount(3, facts, "No option needs more.");

        search.Choose(showsAdult: true, showsChapters: true, SearchOrder.Chapters);
        await Until(() => search.Checking == 0);
        Assert.AreEqual("1: 12 11 13 | 2: 21 11", Shown(search));
        Assert.AreEqual((3, null), (search.ChaptersOf(search.Groups[0].Shown[0]), search.ChaptersOf(search.Groups[0].Shown[2])));
        CollectionAssert.AreEquivalent((int[])[11, 12, 13, 21], facts, "Each one only once.");

        search.Choose(showsAdult: false, showsChapters: false, SearchOrder.Relevance);
        Assert.AreEqual("1: 11 12 | 2: 11", Shown(search));
        search.Pause();
    }
}
