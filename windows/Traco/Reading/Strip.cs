namespace Traco.Reading;

/// <summary>A place in the strip that does not depend on heights or width: a part of a page.</summary>
public readonly record struct StripPosition(int Page, double Part);

/// <summary>Where the pages of the webtoon mode go: a column, whose heights are known as the images arrive.</summary>
public sealed class Strip
{
    /// <summary>Height over width of each page: 2:3 pages until the image tells.</summary>
    private readonly double[] ratios;
    /// <summary>Top of each page, and the end of the strip.</summary>
    private readonly double[] tops;

    public Strip(int count)
    {
        ratios = new double[count];
        Array.Fill(ratios, 1.5);
        tops = new double[count + 1];
        Place();
    }

    public double Width { get; private set; } = 1;
    public double Height => tops[^1];
    public double Top(int page) => tops[page];

    public void SetWidth(double width)
    {
        width = Math.Max(1, width);
        if (width == Width) return;
        Width = width;
        Place();
    }

    /// <summary>Whether the page changed height.</summary>
    public bool SetRatio(int page, double ratio)
    {
        if (ratios[page] == ratio) return false;
        ratios[page] = ratio;
        Place();
        return true;
    }

    /// <summary>The page at this height; the first or the last one, beyond the ends.</summary>
    public int PageAt(double y)
    {
        var index = Array.BinarySearch(tops, 0, ratios.Length, y);
        return Math.Max(0, index >= 0 ? index : ~index - 1);
    }

    public StripPosition PositionAt(double y)
    {
        var page = PageAt(y);
        return new(page, (y - tops[page]) / Math.Max(1, tops[page + 1] - tops[page]));
    }

    public double TopOf(StripPosition position) =>
        tops[position.Page] + position.Part * (tops[position.Page + 1] - tops[position.Page]);

    /// <summary>
    /// The page being read with the screen at this height: the last one that starts in its first third. At the end of the
    /// strip, the last page.
    /// </summary>
    public int CurrentAt(double y, double screen) => y + screen >= Height - 2 ? ratios.Length - 1 : PageAt(y + screen * 0.3);

    private void Place()
    {
        for (var page = 0; page < ratios.Length; page++) tops[page + 1] = tops[page] + ratios[page] * Width;
    }
}
