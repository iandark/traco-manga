using System.Text.Json.Serialization;

namespace Traco.Server;

/// <summary>What is changed in the server, by the names that it gives to them.</summary>
/// <param name="GlobalUpdateInterval">Hours between automatic updates; 0 turns them off.</param>
public sealed record ServerSettings(
    bool ExcludeUnreadChapters, bool ExcludeNotStarted, bool ExcludeCompleted, double GlobalUpdateInterval, bool UpdateMangas,
    bool AutoDownloadNewChapters, bool DownloadAsCbz);

public sealed record CategoryReference(int Id, bool Default);

public sealed record MangaCategories(Nodes<CategoryReference> Categories);

public sealed record Named(string Name);

/// <summary>What a backup needs and is not there.</summary>
public sealed record BackupCheck(Named[] MissingSources, Named[] MissingTrackers);

public sealed record StartedRestore(string Id);

/// <param name="State">IDLE, SUCCESS, FAILURE or RESTORING_ and what.</param>
/// <param name="TotalManga">Only those that did not exist yet.</param>
public sealed record RestoreStatus(string State, int TotalManga, int MangaProgress)
{
    public bool HasEnded => State is "SUCCESS" or "FAILURE";
}

public sealed record CreatedBackup(string Url);

public sealed record TrackerStatus(string Name, int Value);

/// <param name="AuthUrl">Null for those with a user and a password.</param>
public sealed record Tracker(int Id, string Name, string? Icon, bool IsLoggedIn, string? AuthUrl, string[] Scores, TrackerStatus[] Statuses);

/// <summary>A manga in a tracker.</summary>
/// <param name="TotalChapters">0 if it is not known.</param>
public sealed record TrackRecord(int Id, int TrackerId, string Title, int Status, double LastChapterRead, int TotalChapters, string DisplayScore, string? RemoteUrl)
{
    /// <summary>Only the web: the address comes from the tracker.</summary>
    public Uri? WebPage => Uri.TryCreate(RemoteUrl, UriKind.Absolute, out var address) && address.Scheme is "http" or "https" ? address : null;
}

public sealed record FoundTrack(string RemoteId, string Title, string? CoverUrl, string? PublishingType, string? StartDate, int TotalChapters);

public sealed record TrackSearch([property: JsonPropertyName("trackSearches")] FoundTrack[] Found);
