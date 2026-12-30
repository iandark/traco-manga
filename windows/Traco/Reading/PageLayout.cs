using Traco.Decoding;

namespace Traco.Reading;

public readonly record struct Area(double Width, double Height);

public readonly record struct Frame(double X, double Y, double Width, double Height);

/// <summary>Where the pages of the paged modes go: one, or two that touch at the center like an open book.</summary>
public static class PageLayout
{
    /// <summary>Proportion used while the image has not arrived.</summary>
    private const double UnknownRatio = 0.7;

    /// <param name="images">Sizes in pixels, from left to right; null for those that did not arrive.</param>
    /// <param name="scale">Pixels of the screen for each unit of the layout.</param>
    public static (Area Content, Frame[] Pages) Place(Area?[] images, PageFit fit, Area screen, double scale)
    {
        double[] ratios = [.. images.Select(i => i is { } image ? image.Width / Math.Max(1, image.Height) : UnknownRatio)];
        if (fit == PageFit.Page) return (screen, [.. ratios.Select((ratio, index) => Fitted(ratio, index, ratios.Length, screen))]);

        // With the same height, adding up to the width of the screen.
        var sameHeight = screen.Width / ratios.Sum();
        Area[] sizes = [.. images.Zip(ratios, (image, ratio) => (fit, image) switch
        {
            (PageFit.Width, _) => new Area(sameHeight * ratio, sameHeight),
            (PageFit.Original, { } size) => new Area(size.Width / scale, size.Height / scale),
            _ => new Area(screen.Height * ratio, screen.Height),
        })];
        var total = sizes.Sum(size => size.Width);
        var content = new Area(Math.Max(screen.Width, total), Math.Max(screen.Height, sizes.Max(size => size.Height)));
        var x = (content.Width - total) / 2;
        var pages = new Frame[sizes.Length];
        for (var index = 0; index < sizes.Length; index++)
        {
            pages[index] = new(x, (content.Height - sizes[index].Height) / 2, sizes[index].Width, sizes[index].Height);
            x += sizes[index].Width;
        }
        return (content, pages);
    }

    /// <summary>
    /// What a page of unknown proportions has to be reduced to: no larger than it will be shown, so that it takes the least
    /// memory and is as sharp as it can be.
    /// </summary>
    public static Target TargetOf(PageFit fit, Area screen, double scale)
    {
        var (width, height) = ((int)Math.Ceiling(screen.Width * scale), (int)Math.Ceiling(screen.Height * scale));
        return Limited(fit switch
        {
            // A wide page, or one without a pair, may take the whole screen.
            PageFit.Page => new(width, height),
            PageFit.Width => new(width, Target.Page.Height),
            PageFit.Height => new(Target.Page.Width, height),
            _ => Target.Page,
        });
    }

    public static Target TargetOfStrip(double width, double scale) => Limited(new((int)Math.Ceiling(width * scale), Target.Page.Height));

    private static Target Limited(Target target) =>
        new(Math.Clamp(target.Width, 1, Target.Page.Width), Math.Clamp(target.Height, 1, Target.Page.Height));

    /// <summary>Each page has its share of the screen, and is as large as fits in it.</summary>
    private static Frame Fitted(double ratio, int index, int count, Area screen)
    {
        var share = screen.Width / count;
        var height = Math.Min(screen.Height, share / ratio);
        var width = height * ratio;
        var x = count == 1 ? (share - width) / 2 : index == 0 ? share - width : share;
        return new(x, (screen.Height - height) / 2, width, height);
    }
}
