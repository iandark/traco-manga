using System.Text.Json;
using System.Text.Json.Nodes;

namespace Traco.Server;

// Sources and extensions.
public sealed partial class Api
{
    /// <summary>All that is asked of a source for the facts of one manga.</summary>
    private static readonly TimeSpan FactsLimit = TimeSpan.FromSeconds(20);

    /// <summary>The one of the computer first.</summary>
    public async Task<Source[]> Sources() =>
        [.. Field(await Query("{ sources { nodes { id lang displayName iconUrl isNsfw supportsLatest } } }"), "sources", ServerFormat.Default.NodesSource)
            .Items.OrderBy(source => !source.IsLocal).ThenBy(source => source.DisplayName, Titles)];

    /// <param name="page">From 1.</param>
    public async Task<MangaPage> Browse(string source, SourceList list, string search, int page) => Field(await Query("""
        mutation($source: LongString!, $type: FetchSourceMangaType!, $page: Int!, $query: String) {
            fetchSourceManga(input: { source: $source, type: $type, page: $page, query: $query }) {
                hasNextPage mangas { id title thumbnailUrl inLibrary }
            }
        }
        """, new()
    {
        ["source"] = source, ["type"] = list.ToString().ToUpperInvariant(), ["page"] = page, ["query"] = list == SourceList.Search ? search : null,
    }), "fetchSourceManga", ServerFormat.Default.MangaPage);

    /// <summary>The source is only asked for what the server does not have.</summary>
    public async Task<MangaFacts> Facts(int manga)
    {
        using var time = new CancellationTokenSource(FactsLimit);
        try
        {
            var (signs, uploads) = await Ask();
            // Some sources without genres send an empty one.
            var needsManga = !signs.Initialized && signs.Genre.All(string.IsNullOrWhiteSpace);
            if (needsManga || uploads.Length == 0)
            {
                Field(await Query("""
                    mutation($id: Int!, $m: Boolean!, $c: Boolean!) {
                        fetchMangaAndChapters(input: { id: $id, fetchManga: $m, fetchChapters: $c }) { clientMutationId }
                    }
                    """, new() { ["id"] = manga, ["m"] = needsManga, ["c"] = uploads.Length == 0 }, cancellation: time.Token),
                    "fetchMangaAndChapters", ServerFormat.Default.Done);
                (signs, uploads) = await Ask();
            }
            // Without any, the least and the greatest of them are null.
            DateTimeOffset?[] dates = [.. uploads.Select(upload => Moment.Of(upload.UploadDate, 1))];
            return new(uploads.Length, dates.Min(), dates.Max(),
                AdultContent.Has(signs.Genre, signs.Description ?? "", signs.Source?.IsNsfw == true));
        }
        catch (OperationCanceledException) { throw new ServerException(ServerError.NotAnswering); }

        async Task<(MangaSigns, UploadTime[])> Ask()
        {
            var data = await Query("""
                query($id: Int!) {
                    manga(id: $id) { genre description initialized source { isNsfw } }
                    chapters(condition: { mangaId: $id }) { nodes { uploadDate } }
                }
                """, new() { ["id"] = manga }, cancellation: time.Token);
            return (Field(data, "manga", ServerFormat.Default.MangaSigns), Field(data, "chapters", ServerFormat.Default.NodesUploadTime).Items);
        }
    }

    /// <param name="isRefreshing">Reads the repositories again.</param>
    public async Task<Extension[]> Extensions(bool isRefreshing)
    {
        var found = isRefreshing
            ? Field(await Query($$"""mutation { fetchExtensions(input: {}) { extensions { {{Extension.Fields}} } } }"""), "fetchExtensions", ServerFormat.Default.FetchedExtensions).Extensions
            : Field(await Query($$"""{ extensions { nodes { {{Extension.Fields}} } } }"""), "extensions", ServerFormat.Default.NodesExtension).Items;
        return [.. found.OrderBy(extension => extension.Name, Titles)];
    }

    public Task Change(string extension, ExtensionAction action) => Change("updateExtension", """
        mutation($id: String!, $patch: UpdateExtensionPatchInput!) {
            updateExtension(input: { id: $id, patch: $patch }) { clientMutationId }
        }
        """, new() { ["id"] = extension, ["patch"] = new JsonObject { [action.ToString().ToLowerInvariant()] = true } });

    public async Task<ExtensionStore[]> Stores() =>
        Field(await Query("{ extensionStores { nodes { indexUrl name } } }"), "extensionStores", ServerFormat.Default.NodesExtensionStore).Items;

    public Task AddStore(string address) => ChangeStore("addExtensionStore", address);
    public Task RemoveStore(string address) => ChangeStore("removeExtensionStore", address);

    private Task ChangeStore(string name, string address) => Change(name,
        $$"""mutation($url: String!) { {{name}}(input: { indexUrl: $url }) { clientMutationId } }""", new() { ["url"] = address });
}
