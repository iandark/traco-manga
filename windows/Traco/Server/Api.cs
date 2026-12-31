using System.Globalization;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Win32.SafeHandles;

namespace Traco.Server;

/// <summary>Client of Suwayomi-Server: GraphQL, and the images by HTTP. The rules are those of linux/src/api.rs.</summary>
public sealed partial class Api(string address, string user, string password)
{
    private static readonly TimeSpan UsualLimit = TimeSpan.FromSeconds(90);
    /// <summary>Slower than this, it is a source that is stuck.</summary>
    private static readonly TimeSpan ImageLimit = TimeSpan.FromSeconds(25);
    private static readonly TimeSpan GreetingLimit = TimeSpan.FromSeconds(5);
    private const long LargestImage = 64 << 20;

    /// <summary>With the numbers in them by their value.</summary>
    private static readonly StringComparer Titles = StringComparer.Create(CultureInfo.CurrentCulture, CompareOptions.IgnoreCase | CompareOptions.NumericOrdering);

    /// <summary>Without cookies. In a redirect, .NET leaves the password behind.</summary>
    public static HttpClient Client { get; } = new(new SocketsHttpHandler
    {
        UseCookies = false, MaxConnectionsPerServer = 16, ConnectTimeout = TimeSpan.FromSeconds(15), PooledConnectionIdleTimeout = TimeSpan.FromMinutes(1),
    })
    { Timeout = Timeout.InfiniteTimeSpan };

    private readonly AuthenticationHeaderValue? authorization =
        user.Length == 0 ? null : new("Basic", Convert.ToBase64String(Encoding.UTF8.GetBytes($"{user}:{password}")));

    public string Address { get; } = address.TrimEnd('/');

    // Requests

    private HttpRequestMessage Request(HttpMethod method, string path)
    {
        // The server gives covers without its address; the password goes to no other one.
        var isOther = path.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || path.StartsWith("https://", StringComparison.OrdinalIgnoreCase);
        var request = new HttpRequestMessage(method, isOther ? path : Address + path);
        if (!isOther) request.Headers.Authorization = authorization;
        return request;
    }

    /// <summary>Sends it and uses the response, all within the limit.</summary>
    private static async Task<T> Send<T>(
        HttpRequestMessage request, TimeSpan limit, CancellationToken cancellation, Func<HttpContent, CancellationToken, Task<T>> use, HttpClient? client = null)
    {
        using var time = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        time.CancelAfter(limit);
        try
        {
            using var response = await (client ?? Client).SendAsync(request, HttpCompletionOption.ResponseHeadersRead, time.Token);
            if (response.StatusCode == System.Net.HttpStatusCode.Unauthorized) throw new ServerException(ServerError.Unauthorized);
            if (!response.IsSuccessStatusCode) throw new ServerException(ServerError.InvalidResponse, $"HTTP {(int)response.StatusCode}");
            return await use(response.Content, time.Token);
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested) { throw new ServerException(ServerError.NotAnswering); }
        catch (Exception e) when (e is HttpRequestException or HttpIOException) { throw new ServerException(ServerError.Message, e.Message); }
    }

    /// <summary>
    /// The data of a GraphQL response, or the error that it reports. A response that is not one, or that has no data, is an
    /// error too.
    /// </summary>
    private async Task<JsonElement> Query(
        string query, JsonObject? variables = null, TimeSpan? limit = null, CancellationToken cancellation = default, HttpClient? client = null)
    {
        var body = new JsonObject { ["query"] = query, ["variables"] = variables ?? [] };
        return DataOf(await Ask(new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json"), limit ?? UsualLimit, cancellation, client));
    }

    /// <summary>The whole response, as it came.</summary>
    private async Task<JsonElement> Ask(HttpContent question, TimeSpan limit, CancellationToken cancellation, HttpClient? client = null)
    {
        using var request = Request(HttpMethod.Post, "/api/graphql");
        request.Content = question;
        return await Send(request, limit, cancellation, async (content, token) =>
        {
            try
            {
                using var answer = await JsonDocument.ParseAsync(await content.ReadAsStreamAsync(token), cancellationToken: token);
                if (answer.RootElement.ValueKind == JsonValueKind.Object) return answer.RootElement.Clone();
            }
            catch (JsonException) { }
            throw new ServerException(ServerError.InvalidResponse, "JSON");
        }, client);
    }

    private static JsonElement DataOf(JsonElement answer)
    {
        // Errors first: with them, the data may not have the expected form.
        if (answer.TryGetProperty("errors", out var errors) && errors.ValueKind == JsonValueKind.Array && errors.GetArrayLength() > 0)
            throw ServerException.From(MessageOf(errors[0]) ?? errors[0].ToString());
        return answer.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Object ? data
            : throw new ServerException(ServerError.InvalidResponse, "data");
    }

    private static string? MessageOf(JsonElement error) =>
        error.ValueKind == JsonValueKind.Object && error.TryGetProperty("message", out var text) && text.ValueKind == JsonValueKind.String ? text.GetString() : null;

    /// <summary>
    /// A field of the data, which must be there: GraphQL lets the result of a mutation be null, and that does not confirm the
    /// change.
    /// </summary>
    private static T Field<T>(JsonElement data, string name, JsonTypeInfo<T> type)
    {
        try
        {
            if (data.TryGetProperty(name, out var field) && field.Deserialize(type) is { } value) return value;
        }
        catch (JsonException e) { throw new ServerException(ServerError.InvalidResponse, e.Path is { Length: > 1 } path ? $"{name}{path[1..]}" : name); }
        throw new ServerException(ServerError.InvalidResponse, name);
    }

    private async Task Change(string name, string query, JsonObject variables) => Field(await Query(query, variables), name, ServerFormat.Default.Done);

    /// <summary>A page or a cover, in a file that Windows deletes when it is closed.</summary>
    public async Task<SafeFileHandle> File(string path, CancellationToken cancellation)
    {
        using var request = Request(HttpMethod.Get, path);
        return await Send(request, ImageLimit, cancellation, async (content, token) =>
        {
            var file = System.IO.File.OpenHandle(Path.Combine(Path.GetTempPath(), $"traco-{Guid.NewGuid():N}"), FileMode.CreateNew,
                FileAccess.ReadWrite, FileShare.None, FileOptions.DeleteOnClose);
            try
            {
                await using var body = await content.ReadAsStreamAsync(token);
                var buffer = new byte[1 << 16];
                long size = 0;
                while (await body.ReadAsync(buffer, token) is > 0 and var count)
                {
                    if (size + count > LargestImage) throw new ServerException(ServerError.InvalidResponse, "> 64 MiB");
                    await RandomAccess.WriteAsync(file, buffer.AsMemory(0, count), size, token);
                    size += count;
                }
                return file;
            }
            catch
            {
                file.Dispose();
                throw;
            }
        });
    }

    // Queries

    /// <summary>Whether a Suwayomi server answers, one that says its version, with this user and password.</summary>
    public async Task<bool> Ping(CancellationToken cancellation = default)
    {
        try
        {
            await Greet(cancellation);
            return true;
        }
        catch (ServerException) { return false; }
    }

    /// <summary>As Ping, but tells why not.</summary>
    public Task Greet(CancellationToken cancellation = default) => Greet(null, cancellation);

    private async Task Greet(HttpClient? client, CancellationToken cancellation = default) =>
        Field(await Query("{ aboutServer { version } }", limit: GreetingLimit, cancellation: cancellation, client: client), "aboutServer", ServerFormat.Default.About);

    public async Task<Library> Library()
    {
        var data = await Query("""
            {
                categories { nodes { id name order default } }
                mangas(condition: { inLibrary: true }) {
                    nodes { id title thumbnailUrl unreadCount downloadCount categories { nodes { id } } source { displayName } }
                }
            }
            """);
        return new(Shown(data), [.. Field(data, "mangas", ServerFormat.Default.NodesLibraryManga).Items.OrderBy(manga => manga.Title, Titles)]);
    }

    private static Category[] Shown(JsonElement data) =>
        [.. Field(data, "categories", ServerFormat.Default.NodesCategory).Items.Where(category => !category.Default).OrderBy(category => category.Order)];

    /// <summary>
    /// Details, and the chapters from the oldest to the newest. When refreshing, the server asks the source first.
    /// </summary>
    public async Task<(Manga, Chapter[])> Manga(int id, bool isRefreshing = false)
    {
        if (isRefreshing)
        {
            await Change("fetchMangaAndChapters", """
                mutation($id: Int!) {
                    fetchMangaAndChapters(input: { id: $id, fetchManga: true, fetchChapters: true }) { clientMutationId }
                }
                """, new() { ["id"] = id });
        }
        var data = await Query($$"""
            query($id: Int!) {
                manga(id: $id) {
                    id title author artist description genre status realUrl inLibrary thumbnailUrl source { displayName }
                }
                chapters(condition: { mangaId: $id }, orderBy: SOURCE_ORDER, orderByType: ASC) { nodes { {{Chapter.Fields}} } }
            }
            """, new() { ["id"] = id });
        return (Field(data, "manga", ServerFormat.Default.Manga), Field(data, "chapters", ServerFormat.Default.NodesChapter).Items);
    }

    /// <summary>The server asks the source for the pages, if needed.</summary>
    public async Task<ChapterPages> Pages(int chapter) => Field(await Query("""
        mutation($id: Int!) {
            fetchChapterPages(input: { chapterId: $id }) { pages chapter { lastPageRead isRead } }
        }
        """, new() { ["id"] = chapter }), "fetchChapterPages", ServerFormat.Default.ChapterPages);

    public async Task<Category[]> Categories() => Shown(await Query("{ categories { nodes { id name order default } } }"));

    // Changes

    /// <summary>Done only once the server answers with the chapter as it now is, and that is what was asked.</summary>
    public async Task SetProgress(int chapter, ReadingPosition position)
    {
        var data = await Query("""
            mutation($id: Int!, $page: Int!, $read: Boolean!) {
                updateChapter(input: { id: $id, patch: { lastPageRead: $page, isRead: $read } }) {
                    chapter { id isRead lastPageRead pageCount }
                }
            }
            """, new() { ["id"] = chapter, ["page"] = position.Page, ["read"] = position.IsRead });
        Field(data, "updateChapter", ServerFormat.Default.UpdatedChapter).Chapter.Check(chapter, position);
    }

    /// <summary>
    /// Marks chapters as read or not, from their first page. Done only once the server answers with every one of them in that
    /// state.
    /// </summary>
    public async Task SetRead(IReadOnlyCollection<int> chapters, bool isRead)
    {
        var data = await Query("""
            mutation($ids: [Int!]!, $read: Boolean!) {
                updateChapters(input: { ids: $ids, patch: { isRead: $read, lastPageRead: 0 } }) {
                    chapters { id isRead lastPageRead pageCount }
                }
            }
            """, new() { ["ids"] = new JsonArray([.. chapters.Select(id => (JsonNode)id)]), ["read"] = isRead });
        var saved = Field(data, "updateChapters", ServerFormat.Default.UpdatedChapters).Chapters.ToLookup(chapter => chapter.Id);
        foreach (var id in chapters) (saved[id].FirstOrDefault() ?? throw new ServerException(ServerError.NotSaved, id)).Check(id, new(0, isRead));
    }

    public Task SetInLibrary(int manga, bool isInLibrary) => Change("updateManga", """
        mutation($id: Int!, $v: Boolean!) {
            updateManga(input: { id: $id, patch: { inLibrary: $v } }) { clientMutationId }
        }
        """, new() { ["id"] = manga, ["v"] = isInLibrary });
}
