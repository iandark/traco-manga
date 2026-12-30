using System.Text.Json;
using System.Text.Json.Serialization;

namespace Traco.Server;

public sealed record Nodes<T>([property: JsonPropertyName("nodes")] T[] Items);

/// <summary>The result of a mutation that only has to be there.</summary>
public sealed record Done;

public sealed record About(string Version);

public sealed record SourceName(string DisplayName);

public sealed record Reference(int Id);

/// <param name="Default">The one of the server for manga without a category. Not shown.</param>
public sealed record Category(int Id, string Name, int Order, bool Default);

public sealed record Library(Category[] Categories, LibraryManga[] Mangas);

public sealed record LibraryManga(
    int Id, string Title, string? ThumbnailUrl, int UnreadCount, int DownloadCount, Nodes<Reference> Categories, SourceName? Source)
{
    public string Cover => CoverAddress.Of(Id, ThumbnailUrl);
    public bool IsIn(int category) => Categories.Items.Any(other => other.Id == category);
    /// <summary>Only in the default category of the server.</summary>
    public bool IsUncategorized => Categories.Items.All(category => category.Id == 0);
}

public sealed record Manga(
    int Id, string Title, string? Author, string? Artist, string? Description, string[] Genre, string Status, string? RealUrl,
    bool InLibrary, string? ThumbnailUrl, SourceName? Source)
{
    public string Cover => CoverAddress.Of(Id, ThumbnailUrl);
    /// <summary>Only the web: the address comes from the source.</summary>
    public Uri? WebPage => Uri.TryCreate(RealUrl, UriKind.Absolute, out var address) && address.Scheme is "http" or "https" ? address : null;
    public IEnumerable<string> Genres => Genre.Where(genre => !string.IsNullOrWhiteSpace(genre));
}

/// <summary>Where the reading of a chapter is.</summary>
/// <param name="Page">From 0.</param>
public sealed record ReadingPosition([property: JsonPropertyName("lastPageRead")] int Page, bool IsRead);

/// <param name="UploadDate">In milliseconds since 1970, as text; 0 if unknown.</param>
public sealed record Chapter(
    int Id, string Name, int SourceOrder, string UploadDate, string? Scanlator, bool IsRead, bool IsBookmarked, bool IsDownloaded, int LastPageRead)
{
    public const string Fields = "id name sourceOrder uploadDate scanlator isRead isBookmarked isDownloaded lastPageRead";

    public DateTimeOffset? Uploaded => Moment.Of(UploadDate, 1);
    public ReadingPosition Position => new(LastPageRead, IsRead);
    public Chapter At(ReadingPosition position) => this with { LastPageRead = position.Page, IsRead = position.IsRead };
}

/// <summary>The addresses of the pages, and where the chapter is now, if the server says.</summary>
public sealed record ChapterPages(string[] Pages, ReadingPosition? Chapter);

/// <summary>A chapter as the server answers after changing it.</summary>
public sealed record SavedChapter(int Id, bool IsRead, int LastPageRead, int PageCount)
{
    /// <summary>
    /// Suwayomi keeps the page within the chapter, as max(0, min(page, pageCount)); a server that keeps the page as sent is
    /// just as right.
    /// </summary>
    public void Check(int chapter, ReadingPosition asked)
    {
        var kept = Math.Max(0, Math.Min(asked.Page, PageCount));
        if (Id != chapter || IsRead != asked.IsRead || LastPageRead != asked.Page && LastPageRead != kept) throw new ServerException(ServerError.NotSaved, chapter);
    }
}

public sealed record UpdatedChapter(SavedChapter Chapter);

public sealed record UpdatedChapters(SavedChapter[] Chapters);

/// <summary>The times of the server, which are text; some come from the sources, and may be anything.</summary>
internal static class Moment
{
    /// <summary>Null if it is not known.</summary>
    /// <param name="unit">In milliseconds.</param>
    public static DateTimeOffset? Of(string? text, int unit) =>
        Number(text) is > 0 and var time && time <= DateTimeOffset.MaxValue.ToUnixTimeMilliseconds() / unit ? DateTimeOffset.FromUnixTimeMilliseconds(time * unit) : null;

    public static long Number(string? text) => long.TryParse(text, out var number) ? number : 0;
}

internal static class CoverAddress
{
    public static string Of(int manga, string? thumbnail) => thumbnail ?? $"/api/v1/manga/{manga}/thumbnail";
}

/// <summary>A field that is missing, or null where it cannot be, is an error: never an empty success.</summary>
[JsonSourceGenerationOptions(JsonSerializerDefaults.Web, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true, UseStringEnumConverter = true)]
[JsonSerializable(typeof(About))]
[JsonSerializable(typeof(Done))]
[JsonSerializable(typeof(Nodes<Category>))]
[JsonSerializable(typeof(Nodes<LibraryManga>))]
[JsonSerializable(typeof(Nodes<Chapter>))]
[JsonSerializable(typeof(Manga))]
[JsonSerializable(typeof(ChapterPages))]
[JsonSerializable(typeof(UpdatedChapter))]
[JsonSerializable(typeof(UpdatedChapters))]
[JsonSerializable(typeof(Nodes<ListedChapter>))]
[JsonSerializable(typeof(Nodes<FetchTime>))]
[JsonSerializable(typeof(StartedUpdate))]
[JsonSerializable(typeof(UpdateStatus))]
[JsonSerializable(typeof(DownloadQueue))]
[JsonSerializable(typeof(Nodes<Source>))]
[JsonSerializable(typeof(MangaPage))]
[JsonSerializable(typeof(MangaSigns))]
[JsonSerializable(typeof(Nodes<UploadTime>))]
[JsonSerializable(typeof(Nodes<Extension>))]
[JsonSerializable(typeof(FetchedExtensions))]
[JsonSerializable(typeof(Nodes<ExtensionStore>))]
[JsonSerializable(typeof(ServerSettings))]
[JsonSerializable(typeof(MangaCategories))]
[JsonSerializable(typeof(BackupCheck))]
[JsonSerializable(typeof(StartedRestore))]
[JsonSerializable(typeof(RestoreStatus))]
[JsonSerializable(typeof(CreatedBackup))]
[JsonSerializable(typeof(Nodes<Tracker>))]
[JsonSerializable(typeof(Nodes<TrackRecord>))]
[JsonSerializable(typeof(TrackSearch))]
internal sealed partial class ServerFormat : JsonSerializerContext;
