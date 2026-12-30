using System.Globalization;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>What the library shows: all of it, a category, or the manga without one.</summary>
/// <param name="Category">Its number; null for all, 0 for the manga without a category.</param>
public readonly record struct LibraryFilter(int? Category)
{
    public static LibraryFilter All => new(null);
    public static LibraryFilter Uncategorized => new(0);

    public bool Has(LibraryManga manga) => Category switch { null => true, 0 => manga.IsUncategorized, { } id => manga.IsIn(id) };
}

public sealed class LibraryModel(Func<Api?> api) : Loader
{
    private Library content = new([], []);

    public bool IsEmpty => content.Mangas.Length == 0;
    public LibraryFilter Filter { get; private set; }
    public string Search { get; private set; } = "";

    public LibraryManga[] Shown
    {
        get
        {
            var text = Search.Trim();
            return [.. content.Mangas.Where(manga => Filter.Has(manga) && Contains(manga.Title, text))];
        }
    }

    /// <summary>With the name of a category, or none for the two that are not one. Empty if there are no categories.</summary>
    public (LibraryFilter Filter, string? Name, int Count)[] Filters
    {
        get
        {
            if (content.Categories.Length == 0) return [];
            var uncategorized = Count(LibraryFilter.Uncategorized);
            return [(LibraryFilter.All, null, content.Mangas.Length), .. content.Categories.Select(category => (new LibraryFilter(category.Id), (string?)category.Name, Count(new(category.Id)))),
                .. uncategorized > 0 ? [(LibraryFilter.Uncategorized, (string?)null, uncategorized)] : ((LibraryFilter, string?, int)[])[]];
        }
    }

    private int Count(LibraryFilter filter) => content.Mangas.Count(filter.Has);

    /// <summary>Without telling accents and case apart, as in the search of Windows.</summary>
    private static bool Contains(string title, string text) =>
        CultureInfo.CurrentCulture.CompareInfo.IndexOf(title, text, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0;

    public void Choose(LibraryFilter filter)
    {
        Filter = filter;
        Notify();
    }

    public void Find(string text)
    {
        if (text == Search) return;
        Search = text;
        Notify();
    }

    public async Task<Exception?> Load()
    {
        if (api() is not { } server) return null;
        return await Load(server.Library, library =>
        {
            content = library;
            // The category may be gone.
            if (Filter != LibraryFilter.All && Filters.All(other => other.Filter != Filter)) Filter = LibraryFilter.All;
        });
    }
}
