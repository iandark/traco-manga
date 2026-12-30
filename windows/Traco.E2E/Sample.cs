using System.Runtime.InteropServices;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Traco.Server;

[assembly: DoNotParallelize]

namespace Traco.E2E;

/// <summary>
/// The library that each test starts with, in a data folder of its own, made once by Suwayomi itself: Alpha, with chapters
/// of 3, 20 and 5 pages, and Beta. Delta is only in the local source.
/// </summary>
[TestClass]
public static partial class Sample
{
    private static readonly Dictionary<string, int[]> Titles = new() { ["Alpha"] = [3, 20, 5], ["Beta"] = [3], ["Delta"] = [2] };
    private static string template = "";

    /// <summary>What prepare.ps1 leaves.</summary>
    private static string Build { get; } = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "../../../../../.build"));
    public static string Files => Path.Combine(Build, "corpus");
    /// <summary>As package.ps1 leaves it, or the one of TRACO_PROGRAM.</summary>
    public static string Program { get; } = Environment.GetEnvironmentVariable("TRACO_PROGRAM") ?? Path.Combine(Build, "layout", "Traco.exe");

    [AssemblyInitialize]
    public static async Task Create(TestContext context)
    {
        if (!File.Exists(Program)) throw new FileNotFoundException("Run package.ps1, or set TRACO_PROGRAM.", Program);
        template = Directory.CreateTempSubdirectory("traco-e2e-").FullName;
        var files = new ServerFiles(Path.Combine(template, "server"));
        foreach (var (title, chapters) in Titles)
        {
            for (var chapter = 0; chapter < chapters.Length; chapter++)
            {
                var folder = Directory.CreateDirectory(Path.Combine(files.Folder, "data", "local", title, $"Chapter {chapter + 1}")).FullName;
                for (var page = 0; page < chapters[chapter]; page++) await File.WriteAllBytesAsync(Path.Combine(folder, $"{page + 1:000}.png"), Png(page), context.CancellationToken);
            }
        }
        Link(await Jar(), files.Jar);
        var server = new LibraryServer(files, Path.Combine(Path.GetDirectoryName(Program)!, "java", "bin", "java.exe"));
        server.Start();
        try
        {
            for (var end = Environment.TickCount64 + 60_000; server.State is not (ServerState.Ready or ServerState.Failed) && Environment.TickCount64 < end;)
                await Task.Delay(50, context.CancellationToken);
            var api = server.Api ?? throw new InvalidOperationException($"Suwayomi: {server.State}", server.Failure);
            foreach (var manga in (await api.Browse("0", SourceList.Popular, "", 1)).Mangas.Where(manga => manga.Title != "Delta"))
            {
                await api.Manga(manga.Id, isRefreshing: true);
                await api.SetInLibrary(manga.Id, true);
            }
        }
        finally { await server.Stop(); }
    }

    [AssemblyCleanup]
    public static void Delete()
    {
        if (template.Length > 0) Directory.Delete(template, recursive: true);
    }

    /// <summary>A data folder with the library in it.</summary>
    public static string Copy()
    {
        var folder = Directory.CreateTempSubdirectory("traco-e2e-").FullName;
        foreach (var file in Directory.EnumerateFiles(template, "*", SearchOption.AllDirectories))
        {
            var to = Path.Combine(folder, Path.GetRelativePath(template, file));
            Directory.CreateDirectory(Path.GetDirectoryName(to)!);
            if (file.EndsWith(".jar", StringComparison.OrdinalIgnoreCase)) Link(file, to);
            else File.Copy(file, to);
        }
        return folder;
    }

    /// <summary>Suwayomi, downloaded only once and checked at each run by the app itself.</summary>
    private static async Task<string> Jar()
    {
        var downloads = Environment.GetEnvironmentVariable("BUILD_TEST_ROOT") is { Length: > 0 } root ? Path.Combine(root, "shared", "downloads") : Path.Combine(Build, "downloads");
        var release = ServerRelease.Tested;
        var jar = Path.Combine(downloads, release.Sha256);
        if (File.Exists(jar)) return jar;
        Directory.CreateDirectory(downloads);
        var partial = $"{jar}.{Environment.ProcessId}.partial";
        try
        {
            await using (var file = File.Create(partial))
            await using (var body = await Api.Client.GetStreamAsync(release.Address)) await body.CopyToAsync(file);
            await using (var file = File.OpenRead(partial))
            {
                if (!Convert.ToHexStringLower(await System.Security.Cryptography.SHA256.HashDataAsync(file)).Equals(release.Sha256, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException($"wrong checksum: {release.Address}");
            }
            File.Move(partial, jar, overwrite: true);
        }
        finally { File.Delete(partial); }
        return jar;
    }

    /// <summary>It has 183 MB: a second name, where the disk is the same.</summary>
    private static void Link(string file, string to)
    {
        if (!CreateHardLink(to, file, 0)) File.Copy(file, to);
    }

    [LibraryImport("kernel32.dll", EntryPoint = "CreateHardLinkW", StringMarshalling = StringMarshalling.Utf16)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CreateHardLink(string name, string file, nint security);

    private static byte[] Png(int number)
    {
        const int width = 300, height = 450;
        var color = (byte)(number * 40 % 200 + 40);
        var pixels = Enumerable.Repeat(color, width * height).ToArray();
        var encoder = new PngBitmapEncoder { Frames = { BitmapFrame.Create(BitmapSource.Create(width, height, 96, 96, PixelFormats.Gray8, null, pixels, width)) } };
        var file = new MemoryStream();
        encoder.Save(file);
        return file.ToArray();
    }
}
