using System.Diagnostics;

namespace Traco;

/// <summary>
/// What measure.ps1 reads: with TRACO_MEASURE set to a file, the moments since the start of the process go to it.
/// </summary>
internal static class Timing
{
    private static readonly string? Output = Environment.GetEnvironmentVariable("TRACO_MEASURE");
    private static readonly DateTime Start = Process.GetCurrentProcess().StartTime;

    public static bool IsOn => Output is not null;

    public static void Log(string what)
    {
        if (Output is not null) File.AppendAllText(Output, $"{(DateTime.Now - Start).TotalMilliseconds:0} {what}\n");
    }
}
