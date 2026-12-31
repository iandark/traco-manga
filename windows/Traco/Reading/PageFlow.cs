namespace Traco.Reading;

/// <summary>What is known of the proportions of a page: only its image, once it arrived, tells.</summary>
public enum PageShape
{
    /// <summary>Still loading, or failed: it may turn out wide.</summary>
    Unknown,
    Narrow,
    Wide,
}

/// <summary>Which pages share the screen in the paged modes: the rules of linux/src/reader.rs.</summary>
public readonly record struct PageFlow(int Count, bool IsDouble, Func<int, PageShape> Shape)
{
    /// <summary>
    /// Whether the page shares the screen with the next one. The cover, the last page without a partner and wide pages
    /// (already a spread) stand alone, and so does a page next to one whose proportions are not known yet: if that one
    /// turned out wide, the pair would have hidden it.
    /// </summary>
    public bool PairsWithNext(int page) =>
        IsDouble && page > 0 && page + 1 < Count && Shape(page) == PageShape.Narrow && Shape(page + 1) == PageShape.Narrow;

    /// <summary>The page after the screen that shows this one; null past the last one.</summary>
    public int? Next(int page)
    {
        var next = page + (PairsWithNext(page) ? 2 : 1);
        return next < Count ? next : null;
    }

    /// <summary>
    /// Where the screen before this page starts: two pages back only if they form a pair, so that none is skipped. Null
    /// before the first page.
    /// </summary>
    public int? Previous(int page)
    {
        var previous = page - (page >= 2 && PairsWithNext(page - 2) ? 2 : 1);
        return previous >= 0 ? previous : null;
    }
}
