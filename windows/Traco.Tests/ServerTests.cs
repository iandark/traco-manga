using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Traco.Browsing;
using Traco.Server;

namespace Traco.Tests;

[TestClass]
public sealed class ServerTests : IDisposable
{
    private readonly FakeServer server = new();
    private readonly string folder = Directory.CreateTempSubdirectory("traco-tests-").FullName;

    public required TestContext TestContext { get; init; }
    private CancellationToken Cancellation => TestContext.CancellationToken;

    public void Dispose()
    {
        server.Dispose();
        Directory.Delete(folder, recursive: true);
    }

    [TestMethod]
    public async Task OnlyOneServerUsesTheFolder()
    {
        var files = new ServerFiles(folder);
        var first = await files.Take(TimeSpan.Zero, Cancellation);
        await Assert.ThrowsAsync<IOException>(() => files.Take(TimeSpan.FromMilliseconds(150), Cancellation));
        var second = files.Take(TimeSpan.FromSeconds(10), Cancellation);
        await Task.Delay(150, Cancellation);
        Assert.IsFalse(second.IsCompleted);
        first.Dispose();
        (await second).Dispose();
    }

    // Client

    [TestMethod]
    public async Task ThePasswordOnlyGoesToTheServer()
    {
        server.Response = FakeServer.Ok("""{"data":{"aboutServer":{"version":"v2"}}}""");
        Assert.IsTrue(await server.Api.Ping(Cancellation));
        Assert.Contains("Authorization: Basic " + Convert.ToBase64String("traco:secret"u8), server.Received);

        using var other = new FakeServer { Response = FakeServer.Ok("cover") };
        (await server.Api.File(other.Address + "/cover.jpg", Cancellation)).Dispose();
        Assert.DoesNotContain("Authorization", other.Received);
        // Nor by a redirect.
        server.Response = FakeServer.Http("302 Found", [], $"Location: {other.Address}/again\r\n");
        (await server.Api.File("/cover", Cancellation)).Dispose();
        Assert.Contains("/again", other.Received);
        Assert.DoesNotContain("Authorization", other.Received);
    }

    [TestMethod]
    [DataRow("""{"data":null}""")]
    [DataRow("""{"data":{}}""")]
    [DataRow("""{"data":{"fetchChapterPages":null}}""")]
    [DataRow("""{"data":{"fetchChapterPages":{"chapter":null}}}""")]
    [DataRow("""{"data":{"fetchChapterPages":{"pages":null,"chapter":null}}}""")]
    [DataRow("[]")]
    [DataRow("<html>")]
    public async Task AnIncompleteAnswerIsAnError(string answer)
    {
        server.Response = FakeServer.Ok(answer);
        var error = await Assert.ThrowsExactlyAsync<ServerException>(() => server.Api.Pages(1));
        Assert.AreEqual(ServerError.InvalidResponse, error.Error);
    }

    [TestMethod]
    public async Task AChangeThatWasNotMadeIsAnError()
    {
        server.Response = FakeServer.Ok("""{"data":{"updateChapter":{"chapter":{"id":1,"isRead":false,"lastPageRead":3,"pageCount":9}}}}""");
        await server.Api.SetProgress(1, new(3, false));
        Assert.AreEqual(ServerError.NotSaved, (await Assert.ThrowsExactlyAsync<ServerException>(() => server.Api.SetProgress(1, new(4, false)))).Error);
        server.Response = FakeServer.Ok("""{"data":{"updateChapters":{"chapters":[{"id":1,"isRead":true,"lastPageRead":0,"pageCount":9}]}}}""");
        Assert.AreEqual(ServerError.NotSaved, (await Assert.ThrowsExactlyAsync<ServerException>(() => server.Api.SetRead([1, 2], true))).Error);
    }

    [TestMethod]
    public async Task TheLibraryIsInOrder()
    {
        server.Response = FakeServer.Ok("""
            {"data":{
                "categories":{"nodes":[{"id":0,"name":"Default","order":0,"default":true},{"id":2,"name":"B","order":2,"default":false},{"id":1,"name":"A","order":1,"default":false}]},
                "mangas":{"nodes":[
                    {"id":7,"title":"zebra","thumbnailUrl":null,"unreadCount":2,"downloadCount":0,"categories":{"nodes":[{"id":0}]},"source":null},
                    {"id":8,"title":"Árvore","thumbnailUrl":"/c","unreadCount":0,"downloadCount":1,"categories":{"nodes":[{"id":1}]},"source":{"displayName":"Local"}}]}}}
            """);
        var library = await server.Api.Library();
        CollectionAssert.AreEqual(new[] { "A", "B" }, library.Categories.Select(category => category.Name).ToArray());
        CollectionAssert.AreEqual(new[] { "Árvore", "zebra" }, library.Mangas.Select(manga => manga.Title).ToArray());
        Assert.AreEqual("/api/v1/manga/7/thumbnail", library.Mangas[1].Cover);
        Assert.IsTrue(library.Mangas[1].IsUncategorized);
        Assert.IsTrue(library.Mangas[0].IsIn(1));
    }

    [TestMethod]
    [DataRow("Exception while fetching data (/x) : java.net.UnknownHostException: site.example", ServerError.SiteNotFound, null)]
    [DataRow("java.net.SocketTimeoutException", ServerError.SiteSlow, null)]
    [DataRow("HTTP error 404", ServerError.SitePageNotFound, null)]
    [DataRow("HTTP error 503\n at x", ServerError.SiteFailing, 503)]
    [DataRow("HTTP error 418", ServerError.SiteError, 418)]
    [DataRow("Exception while fetching data (/x) : java.io.IOException: No luck\n\tat y", ServerError.Message, "No luck")]
    [DataRow("Note: this stays", ServerError.Message, "Note: this stays")]
    public void ErrorsOfTheServerAreExplained(string message, ServerError error, object? detail)
    {
        var explained = ServerException.From(message);
        Assert.AreEqual(error, explained.Error);
        Assert.AreEqual(detail, explained.Detail);
    }

    // Download

    private ServerFiles Files(byte[] released) =>
        new(folder, new(new(server.Address + "/server.jar"), released.Length, Convert.ToHexString(SHA256.HashData(released))));

    [TestMethod]
    public async Task OnlyTheReleasedProgramIsKept()
    {
        var released = "released"u8.ToArray();
        var files = Files(released);
        await File.WriteAllTextAsync(Path.Combine(folder, "older.jar"), "", Cancellation);
        foreach (var wrong in new[] { "releasee", "release", "released more" })
        {
            server.Response = FakeServer.Ok(wrong);
            Assert.AreEqual(ServerError.WrongDownload, (await Assert.ThrowsExactlyAsync<ServerException>(() => Download(files))).Error, wrong);
            CollectionAssert.AreEqual(new[] { "older.jar" }, Directory.GetFiles(folder).Select(Path.GetFileName).ToArray());
        }
        server.Response = FakeServer.Http("404 Not Found", []);
        Assert.AreEqual(ServerError.DownloadFailed, (await Assert.ThrowsExactlyAsync<ServerException>(() => Download(files))).Error);
        Assert.IsFalse(files.HasJar);

        server.Response = FakeServer.Http("200 OK", released);
        await Download(files);
        Assert.IsTrue(files.HasJar);
        CollectionAssert.AreEqual(new[] { "server.jar" }, Directory.GetFiles(folder).Select(Path.GetFileName).ToArray());
        // Cut short by the disk.
        await File.WriteAllTextAsync(files.Jar, "rel", Cancellation);
        Assert.IsFalse(files.HasJar);
    }

    private Task Download(ServerFiles files) => files.Download(Api.Client, new Progress<double>(), Cancellation);

    // Progress

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task OnlyTheNewestPositionIsSent()
    {
        var queue = new ProgressQueue(server.Api);
        var (arrived, released) = server.Hold("updateChapter(");
        queue.Save(1, 10, new(1, false));
        await arrived;
        queue.Save(1, 10, new(2, false));
        queue.Save(1, 10, new(3, false));
        Assert.AreEqual(ProgressOutcome.TimedOut, await queue.Flush(TimeSpan.FromMilliseconds(50)));
        released.SetResult();
        Assert.AreEqual(ProgressOutcome.Saved, await Flush(queue));
        CollectionAssert.AreEqual(new[] { "progress 10:1", "progress 10:3" }, server.Log);
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ARefusedPositionIsKept()
    {
        var queue = new ProgressQueue(server.Api);
        server.Failing.Add(10);
        queue.Save(1, 10, new(5, false));
        queue.Save(2, 20, new(6, true));
        Assert.AreEqual(ProgressOutcome.Failed, await Flush(queue));
        Assert.AreEqual(ProgressOutcome.Saved, await queue.Flush(TimeSpan.FromSeconds(20), manga: 2));
        CollectionAssert.AreEqual(new[] { "progress 10:5 refused", "progress 10:5 refused", "progress 20:6" }, server.Log);

        server.Failing.Clear();
        Assert.IsNull(queue.Resend(20));
        Assert.AreEqual(new ReadingPosition(5, false), queue.Resend(10));
        Assert.AreEqual(ProgressOutcome.Saved, await Flush(queue));
        Assert.AreEqual(new ReadingPosition(5, false), server.Position(10));
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task AManualMarkReplacesWhatCameBefore()
    {
        var queue = new ProgressQueue(server.Api);
        server.Failing.Add(10);
        queue.Save(1, 10, new(5, false));
        await Flush(queue);
        // Refused as the position: that one stays.
        await Assert.ThrowsExactlyAsync<ServerException>(() => queue.SetRead([10], true));
        Assert.AreEqual(0, queue.Marks(10));
        server.Failing.Clear();
        await queue.SetRead([10, 11], true);
        Assert.IsNull(queue.Resend(10));
        Assert.AreEqual(1, queue.Marks(10));

        // Decided by the position before the mark: dropped. By what the reader did since: sent.
        queue.Save(1, 10, new(99, true), marks: 0);
        Assert.AreEqual(ProgressOutcome.Saved, await Flush(queue));
        Assert.AreEqual(new ReadingPosition(0, true), server.Position(10));
        queue.Save(1, 10, new(7, true));
        await Flush(queue);
        Assert.AreEqual(new ReadingPosition(7, true), server.Position(10));
    }

    private static Task<ProgressOutcome> Flush(ProgressQueue queue) => queue.Flush(TimeSpan.FromSeconds(20));

    [TestMethod]
    public void OpeningAChapterWritesNothing()
    {
        var session = new ReadingSession(ReadingStart.Resume, new(4, false), 10, marks: 2);
        Assert.AreEqual(4, session.FirstPage);
        Assert.IsNull(session.Shows(new(4, false)));
        Assert.AreEqual(2, session.Marks);
        Assert.AreEqual(new ReadingPosition(5, false), session.Shows(new(5, false)));
        Assert.IsNull(session.Marks);
        Assert.IsNull(session.Shows(new(5, false)));
        Assert.AreEqual(new ReadingPosition(4, false), session.Shows(new(4, false)));

        // The whole chapter was on the screen at once.
        Assert.AreEqual(new ReadingPosition(0, true), new ReadingSession(ReadingStart.Resume, new(0, false), 1, 0).Shows(new(0, true)));
        // Read: from its first page, and it keeps its position until a page is turned.
        session = new(ReadingStart.Resume, new(9, true), 10, 0);
        Assert.AreEqual(0, session.FirstPage);
        Assert.IsNull(session.Shows(new(0, true)));
        // Coming back from the next one does not finish it.
        session = new(ReadingStart.LastPage, new(0, false), 10, 0);
        Assert.AreEqual(9, session.FirstPage);
        Assert.IsNull(session.Shows(new(9, true)));
        // The list of the server may be shorter than the position.
        Assert.AreEqual(9, new ReadingSession(ReadingStart.Resume, new(50, false), 10, 0).FirstPage);
    }

    // The real one

    /// <summary>
    /// Suwayomi itself, in a folder whose name is not in the old encoding of Windows. Needs what prepare.ps1 leaves, and the
    /// program, which is only downloaded by who uses the app.
    /// </summary>
    [STATestMethod(UseSTASynchronizationContext = true)]
    [DoNotParallelize]
    public async Task TheRealServerStartsAndEnds()
    {
        // MSTest never ends a test like this one that stops before its first await.
        await Task.Yield();
        var (java, jar) = RealServer();
        var files = new ServerFiles(Path.Combine(folder, "Traçô 漢字"));
        Directory.CreateDirectory(files.Folder);
        File.Copy(jar, files.Jar);
        var local = new LibraryServer(files, java);
        for (var run = 0; run < 2; run++)
        {
            local.Start();
            await Until(() => local.State is ServerState.Ready or ServerState.Failed);
            Assert.AreEqual(ServerState.Ready, local.State, local.Failure?.ToString());
            Assert.IsFalse(File.Exists(Path.Combine(files.Folder, "arguments")), "the password stays in the disk");
            Assert.IsEmpty((await local.Api!.Library()).Mangas);
            Assert.IsFalse(await new Api(local.Api.Address, "traco", "other").Ping(Cancellation), "without the password");
            if (run == 0)
            {
                // It ends by itself: the app shows it, and may start it again.
                foreach (var process in Process.GetProcessesByName("java").Where(process => process.MainModule?.FileName == java)) process.Kill();
                await Until(() => local.State == ServerState.Failed);
            }
        }
        await local.Stop();
        Assert.IsFalse(local.HasWork);
        Assert.Contains("Javalin has stopped", await File.ReadAllTextAsync(files.Log, Encoding.UTF8, Cancellation));
        local.Start();
        Assert.AreEqual(ServerState.Stopping, local.State);
    }

    /// <summary>What only Suwayomi can tell: that it takes each question of the settings, categories, backups and trackers.</summary>
    [STATestMethod(UseSTASynchronizationContext = true)]
    [DoNotParallelize]
    public async Task TheRealServerTakesTheSettings()
    {
        // MSTest never ends a test like this one that stops before its first await.
        await Task.Yield();
        var (java, jar) = RealServer();
        var files = new ServerFiles(folder);
        File.Copy(jar, files.Jar);
        var pages = Directory.CreateDirectory(Path.Combine(folder, "data", "local", "Aurora", "Capítulo 1"));
        await File.WriteAllBytesAsync(Path.Combine(pages.FullName, "1.png"), Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="), Cancellation);
        var local = new LibraryServer(files, java);
        local.Start();
        await Until(() => local.State is ServerState.Ready or ServerState.Failed);
        Assert.AreEqual(ServerState.Ready, local.State, local.Failure?.ToString());
        // Its files can only be deleted after it ends.
        try { await TakeTheSettings(local.Api!); }
        finally { await local.Stop(); }
    }

    private async Task TakeTheSettings(Api server)
    {
        var settings = new SettingsModel(() => server);
        Assert.IsNull(await settings.Load());
        Assert.StartsWith("v", settings.Version);
        settings.SaveFailed += e => Assert.Fail(e.ToString());
        foreach (var (name, value) in new Dictionary<string, JsonNode>
        {
            ["excludeUnreadChapters"] = false, ["excludeNotStarted"] = false, ["excludeCompleted"] = false, ["globalUpdateInterval"] = 24.0,
            ["updateMangas"] = true, ["autoDownloadNewChapters"] = true, ["downloadAsCbz"] = true,
        }) Assert.IsNull(await settings.Change(name, value));
        Assert.AreEqual(new ServerSettings(false, false, false, 24, true, true, true), settings.Values);
        // Not once a day while the test runs, and never.
        Assert.IsNull(await settings.Change("globalUpdateInterval", 0.0));

        var manga = (await server.Browse("0", SourceList.Popular, "", 1)).Mangas.Single().Id;
        await server.SetInLibrary(manga, true);
        var categories = new CategoriesModel(() => server, manga);
        foreach (var name in (string[])["Lendo", "Relidos", "Pausados"]) await categories.Create(name);
        await categories.Move(categories.Categories[2], -1);
        await categories.Rename(categories.Categories[0], "Ação");
        await categories.Delete(categories.Categories[2]);
        Assert.AreEqual("Ação, Pausados", string.Join(", ", categories.Categories.Select(category => category.Name)));
        categories.Chosen.Add(categories.Categories[1].Id);
        Assert.IsTrue(await categories.SaveChosen());
        CollectionAssert.AreEqual(new[] { categories.Categories[1].Id }, await server.CategoriesOf(manga));

        var backup = new MemoryStream();
        Assert.IsGreaterThan(0, await server.CreateBackup(backup));
        await categories.Delete(categories.Categories[1]);
        Assert.IsEmpty((await server.CheckBackup("a.tachibk", backup.ToArray())).MissingTrackers);
        var restore = new RestoreModel(() => server);
        await restore.Restore("a.tachibk", backup.ToArray());
        Assert.IsNull(await categories.Load());
        Assert.AreEqual("Ação, Pausados", string.Join(", ", categories.Categories.Select(category => category.Name)));
        Assert.HasCount(1, (await server.Library()).Mangas);
        // Another file is refused, or fails when it is read.
        await Assert.ThrowsAsync<ServerException>(() => new RestoreModel(() => server).Restore("b.tachibk", [1, 2, 3]));
        Assert.AreEqual(PreviousRestore.None, await restore.Previous());

        Assert.IsNotEmpty(await server.Trackers());
        Assert.IsEmpty(await server.TrackRecords(manga));
        await server.TrackProgress(manga);
        // With a tracker that does not exist, nothing leaves this computer: only the question itself is checked.
        foreach (var ask in (Func<Task>[])[() => server.LogIn(9999, "http://127.0.0.1/?code=1"), () => server.LogIn(9999, "a", "b"), () => server.LogOut(9999),
            () => server.SearchTracker(9999, "a"), () => server.Link(manga, 9999, "1"), () => server.Unlink(9999), () => server.ChangeRecord(9999, 1, "1", 2.5)])
        {
            var failure = await Assert.ThrowsAsync<ServerException>(ask);
            Assert.AreEqual(ServerError.Message, failure.Error, failure.ToString());
            Assert.DoesNotContain("Validation", failure.Message);
            Assert.DoesNotContain("Syntax", failure.Message);
        }
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    [DoNotParallelize]
    public async Task TheRealServerEndsWhileStarting()
    {
        // MSTest never ends a test like this one that stops before its first await.
        await Task.Yield();
        var (java, jar) = RealServer();
        var files = new ServerFiles(folder);
        File.Copy(jar, files.Jar);
        var local = new LibraryServer(files, java);
        local.Start();
        await Task.Delay(700, Cancellation);
        await local.Stop();
        Assert.IsFalse(local.HasWork);
        Assert.IsEmpty(Process.GetProcessesByName("java").Where(process => process.MainModule?.FileName == java));
    }

    private static (string Java, string Jar) RealServer()
    {
        var build = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "../../../../../.build"));
        var java = Path.Combine(build, "java", "x64", "bin", "java.exe");
        var downloads = Environment.GetEnvironmentVariable("BUILD_TEST_ROOT") is { } root ? Path.Combine(root, "shared", "downloads") : Path.Combine(build, "downloads");
        var jar = Path.Combine(downloads, ServerRelease.Tested.Sha256);
        if (!File.Exists(java) || !File.Exists(jar)) Assert.Inconclusive($"Without {java} or {jar}");
        return (java, jar);
    }

    private async Task Until(Func<bool> isDone)
    {
        for (var end = Environment.TickCount64 + 60_000; !isDone() && Environment.TickCount64 < end;) await Task.Delay(20, Cancellation);
        Assert.IsTrue(isDone());
    }
}
