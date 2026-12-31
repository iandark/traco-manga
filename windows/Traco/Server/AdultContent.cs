namespace Traco.Server;

/// <summary>
/// Whether a manga is for adults, as in linux/src/api.rs. Only a whole source says so, and those also have other manga: the signs
/// are the genres and the description.
/// </summary>
internal static class AdultContent
{
    /// <summary>Without "Ecchi", which is not explicit.</summary>
    private static readonly HashSet<string> Genres = new(StringComparer.OrdinalIgnoreCase)
    {
        "adult", "adulto", "adultos", "hentai", "smut", "mature", "maduro", "erotica", "erótico", "erotico", "+18", "18+", "porn", "pornô",
        "porno", "nsfw", "explicit", "explícito",
    };

    /// <summary>In the table of tags that some sources put in the description, the first three are the groups of the sexual ones.</summary>
    private static readonly string[] Signs = ["| female |", "| male |", "| mixed |", "censorship", "uncensored", "hentai"];

    public static bool Has(IEnumerable<string> genres, string description, bool isSourceForAdults) =>
        genres.Any(genre => Genres.Contains(genre.Trim()) || isSourceForAdults && genre.Trim().Equals("doujinshi", StringComparison.OrdinalIgnoreCase))
        || Signs.Any(sign => description.Contains(sign, StringComparison.OrdinalIgnoreCase));
}
