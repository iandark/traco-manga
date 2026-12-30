using System.Diagnostics;
using Microsoft.UI.Xaml.Media;
using Traco.Reading;

namespace Traco;

/// <summary>
/// What measure.ps1 reads: with TRACO_MEASURE set to a file, the moments since the start of the process go to it.
/// </summary>
internal static class Timing
{
    private static readonly string? Output = Environment.GetEnvironmentVariable("TRACO_MEASURE");
    private static readonly bool IsScrollMeasured = Environment.GetEnvironmentVariable("TRACO_MEASURE_SCROLL") is not null;

    public static void Log(string what)
    {
        if (Output is null) return;
        using var process = Process.GetCurrentProcess();
        File.AppendAllText(Output, $"{(DateTime.Now - process.StartTime).TotalMilliseconds:0} {what}\n");
    }

    /// <summary>Scrolls the whole book as a webtoon and counts the frames that came late.</summary>
    public static async void MeasureScroll(ReaderView reader)
    {
        if (Output is null || !IsScrollMeasured) return;
        await Task.Delay(1500);
        reader.ShowWebtoon();
        await Task.Delay(1500);
        var times = new List<double>();
        var watch = Stopwatch.StartNew();
        var height = 0.0;
        var end = new TaskCompletionSource();
        void Frame(object? sender, object e)
        {
            var now = watch.Elapsed.TotalSeconds;
            // 4000 points per second, as in the measurements of the macOS app.
            if (times.Count > 0) height += 4000 * (now - times[^1]);
            times.Add(now);
            if (height > reader.JumpTo(height) || now > 20) end.TrySetResult();
        }
        CompositionTarget.Rendering += Frame;
        await end.Task;
        CompositionTarget.Rendering -= Frame;
        double[] frames = [.. times.Zip(times.Skip(1), (a, b) => (b - a) * 1000).Order()];
        var usual = frames[frames.Length / 2];
        Log($"scroll frames={frames.Length} usual={usual:0.0}ms late={frames.Count(f => f > usual * 1.5)} worst={frames[^1]:0.0}ms");
    }
}
