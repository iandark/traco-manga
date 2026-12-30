namespace Traco;

/// <summary>What changed in each version: CHANGELOG.md, which goes inside the app.</summary>
public static class Changelog
{
    /// <summary>The lines about a version, without its title. None if there is nothing about it.</summary>
    public static string[] Section(string changelog, string version)
    {
        var lines = changelog.Split('\n', StringSplitOptions.TrimEntries);
        var start = Array.FindIndex(lines, line => line.StartsWith($"## [{version}]", StringComparison.Ordinal));
        return start < 0 ? [] : [.. lines.Skip(start + 1).TakeWhile(line => !line.StartsWith("## [", StringComparison.Ordinal)).Where(line => line.Length > 0)];
    }

    public static string Read()
    {
        using var stream = typeof(Changelog).Assembly.GetManifestResourceStream("CHANGELOG.md")!;
        return new StreamReader(stream).ReadToEnd();
    }
}
