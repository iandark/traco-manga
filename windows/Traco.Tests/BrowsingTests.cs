using Traco.Browsing;
using Traco.Decoding;
using Traco.Reading;
using Traco.Server;
using Windows.System;

namespace Traco.Tests;

/// <summary>The library, the details of a manga and the reading of its chapters, without a window.</summary>
[TestClass]
public sealed class BrowsingTests : IDisposable
{
    private readonly FakeServer server = new();
    private readonly string folder = Directory.CreateTempSubdirectory("traco-tests-").FullName;
    private readonly PreferencesFile file;
    private readonly ProgressQueue progress;

    public BrowsingTests() => (file, progress) = (new(Path.Combine(folder, "preferences.json")), new(server.Api));

    public void Dispose()
    {
        server.Dispose();
        file.Dispose();
        Directory.Delete(folder, recursive: true);
    }

    private static Manga Manga(params string[] genres) => new(7, "Título", null, null, null, genres, "ONGOING", null, true, null, null);
    private static Chapter Chapter(int id, bool isRead = false, int page = 0) => new(id, $"Chapter {id}", id, "0", null, isRead, false, false, page);

    private async Task<ChapterReading> Read(int index, ReadingStart start = ReadingStart.Resume)
    {
        Chapter[] chapters = [Chapter(1), Chapter(2), Chapter(3)];
        return new("local", Manga(), chapters, index, await OpenedChapter.Open(progress, chapters[index]), start, progress, file);
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task OpeningAChapterWritesNothingAndReadingItDoes()
    {
        var reading = await Read(0);
        reading.Shows(0, isAtEnd: false);
        reading.End();
        reading.Shows(1, isAtEnd: false);
        reading.Shows(2, isAtEnd: false);
        await Task.Delay(1200);
        Assert.AreEqual(ProgressOutcome.Saved, await progress.Flush(TimeSpan.FromSeconds(10)));
        reading.Shows(99, isAtEnd: true);
        var (page, isRead) = (0, false);
        reading.Left += (chapters, index, start) => (page, isRead) = (index, chapters[0].IsRead && start == ReadingStart.Resume);
        Assert.IsTrue(reading.Go(1, fromEnd: false));
        Assert.AreEqual((1, true), (page, isRead));
        Assert.IsFalse(reading.Go(-1, fromEnd: false));
        await progress.Flush(TimeSpan.FromSeconds(10));
        CollectionAssert.AreEqual(new[] { "progress 1:2", "progress 1:99" }, server.Log);
        Assert.AreEqual(new ReadingPosition(99, true), server.Position(1));
        // One already read opens at the start, and from the next one at the end: neither changes it.
        Assert.AreEqual((0, 99), ((await Read(0)).FirstPage, (await Read(0, ReadingStart.LastPage)).FirstPage));
        Assert.HasCount(2, server.Log);
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task TheReaderGoesFromAChapterToAnother()
    {
        var reading = await Read(1);
        List<(int, ReadingStart)> left = [];
        List<ReaderNotice> notices = [];
        reading.Left += (_, index, start) => left.Add((index, start));
        var reader = new Reader(reading, 100, file, (_, _) => Task.FromException<IPageImage>(new IOException()));
        reader.Screen = new NoScreen();
        reader.Noticed += notices.Add;
        reader.Refresh(isRestarting: true);
        Assert.AreEqual((ReadingMode.Single, true), (reader.Mode, reader.IsRightToLeft));
        foreach (var key in (VirtualKey[])[VirtualKey.N, (VirtualKey)0xDD, VirtualKey.P, (VirtualKey)0xDB, VirtualKey.Right]) Assert.IsTrue(reader.Press(key), key.ToString());
        CollectionAssert.AreEqual(((int, ReadingStart)[])[(2, ReadingStart.Resume), (2, ReadingStart.Resume), (0, ReadingStart.Resume),
            (0, ReadingStart.Resume), (0, ReadingStart.LastPage)], left);
        reader.Press(VirtualKey.End);
        reader.Press(VirtualKey.Space);
        Assert.AreEqual((2, ReadingStart.Resume), left[^1]);
        var last = new Reader(await Read(2), 100, file, (_, _) => Task.FromException<IPageImage>(new IOException())) { Screen = new NoScreen() };
        last.Noticed += notices.Add;
        last.NextChapter();
        CollectionAssert.AreEqual((ReaderNotice[])[ReaderNotice.NoNextChapter], notices);
        // A page that failed does not finish the chapter.
        reader.Dispose();
        last.Dispose();
        await progress.Flush(TimeSpan.FromSeconds(10));
        Assert.IsFalse(server.Position(2).IsRead);
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task EachMangaKeepsItsMode()
    {
        Assert.AreEqual(new MangaStyle(ReadingMode.Webtoon, ReadingDirection.LeftToRight), MangaStyle.Of(["Action", "Manhwa"]));
        Assert.AreEqual(new MangaStyle(ReadingMode.Single, ReadingDirection.RightToLeft), MangaStyle.Of(["Action"]));
        var reading = await Read(0);
        reading.Mode = ReadingMode.Double;
        file.Save();
        file.Dispose();
        using var saved = new PreferencesFile(Path.Combine(folder, "preferences.json"));
        Assert.AreEqual(new MangaStyle(ReadingMode.Double, ReadingDirection.RightToLeft), saved.Values.Styles["local 7"]);
        Assert.AreEqual(ReadingMode.Single, saved.Values.Mode);
    }

    [TestMethod]
    public async Task TheLibraryHasCategoriesAndASearch()
    {
        var library = new LibraryModel(() => server.Api);
        server.Response = FakeServer.Ok("""
            {"data":{"categories":{"nodes":[{"id":0,"name":"Default","order":0,"default":true},{"id":5,"name":"Lendo","order":1,"default":false}]},
            "mangas":{"nodes":[
              {"id":1,"title":"Ação","thumbnailUrl":null,"unreadCount":2,"downloadCount":0,"categories":{"nodes":[{"id":5}]},"source":null},
              {"id":2,"title":"Berserk","thumbnailUrl":"/cover","unreadCount":0,"downloadCount":0,"categories":{"nodes":[]},"source":{"displayName":"X (PT)"}}]}}}
            """);
        Assert.IsNull(await library.Load());
        CollectionAssert.AreEqual(((LibraryFilter, string?, int)[])[(LibraryFilter.All, null, 2), (new(5), "Lendo", 1), (LibraryFilter.Uncategorized, null, 1)], library.Filters);
        library.Find("acao");
        Assert.AreEqual("Ação", library.Shown.Single().Title);
        library.Choose(LibraryFilter.Uncategorized);
        Assert.IsEmpty(library.Shown);
        library.Find("");
        Assert.AreEqual("Berserk", library.Shown.Single().Title);
        // What there was stays, and the failure is told.
        server.Response = FakeServer.Http("500 Oops", []);
        Assert.IsNotNull(await library.Load());
        Assert.AreEqual((true, null, false), (library.IsLoaded, library.Failure, library.IsEmpty));
        // Without categories there is nothing to choose.
        server.Response = FakeServer.Ok("""{"data":{"categories":{"nodes":[]},"mangas":{"nodes":[]}}}""");
        await library.Load();
        Assert.AreEqual((LibraryFilter.All, 0, true), (library.Filter, library.Filters.Length, library.IsEmpty));
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ChaptersAreMarkedByHand()
    {
        static string Node(int id, bool isRead) =>
            $$"""{"id":{{id}},"name":"C{{id}}","sourceOrder":{{id}},"uploadDate":"0","scanlator":null,"isRead":{{(isRead ? "true" : "false")}},"isBookmarked":false,"isDownloaded":false,"lastPageRead":3}""";
        server.Response = FakeServer.Ok($$$"""
            {"data":{"chapters":{"nodes":[{{{Node(1, true)}}},{{{Node(2, false)}}},{{{Node(3, false)}}}] },
            "manga":{"id":7,"title":"T","author":null,"artist":null,"description":null,"genre":[],"status":"ONGOING","realUrl":"javascript:x","inLibrary":true,"thumbnailUrl":null,"source":null} } }
            """);
        var details = new DetailsModel(7, "?", () => progress, new());
        Assert.IsNull(await details.Load());
        Assert.AreEqual(("T", 1, null), (details.Title, details.Next, details.Manga!.WebPage));
        Assert.AreEqual("3 2 1", string.Join(' ', details.Shown.Select(chapter => chapter.Id)));
        details.ShowsOnlyUnread = true;
        details.IsNewestFirst = false;
        Assert.AreEqual("2 3", string.Join(' ', details.Shown.Select(chapter => chapter.Id)));
        server.Response = null;
        await details.SetRead(details.UnreadBefore(details.Chapters[2]), true);
        Assert.AreEqual((2, new ReadingPosition(0, true)), (details.Next, details.Chapters[1].Position));
        CollectionAssert.AreEqual(new[] { "read 2 True" }, server.Log);
    }

    private sealed class NoScreen : IReaderScreen
    {
        public double ScreenHeight => 100;
        public bool IsAtEnd => false;
        public bool IsFullScreen => false;
        public void Refresh(bool isRestarting) { }
        public void ImageArrived(int page) { }
        public bool Scroll(double distance) => false;
        public void ToggleFullScreen() { }
        public void Close() { }
    }
}
