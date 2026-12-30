using System.Text.Json.Serialization;

namespace Traco.Server;

// What the lists of the server have: chapters, downloads, sources and extensions.

/// <param name="InLibraryAt">In seconds since 1970, as text.</param>
public sealed record MangaReference(int Id, string Title, string? ThumbnailUrl, string? InLibraryAt = null)
{
    public string Cover => CoverAddress.Of(Id, ThumbnailUrl);
    internal long AddedAt => Moment.Number(InLibraryAt);
}

/// <summary>A chapter in the updates or in the history. The times are in seconds since 1970, as text.</summary>
public sealed record ListedChapter(
    int Id, string Name, bool IsRead, bool IsDownloaded, int LastPageRead, string FetchedAt, string LastReadAt, MangaReference Manga)
{
    public const string Fields = "id name isRead isDownloaded lastPageRead fetchedAt lastReadAt manga { id title thumbnailUrl inLibraryAt }";

    public long Fetched => Moment.Number(FetchedAt);
    public long LastRead => Moment.Number(LastReadAt);
    public DateTimeOffset? FetchTime => Moment.Of(FetchedAt, 1000);
    public DateTimeOffset? ReadTime => Moment.Of(LastReadAt, 1000);
}

/// <summary>How the update of the library goes.</summary>
public sealed record UpdateJobs(bool IsRunning, int FinishedJobs, int TotalJobs, int SkippedMangasCount);

public sealed record UpdateStatus(UpdateJobs JobsInfo);

public enum DownloadState { Queued, Downloading, Finished, Error }

public sealed record ChapterName(int Id, string Name);

public sealed record Download(double Progress, DownloadState State, int Tries, ChapterName Chapter, MangaReference Manga);

public sealed record DownloadQueue(string State, Download[] Queue)
{
    public bool IsRunning => State == "STARTED";
}

public sealed record Source(string Id, string Lang, string DisplayName, string? IconUrl, bool IsNsfw, bool SupportsLatest)
{
    /// <summary>The folder of the server where the user may put manga.</summary>
    public bool IsLocal => Id == "0";
}

public sealed record SourceManga(int Id, string Title, string? ThumbnailUrl, bool InLibrary = false)
{
    public string Cover => CoverAddress.Of(Id, ThumbnailUrl);
}

public sealed record MangaPage(bool HasNextPage, SourceManga[] Mangas);

public enum SourceList { Popular, Latest, Search }

/// <summary>What tells whether a manga is adult, and how its chapters are.</summary>
public sealed record MangaFacts(int Chapters, DateTimeOffset? FirstUpload, DateTimeOffset? LastUpload, bool IsAdult);

public sealed record Extension(
    string PkgName, string Name, string Lang, string VersionName, string? IconUrl, bool IsInstalled, bool HasUpdate, bool IsObsolete, bool IsNsfw)
{
    public const string Fields = "pkgName name lang versionName iconUrl isInstalled hasUpdate isObsolete isNsfw";
}

public sealed record FetchedExtensions(Extension[] Extensions);

public enum ExtensionAction { Install, Update, Uninstall }

/// <summary>A repository of extensions.</summary>
public sealed record ExtensionStore(string IndexUrl, string? Name);

// What only the requests need

internal sealed record StartedUpdate(StartedStatus? UpdateStatus);

internal sealed record StartedStatus(StartedJobs? JobsInfo);

internal sealed record StartedJobs(bool? IsRunning);

internal sealed record FetchTime(string FetchedAt);

internal sealed record UploadTime(string UploadDate);

internal sealed record SourceFlags(bool IsNsfw);

internal sealed record MangaSigns(string[] Genre, string? Description, bool Initialized, SourceFlags? Source);
