using System.Text.Json;
using System.Text.Json.Serialization;

namespace Traco;

public enum ReadingMode { Single, Double, Webtoon }

public enum ReadingDirection { LeftToRight, RightToLeft }

/// <summary>How the page fills the screen in the paged modes.</summary>
public enum PageFit
{
    Page,
    Width,
    Height,
    /// <summary>One pixel of the image for each pixel of the screen.</summary>
    Original,
}

public enum Scheme { System, Light, Dark }

public enum ThemeName { System, Catppuccin, Gruvbox, Nord, TokyoNight, Dracula }

/// <summary>How a manga of the server is read.</summary>
public sealed record MangaStyle(ReadingMode Mode, ReadingDirection Direction)
{
    private static readonly string[] Vertical = ["manhwa", "manhua", "webtoon", "long strip", "full color"];

    /// <summary>Until another one is chosen.</summary>
    public static MangaStyle Of(IEnumerable<string> genres) =>
        genres.Any(genre => Vertical.Any(kind => genre.Contains(kind, StringComparison.OrdinalIgnoreCase)))
            ? new(ReadingMode.Webtoon, ReadingDirection.LeftToRight) : new(ReadingMode.Single, ReadingDirection.RightToLeft);
}

public sealed record WindowPlace(int X, int Y, int Width, int Height, bool IsMaximized);

/// <summary>What the app remembers, with the initial values of linux/src/config.rs.</summary>
public sealed class Preferences
{
    public const double MinWebtoonWidth = 360, MaxWebtoonWidth = 2400;
    private const int MaxRecent = 10;

    public ReadingMode Mode { get; set; }
    public ReadingDirection Direction { get; set; }
    public PageFit Fit { get; set; }
    public double WebtoonWidth { get; set => field = Math.Clamp(value, MinWebtoonWidth, MaxWebtoonWidth); } = 760;
    /// <summary>Dark until another one is chosen, as in Linux.</summary>
    public Scheme Scheme { get; set; } = Scheme.Dark;
    public ThemeName Theme { get; set; }
    public WindowPlace? Window { get; set; }

    /// <summary>The last page seen of each file or folder, by its path.</summary>
    [JsonObjectCreationHandling(JsonObjectCreationHandling.Populate)]
    public Dictionary<string, int> Pages { get; } = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>Chosen for a manga, by its server and number.</summary>
    [JsonObjectCreationHandling(JsonObjectCreationHandling.Populate)]
    public Dictionary<string, MangaStyle> Styles { get; } = [];

    /// <summary>Of the sources and extensions that are shown; null for those of the user.</summary>
    public List<string>? Languages { get; set; }
    public bool ShowsAdult { get; set; }

    /// <summary>The address of a remote server. Its login is not here: see ServerLogin.</summary>
    public string? Server { get; set; }

    /// <summary>What was read until then is not in the history: in seconds since 1970.</summary>
    public long HistoryCleared { get; set; }
    /// <summary>As the one before, for a manga, by its server and number.</summary>
    [JsonObjectCreationHandling(JsonObjectCreationHandling.Populate)]
    public Dictionary<string, long> HistoryHidden { get; } = [];

    /// <summary>Files and folders opened last, the newest first.</summary>
    [JsonObjectCreationHandling(JsonObjectCreationHandling.Populate)]
    public List<string> Recent { get; } = [];

    public void AddRecent(string path)
    {
        Recent.RemoveAll(other => other.Equals(path, StringComparison.OrdinalIgnoreCase));
        Recent.Insert(0, path);
        if (Recent.Count > MaxRecent) Recent.RemoveRange(MaxRecent, Recent.Count - MaxRecent);
    }
}

[JsonSourceGenerationOptions(WriteIndented = true, UseStringEnumConverter = true, PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase)]
[JsonSerializable(typeof(Preferences))]
internal sealed partial class PreferencesFormat : JsonSerializerContext;
