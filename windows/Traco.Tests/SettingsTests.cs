using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json.Nodes;
using Traco.Browsing;
using Traco.Look;
using Traco.Server;

namespace Traco.Tests;

/// <summary>Settings of the server, categories, backups, trackers and the remote server.</summary>
[TestClass]
public sealed class SettingsTests : IDisposable
{
    private readonly FakeServer server = new();

    public required TestContext TestContext { get; init; }
    private CancellationToken Cancellation => TestContext.CancellationToken;

    public void Dispose() => server.Dispose();

    private const string Values =
        """{"excludeUnreadChapters":true,"excludeNotStarted":false,"excludeCompleted":false,"globalUpdateInterval":13.5,"updateMangas":false,"autoDownloadNewChapters":false,"downloadAsCbz":false}""";
    private const string AllValues = $$$"""{"data":{"settings":{{{Values}}},"aboutServer":{"version":"v2"} } }""";
    private static string Done(string name) => $$$"""{"data":{"{{{name}}}":{} } }""";

    // Settings

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task OnlyTheLastValueThatWaitsIsSent()
    {
        List<string> sent = [];
        TaskCompletionSource arrived = new(), released = new();
        var loads = 0;
        server.Answers = (query, variables) =>
        {
            if (!query.Contains("setSettings"))
            {
                loads++;
                return AllValues;
            }
            lock (sent) sent.Add(variables["settings"]!.ToJsonString());
            if (sent.Count == 1)
            {
                arrived.SetResult();
                released.Task.Wait(TimeSpan.FromSeconds(10));
            }
            return Done("setSettings");
        };
        var settings = new SettingsModel(() => server.Api);
        Assert.IsNull(await settings.Load());
        Assert.AreEqual((2, "v2", true), (settings.Interval, settings.Version, settings.Values!.ExcludeUnreadChapters));
        var first = settings.Change("downloadAsCbz", true);
        await arrived.Task;
        _ = settings.Change("updateMangas", true);
        _ = settings.Change("downloadAsCbz", false);
        _ = settings.Change("downloadAsCbz", true);
        // It could read the values from before.
        Assert.IsNull(await settings.Load());
        Assert.AreEqual((1, true, true), (loads, settings.Values.DownloadAsCbz, settings.Values.UpdateMangas));
        // The app is closing: it waits, but not forever.
        await settings.Flush(TimeSpan.FromMilliseconds(20));
        Assert.HasCount(1, sent);
        released.SetResult();
        await settings.Flush(TimeSpan.FromSeconds(10));
        Assert.HasCount(3, sent);
        Assert.IsNull(await first);
        CollectionAssert.AreEqual(new[] { """{"downloadAsCbz":true}""", """{"updateMangas":true}""", """{"downloadAsCbz":true}""" }, sent);
        Assert.AreEqual(2, loads);
        Assert.IsFalse(settings.Values.DownloadAsCbz, "what the server has");
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ARefusedSettingShowsWhatTheServerHas()
    {
        server.Answers = (query, _) => query.Contains("setSettings") ? """{"errors":[{"message":"no"}]}""" : AllValues;
        var settings = new SettingsModel(() => server.Api);
        // Before it is known, nothing changes.
        Assert.IsNull(await settings.Change("downloadAsCbz", true));
        await settings.Load();
        ServerException? failure = null;
        settings.SaveFailed += e => failure = e;
        Assert.IsNull(await settings.Change("downloadAsCbz", true));
        Assert.AreEqual("no", failure?.Detail);
        Assert.IsFalse(settings.Values!.DownloadAsCbz);
    }

    // Categories

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ChosenCategoriesStayWhileTheListChanges()
    {
        List<string> changes = [];
        var last = 3;
        server.Answers = (query, variables) =>
        {
            if (query.Contains("manga(id")) return """{"data":{"manga":{"categories":{"nodes":[{"id":0,"default":true},{"id":1,"default":false}]} } } }""";
            if (!query.Contains("mutation"))
                return $$$"""{"data":{"categories":{"nodes":[{"id":0,"name":"Default","order":0,"default":true},{{{string.Join(",", Enumerable.Range(1, last).Select(id => $$"""{"id":{{id}},"name":"C{{id}}","order":{{id}},"default":false}"""))}}}]} } }""";
            changes.Add(variables.ToJsonString());
            if (query.Contains("createCategory")) last++;
            return Done(query.Contains("createCategory") ? "createCategory" : query.Contains("updateCategoryOrder") ? "updateCategoryOrder" : "updateMangaCategories");
        };
        var categories = new CategoriesModel(() => server.Api, 7);
        Assert.IsNull(await categories.Load());
        Assert.IsFalse(await categories.SaveChosen());
        categories.Chosen.Remove(1);
        categories.Chosen.Add(2);
        await categories.Create("Nova");
        await categories.Move(categories.Categories[2], -1);
        CollectionAssert.AreEqual(new[] { 2 }, categories.Chosen.ToArray());
        Assert.IsTrue(await categories.SaveChosen());
        Assert.IsFalse(await categories.SaveChosen());
        CollectionAssert.AreEqual(new[] { """{"name":"Nova"}""", """{"id":3,"position":2}""", """{"id":7,"added":[2],"removed":[1]}""" }, changes);
    }

    // Backups

    private static readonly byte[] Backup = [0x1f, 0x8b, 0, 13, 10, 255];

    private RestoreModel Restoring(TimeSpan? stall = null) => new(() => server.Api, TimeSpan.FromMilliseconds(1), stall);
    private static string Status(string state, int total = 0, int progress = 0) => $$$"""{"data":{"restoreStatus":{"state":"{{{state}}}","totalManga":{{{total}}},"mangaProgress":{{{progress}}}} } }""";
    private const string Started = """{"data":{"restoreBackup":{"id":"r1"}}}""";

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ABackupIsRestoredUntilItsEnd()
    {
        Queue<string> answers = new([Started, Status("IDLE"), Status("RESTORING_MANGA", 3, 1), """{"errors":[{"message":"busy"}]}""", Status("SUCCESS", 3, 3)]);
        server.Answers = (_, _) => answers.Dequeue();
        var restore = Restoring();
        List<string?> states = [];
        restore.Advanced += () => states.Add(restore.Status?.State);
        Assert.AreEqual(3, await restore.Restore("a \"b\".tachibk", Backup));
        CollectionAssert.AreEqual(new[] { null, "IDLE", "RESTORING_MANGA" }, states);
        Assert.AreEqual((false, PreviousRestore.None), (restore.IsLost, await restore.Previous()));
    }

    [TestMethod]
    public async Task TheFileArrivesAsItIs()
    {
        server.Answers = (_, _) => """{"data":{"validateBackup":{"missingSources":[{"name":"S"}],"missingTrackers":[]}}}""";
        var check = await server.Api.CheckBackup("ação \"b\".tachibk", Backup);
        Assert.AreEqual(("S", 0), (check.MissingSources[0].Name, check.MissingTrackers.Length));
        Assert.Contains("name=\"operations\"", server.Received);
        Assert.Contains("name=\"0\"; filename=\"a__o__b_.tachibk\"", server.Received);
        Assert.Contains("""{"0":["variables.file"]}""", server.Received);
        Assert.Contains("Authorization: Basic", server.Received);
        // Suwayomi refuses the file without them.
        Assert.Contains("Cookie: greeted=1", server.Received);
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ARefusedRestoreLeavesNothingToAskAbout()
    {
        server.Answers = (_, _) => """{"errors":[{"message":"bad file"}],"data":{"restoreBackup":null}}""";
        var restore = Restoring();
        Assert.AreEqual("bad file", (await Assert.ThrowsAsync<ServerException>(() => restore.Restore("a", Backup))).Detail);
        Assert.AreEqual((false, PreviousRestore.None), (restore.IsLost, await restore.Previous()));
        // Without the password, the file is not even sent.
        server.Response = FakeServer.Http("401 Unauthorized", []);
        restore = Restoring();
        Assert.AreEqual(ServerError.Unauthorized, (await Assert.ThrowsAsync<ServerException>(() => restore.Restore("a", Backup))).Error);
        Assert.AreEqual(PreviousRestore.None, await restore.Previous());
        server.Response = null;
        var ended = Restoring();
        server.Answers = (query, _) => query.Contains("mutation") ? Started : Status("FAILURE");
        Assert.AreEqual(ServerError.RestoreFailed, (await Assert.ThrowsAsync<ServerException>(() => ended.Restore("a", Backup))).Error);
        Assert.AreEqual((false, PreviousRestore.None), (ended.IsLost, await ended.Previous()));
    }

    /// <summary>Errors next to a restore, or without words, or no answer that says anything: it may have started.</summary>
    [STATestMethod(UseSTASynchronizationContext = true)]
    [DataRow("""{"errors":[{"message":"x"}],"data":{"restoreBackup":{"id":"r1"}}}""")]
    [DataRow("""{"errors":[{"message":" "}]}""")]
    [DataRow("""{"data":{}}""")]
    [DataRow("""no""")]
    public async Task AnUnansweredRestoreMayHaveStarted(string answer)
    {
        server.Answers = (_, _) => answer;
        var restore = Restoring();
        await Assert.ThrowsAsync<ServerException>(() => restore.Restore("a", Backup));
        Assert.AreEqual((false, PreviousRestore.Unknown), (restore.IsLost, await restore.Previous()));
        // A new one that is refused does not tell anything about it.
        server.Answers = (_, _) => """{"errors":[{"message":"bad file"}]}""";
        await Assert.ThrowsAsync<ServerException>(() => restore.Restore("a", Backup));
        Assert.AreEqual(PreviousRestore.Unknown, await restore.Previous());
        server.Answers = (query, _) => query.Contains("mutation") ? Started : Status("SUCCESS");
        Assert.AreEqual(0, await restore.Restore("a", Backup));
        Assert.AreEqual(PreviousRestore.None, await restore.Previous());
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ALostRestoreIsAskedAbout()
    {
        server.Answers = (query, _) => query.Contains("mutation") ? Started : Status("RESTORING_MANGA", 9, 1);
        var restore = Restoring(TimeSpan.FromMilliseconds(100));
        Assert.AreEqual(ServerError.RestoreStalled, (await Assert.ThrowsAsync<ServerException>(() => restore.Restore("a", Backup))).Error);
        Assert.AreEqual((true, PreviousRestore.Running), (restore.IsLost, await restore.Previous()));
        server.Answers = (_, _) => """{"errors":[{"message":"x"}]}""";
        Assert.AreEqual("x", (await Assert.ThrowsAsync<ServerException>(restore.Follow)).Detail);
        Assert.AreEqual(PreviousRestore.Unknown, await restore.Previous());
        // An answer that says nothing is not the same as one that does not know it.
        server.Answers = (_, _) => """{"data":{}}""";
        Assert.AreEqual(PreviousRestore.Unknown, await restore.Previous());
        server.Answers = (_, _) => """{"data":{"restoreStatus":null}}""";
        Assert.AreEqual((PreviousRestore.None, false), (await restore.Previous(), restore.IsLost));
    }

    [TestMethod]
    public async Task ABackupIsCreated()
    {
        using var file = new FakeServer { Response = FakeServer.Http("200 OK", Backup) };
        server.Answers = (_, _) => $$$"""{"data":{"createBackup":{"url":"{{{file.Address}}}/b"} } }""";
        var saved = new MemoryStream();
        Assert.AreEqual(Backup.Length, await server.Api.CreateBackup(saved));
        CollectionAssert.AreEqual(Backup, saved.ToArray());
        file.Response = FakeServer.Http("200 OK", []);
        await Assert.ThrowsAsync<ServerException>(() => server.Api.CreateBackup(saved));
    }

    // Trackers

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task OnlyTrackersWithALoginAreShown()
    {
        List<string> changes = [];
        server.Answers = (query, variables) =>
        {
            if (query.Contains("{ trackers"))
                return """{"data":{"trackers":{"nodes":[{"id":1,"name":"A","icon":null,"isLoggedIn":true,"authUrl":null,"scores":["0","1"],"statuses":[{"name":"Reading","value":1}]},{"id":2,"name":"B","icon":null,"isLoggedIn":false,"authUrl":"https://b","scores":[],"statuses":[]},{"id":3,"name":"C","icon":null,"isLoggedIn":true,"authUrl":null,"scores":[],"statuses":[]}]}}}""";
            if (query.Contains("trackRecords"))
                return """{"data":{"trackRecords":{"nodes":[{"id":5,"trackerId":1,"title":"T","status":1,"lastChapterRead":2.5,"totalChapters":0,"displayScore":"0","remoteUrl":"file:///c:/x"}]}}}""";
            changes.Add(variables.ToJsonString());
            return Done("updateTrack");
        };
        var tracking = new TrackingModel(7, () => server.Api);
        Assert.IsNull(await tracking.Load());
        Assert.AreEqual("1:5 3:", string.Join(' ', tracking.Links.Select(link => $"{link.Tracker.Id}:{link.Record?.Id}")));
        Assert.IsNull(tracking.Links[0].Record!.WebPage);
        await tracking.SetChapter(tracking.Links[0].Record!, 3);
        CollectionAssert.AreEqual(new[] { """{"id":5,"status":null,"score":null,"chapter":3}""" }, changes);
    }

    [TestMethod]
    public async Task OnlyTheBrowserOfThisLoginCompletesIt()
    {
        using var login = new TrackerLogin("<p>ação</p>");
        using var other = new TrackerLogin("");
        Assert.AreNotEqual(login.Address, other.Address);
        var page = login.Page("https://tracker/authorize?client=1");
        Assert.AreEqual("tracker", page.Host);
        Assert.Contains(login.Address, Uri.UnescapeDataString(page.Query));
        Assert.Throws<ServerException>(() => login.Page("file:///c:/windows/x.exe?"));
        var wait = login.Wait(Cancellation);
        // A connection that says nothing, as browsers open, does not hold the others.
        using var silent = new TcpClient();
        await silent.ConnectAsync(IPAddress.Loopback, new Uri(login.Address).Port, Cancellation);
        using var browser = new HttpClient();
        foreach (var wrong in (string[])[new Uri(new Uri(login.Address), "/favicon.ico").ToString(), login.Address + "0", new Uri(new Uri(login.Address), "/callback?code=1").ToString()])
            Assert.AreEqual(HttpStatusCode.NotFound, (await browser.GetAsync(wrong, Cancellation)).StatusCode);
        Assert.IsFalse(wait.IsCompleted);
        Assert.AreEqual("<p>ação</p>", await browser.GetStringAsync(login.Address + "?code=a%20b", Cancellation));
        Assert.AreEqual(login.Address + "?code=a%20b", await wait);
        Assert.AreEqual(ServerError.LoginTimedOut, (await Assert.ThrowsAsync<ServerException>(() => other.Wait(Cancellation, TimeSpan.FromMilliseconds(20)))).Error);
        await Assert.ThrowsAsync<OperationCanceledException>(() => other.Wait(new(canceled: true)));
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task TrackersAreToldAfterTheProgress()
    {
        List<string> asked = [];
        server.Answers = (query, variables) =>
        {
            lock (asked) asked.Add(query.Contains("trackProgress") ? $"track {variables["id"]}" : $"page {variables["page"]}");
            return query.Contains("trackProgress") ? Done("trackProgress")
                : $$$"""{"data":{"updateChapter":{"chapter":{"id":1,"isRead":false,"lastPageRead":{{{variables["page"]}}},"pageCount":100} } } }""";
        };
        var progress = new ProgressQueue(server.Api);
        progress.Save(7, 1, new(3, false));
        progress.Track(7);
        // Newer than the question to the trackers, which then waits for it.
        progress.Save(7, 1, new(4, false));
        for (var end = Environment.TickCount64 + 10_000; asked.Count < 3 && Environment.TickCount64 < end;) await Task.Delay(10, Cancellation);
        await progress.Flush(TimeSpan.FromSeconds(5));
        CollectionAssert.AreEqual(new[] { "page 3", "page 4", "track 7" }, asked);
        // One that the server does not have is not told.
        server.Answers = (query, _) => query.Contains("trackProgress") ? throw new InvalidOperationException() : """{"errors":[{"message":"x"}]}""";
        progress.Save(7, 1, new(5, false));
        progress.Track(7);
        Assert.AreEqual(ProgressOutcome.Failed, await progress.Flush(TimeSpan.FromSeconds(10)));
    }

    // Remote server

    [TestMethod]
    [DataRow(" https://Manga.example/ ", "https://manga.example")]
    [DataRow("https://manga.example:8443/suwayomi/", "https://manga.example:8443/suwayomi")]
    [DataRow("http://localhost:4567", "http://localhost:4567")]
    [DataRow("http://127.0.0.1:4567/", "http://127.0.0.1:4567")]
    [DataRow("http://[::1]:4567", "http://[::1]:4567")]
    public void ASafeAddressIsAccepted(string text, string address) => Assert.AreEqual(address, RemoteServer.Check(text, allowsHttp: false));

    [TestMethod]
    [DataRow("http://manga.example", ServerError.AddressInsecure)]
    [DataRow("http://192.168.0.2:4567", ServerError.AddressInsecure)]
    [DataRow("http://localhost.example", ServerError.AddressInsecure)]
    [DataRow("http://127.0.0.1.example", ServerError.AddressInsecure)]
    [DataRow("https://user:secret@manga.example", ServerError.AddressInvalid)]
    [DataRow("http://localhost@manga.example", ServerError.AddressInvalid)]
    [DataRow("https://manga.example/?a=b", ServerError.AddressInvalid)]
    [DataRow("manga.example", ServerError.AddressInvalid)]
    [DataRow("ftp://manga.example", ServerError.AddressInvalid)]
    [DataRow("file:///c:/x", ServerError.AddressInvalid)]
    [DataRow("", ServerError.AddressInvalid)]
    public void AnotherAddressIsRefused(string text, ServerError error)
    {
        var failure = Assert.Throws<ServerException>(() => RemoteServer.Check(text, allowsHttp: false));
        Assert.AreEqual(error, failure.Error);
        Assert.DoesNotContain("secret", failure.Message);
        if (error == ServerError.AddressInsecure) RemoteServer.Check(text, allowsHttp: true);
    }

    [STATestMethod(UseSTASynchronizationContext = true)]
    public async Task ARemoteServerStartsNothingHere()
    {
        server.Answers = (_, _) => Done("x");
        var folder = Path.Combine(Path.GetTempPath(), $"traco-tests-{Guid.NewGuid():N}");
        var asked = 0;
        var library = new LibraryServer(new(folder), "none.exe", new(server.Address, () => { asked++; return new("me", "secret"); }));
        Assert.AreEqual((0, server.Address, false), (asked, library.Name, library.HasWork));
        library.Start();
        await Until(() => library.State is ServerState.Ready or ServerState.Failed);
        Assert.AreEqual((ServerState.Ready, true), (library.State, library.HasWork));
        Assert.Contains("Basic " + Convert.ToBase64String("me:secret"u8), server.Received);
        await library.Stop();
        Assert.IsFalse(library.HasWork);
        Assert.IsFalse(Directory.Exists(folder));

        server.Response = FakeServer.Http("401 Unauthorized", []);
        var refused = new LibraryServer(new(folder), "none.exe", new(server.Address, () => new("me", "other")));
        refused.Start();
        await Until(() => refused.State is ServerState.Ready or ServerState.Failed);
        Assert.AreEqual(ServerError.Unauthorized, (refused.Failure as ServerException)?.Error);
        // The preferences may have been changed by hand.
        var insecure = new LibraryServer(new(folder), "none.exe", new("http://manga.example", () => new("me", "secret")));
        insecure.Start();
        await Until(() => insecure.State is ServerState.Ready or ServerState.Failed);
        Assert.AreEqual(ServerError.AddressInsecure, (insecure.Failure as ServerException)?.Error);
    }

    private async Task Until(Func<bool> isDone)
    {
        for (var end = Environment.TickCount64 + 10_000; !isDone() && Environment.TickCount64 < end;) await Task.Delay(10, Cancellation);
    }

    // The rest

    [TestMethod]
    public void TheChangelogIsReadByVersion()
    {
        const string text = "# Changelog\r\n\r\n## [Unreleased]\r\n\r\n### Added\r\n\r\n- One\r\n\r\n## [1.0.0] - 2026-12-29\r\n\r\nFirst\r\n";
        CollectionAssert.AreEqual(new[] { "### Added", "- One" }, Changelog.Section(text, "Unreleased"));
        CollectionAssert.AreEqual(new[] { "First" }, Changelog.Section(text, "1.0.0"));
        Assert.IsEmpty(Changelog.Section(text, "2.0.0"));
    }

    [TestMethod]
    public void TheClampGrowsUntilItsMaximum()
    {
        Assert.AreEqual((300, 400, 600), (Clamp.Width(300, 600), Clamp.Width(400, 600), Clamp.Width(1000, 600)));
        Assert.IsTrue(Clamp.Width(500, 600) is > 400 and < 500);
    }

    [TestMethod]
    public void AMarkCountsMoreThanWhatTheSourceSaid()
    {
        var marks = new LibraryMarks();
        SourceManga known = new(1, "A", null, true), other = new(2, "B", null, false);
        Assert.AreEqual((true, false), (marks.Has(known), marks.Has(other)));
        marks.Set(1, false);
        marks.Set(2, true);
        Assert.AreEqual((false, true), (marks.Has(known), marks.Has(other)));
    }
}
