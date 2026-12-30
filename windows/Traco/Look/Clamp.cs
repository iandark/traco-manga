namespace Traco.Look;

/// <summary>How wide what is at the center of a screen gets: as AdwClamp, it grows slower and slower until its maximum.</summary>
internal static class Clamp
{
    private const double Threshold = 400;

    public static double Width(double available, double maximum)
    {
        var start = Math.Min(Threshold, maximum);
        if (available <= start) return available;
        var progress = Math.Min((available - start) / (3 * (maximum - start)), 1);
        return start + (maximum - start) * (1 - Math.Pow(1 - progress, 3));
    }
}
