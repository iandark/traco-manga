using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Traco.Server;

// Settings, categories, backups and trackers.
public sealed partial class Api
{
    /// <summary>Of a large library, in a slow computer.</summary>
    private static readonly TimeSpan BackupLimit = TimeSpan.FromMinutes(10);
    private const long LargestBackup = 512 << 20;

    public async Task<(ServerSettings Settings, string Version)> Settings()
    {
        var data = await Query("""
            {
                settings {
                    excludeUnreadChapters excludeNotStarted excludeCompleted globalUpdateInterval updateMangas autoDownloadNewChapters downloadAsCbz
                }
                aboutServer { version }
            }
            """);
        return (Field(data, "settings", ServerFormat.Default.ServerSettings), Field(data, "aboutServer", ServerFormat.Default.About).Version);
    }

    /// <param name="name">As in ServerSettings, in camel case.</param>
    public Task SetSetting(string name, JsonNode value) => Change("setSettings", """
        mutation($settings: PartialSettingsTypeInput!) { setSettings(input: { settings: $settings }) { clientMutationId } }
        """, new() { ["settings"] = new JsonObject { [name] = value.DeepClone() } });

    // Categories

    public Task CreateCategory(string name) => Change("createCategory", """
        mutation($name: String!) { createCategory(input: { name: $name }) { clientMutationId } }
        """, new() { ["name"] = name });

    public Task RenameCategory(int id, string name) => Change("updateCategory", """
        mutation($id: Int!, $name: String!) { updateCategory(input: { id: $id, patch: { name: $name } }) { clientMutationId } }
        """, new() { ["id"] = id, ["name"] = name });

    public Task DeleteCategory(int id) => Change("deleteCategory", """
        mutation($id: Int!) { deleteCategory(input: { categoryId: $id }) { clientMutationId } }
        """, new() { ["id"] = id });

    /// <param name="position">From 1.</param>
    public Task MoveCategory(int id, int position) => Change("updateCategoryOrder", """
        mutation($id: Int!, $position: Int!) { updateCategoryOrder(input: { id: $id, position: $position }) { clientMutationId } }
        """, new() { ["id"] = id, ["position"] = position });

    public async Task<int[]> CategoriesOf(int manga) =>
        [.. Field(await Query("query($id: Int!) { manga(id: $id) { categories { nodes { id default } } } }", new() { ["id"] = manga }), "manga",
            ServerFormat.Default.MangaCategories).Categories.Items.Where(category => !category.Default).Select(category => category.Id)];

    public Task ChangeCategories(int manga, int[] added, int[] removed) => Change("updateMangaCategories", """
        mutation($id: Int!, $added: [Int!], $removed: [Int!]) {
            updateMangaCategories(input: { id: $id, patch: { addToCategories: $added, removeFromCategories: $removed } }) { clientMutationId }
        }
        """, new() { ["id"] = manga, ["added"] = List(added), ["removed"] = List(removed) });

    private static JsonArray List(int[] numbers) => new([.. numbers.Select(number => (JsonNode)number)]);

    // Backups

    /// <summary>
    /// A server with a password takes files only with the cookies that it gives in the answer to another request with it: its
    /// protection against pages of other sites that would use the password kept by a browser.
    /// </summary>
    private async Task<HttpClient> UploadSession()
    {
        var session = new HttpClient(new SocketsHttpHandler { ConnectTimeout = TimeSpan.FromSeconds(15) }) { Timeout = Timeout.InfiniteTimeSpan };
        try { await Greet(session); }
        catch
        {
            session.Dispose();
            throw;
        }
        return session;
    }

    /// <summary>A question that goes with a file, in the variable $file.</summary>
    private async Task<JsonElement> Upload(HttpClient session, string query, string name, byte[] file)
    {
        // It disposes of its parts.
        var form = new MultipartFormDataContent
        {
            { Part(Encoding.UTF8.GetBytes(new JsonObject { ["query"] = query, ["variables"] = new JsonObject { ["file"] = null } }.ToJsonString())), "\"operations\"" },
            { Part("""{"0":["variables.file"]}"""u8.ToArray()), "\"map\"" },
        };
        var backup = Part(file);
        backup.Headers.ContentType = new("application/octet-stream");
        // The name only tells the server what kind of file it is.
        var safe = string.Concat(name.Select(letter => char.IsAsciiLetterOrDigit(letter) || letter is '.' or '-' ? letter : '_'));
        backup.Headers.ContentDisposition = new("form-data") { Name = "\"0\"", FileName = $"\"{safe}\"" };
        form.Add(backup);
        return await Ask(form, BackupLimit, default, session);

        static ByteArrayContent Part(byte[] content) => new(content);
    }

    public async Task<BackupCheck> CheckBackup(string name, byte[] file)
    {
        using var session = await UploadSession();
        return Field(DataOf(await Upload(session, """
            query($file: Upload!) { validateBackup(input: { backup: $file }) { missingSources { name } missingTrackers { name } } }
            """, name, file)), "validateBackup", ServerFormat.Default.BackupCheck);
    }

    /// <summary>
    /// Starts to restore it. Either there is a number to follow it by or the server refused it, for that reason. Any other
    /// failure leaves unknown whether it started.
    /// </summary>
    public async Task<(string? Id, ServerException? Refusal)> Restore(string name, byte[] file)
    {
        HttpClient session;
        try { session = await UploadSession(); }
        // Without it, the file was not even sent.
        catch (ServerException e) { return (null, e); }
        using var _ = session;
        var answer = await Upload(session, "mutation($file: Upload!) { restoreBackup(input: { backup: $file }) { id } }", name, file);
        // Errors that say what went wrong, and no restore next to them, whose state they would put in doubt.
        var isRefused = answer.TryGetProperty("errors", out var errors) && errors.ValueKind == JsonValueKind.Array && errors.GetArrayLength() > 0
            && errors.EnumerateArray().All(error => !string.IsNullOrWhiteSpace(MessageOf(error)))
            && !(answer.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object
                && data.TryGetProperty("restoreBackup", out var started) && started.ValueKind != JsonValueKind.Null);
        try { return (Field(DataOf(answer), "restoreBackup", ServerFormat.Default.StartedRestore).Id, null); }
        catch (ServerException e) when (isRefused) { return (null, e); }
    }

    /// <summary>Null if the server does not know it. An answer without it says nothing, and is an error.</summary>
    public async Task<RestoreStatus?> RestoreStatus(string id)
    {
        var data = await Query("query($id: String!) { restoreStatus(id: $id) { state totalManga mangaProgress } }", new() { ["id"] = id });
        return data.TryGetProperty("restoreStatus", out var status) && status.ValueKind == JsonValueKind.Null ? null
            : Field(data, "restoreStatus", ServerFormat.Default.RestoreStatus);
    }

    /// <summary>Returns its size.</summary>
    public async Task<long> CreateBackup(Stream to)
    {
        var address = Field(await Query("mutation { createBackup(input: {}) { url } }", limit: BackupLimit), "createBackup", ServerFormat.Default.CreatedBackup).Url;
        using var request = Request(HttpMethod.Get, address);
        return await Send(request, BackupLimit, default, async (content, token) =>
        {
            await using var body = await content.ReadAsStreamAsync(token);
            var buffer = new byte[1 << 16];
            long size = 0;
            while (await body.ReadAsync(buffer, token) is > 0 and var count)
            {
                if ((size += count) > LargestBackup) throw new ServerException(ServerError.InvalidResponse, "> 512 MiB");
                await to.WriteAsync(buffer.AsMemory(0, count), token);
            }
            return size > 0 ? size : throw new ServerException(ServerError.InvalidResponse, "0 B");
        });
    }

    // Trackers

    public async Task<Tracker[]> Trackers() => Field(await Query("""
        { trackers { nodes { id name icon isLoggedIn authUrl scores statuses { name value } } } }
        """), "trackers", ServerFormat.Default.NodesTracker).Items;

    /// <param name="answer">The whole address where the browser was sent back to.</param>
    public Task LogIn(int tracker, string answer) => Change("loginTrackerOAuth", """
        mutation($id: Int!, $url: String!) { loginTrackerOAuth(input: { trackerId: $id, callbackUrl: $url }) { clientMutationId } }
        """, new() { ["id"] = tracker, ["url"] = answer });

    public Task LogIn(int tracker, string user, string password) => Change("loginTrackerCredentials", """
        mutation($id: Int!, $user: String!, $password: String!) {
            loginTrackerCredentials(input: { trackerId: $id, username: $user, password: $password }) { clientMutationId }
        }
        """, new() { ["id"] = tracker, ["user"] = user, ["password"] = password });

    public Task LogOut(int tracker) => Change("logoutTracker", """
        mutation($id: Int!) { logoutTracker(input: { trackerId: $id }) { clientMutationId } }
        """, new() { ["id"] = tracker });

    public async Task<TrackRecord[]> TrackRecords(int manga) => Field(await Query("""
        query($id: Int!) {
            trackRecords(condition: { mangaId: $id }) { nodes { id trackerId title status lastChapterRead totalChapters displayScore remoteUrl } }
        }
        """, new() { ["id"] = manga }), "trackRecords", ServerFormat.Default.NodesTrackRecord).Items;

    public async Task<FoundTrack[]> SearchTracker(int tracker, string text) => Field(await Query("""
        query($id: Int!, $text: String!) {
            searchTracker(input: { trackerId: $id, query: $text }) { trackSearches { remoteId title coverUrl publishingType startDate totalChapters } }
        }
        """, new() { ["id"] = tracker, ["text"] = text }), "searchTracker", ServerFormat.Default.TrackSearch).Found;

    public Task Link(int manga, int tracker, string remote) => Change("bindTrack", """
        mutation($manga: Int!, $tracker: Int!, $remote: LongString!) {
            bindTrack(input: { mangaId: $manga, trackerId: $tracker, remoteId: $remote }) { clientMutationId }
        }
        """, new() { ["manga"] = manga, ["tracker"] = tracker, ["remote"] = remote });

    public Task Unlink(int record) => Change("unbindTrack", """
        mutation($id: Int!) { unbindTrack(input: { recordId: $id }) { clientMutationId } }
        """, new() { ["id"] = record });

    /// <summary>What is null stays as it is.</summary>
    public Task ChangeRecord(int record, int? status = null, string? score = null, double? lastChapter = null) => Change("updateTrack", """
        mutation($id: Int!, $status: Int, $score: String, $chapter: Float) {
            updateTrack(input: { recordId: $id, status: $status, scoreString: $score, lastChapterRead: $chapter }) { clientMutationId }
        }
        """, new() { ["id"] = record, ["status"] = status, ["score"] = score, ["chapter"] = lastChapter });

    /// <summary>Tells the trackers how far the reading of a manga is.</summary>
    public Task TrackProgress(int manga) => Change("trackProgress", """
        mutation($id: Int!) { trackProgress(input: { mangaId: $id }) { clientMutationId } }
        """, new() { ["id"] = manga });
}
