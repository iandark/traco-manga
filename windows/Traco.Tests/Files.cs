using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using Traco.Decoding;

[assembly: Parallelize(Scope = ExecutionScope.MethodLevel)]

namespace Traco.Tests;

/// <summary>The files of make_corpus.py and the decoder, as the app has them.</summary>
[TestClass]
public static class Files
{
    public static string Program { get; } = Path.Combine(AppContext.BaseDirectory, "TracoDecoder.exe");
    private static string Corpus { get; } = FindCorpus();

    [AssemblyInitialize]
    public static void AllowContainers(TestContext _)
    {
        // As the folder of an installed package, which only containers with the capability "packageContents" may read.
        var file = new FileInfo(Program);
        var rules = file.GetAccessControl();
        rules.AddAccessRule(new(new SecurityIdentifier("S-1-15-3-1024-3635283841-2530182609-996808640-1887759898-3848208603-3313616867-983405619-2501854204"), FileSystemRights.ReadAndExecute, AccessControlType.Allow));
        file.SetAccessControl(rules);
    }

    public static string Named(string name) => Path.Combine(Corpus, name);

    public static SafeFileHandle Open(string name) => File.OpenHandle(Named(name));

    /// <summary>A file for the extracted pages, which Windows deletes when it is closed.</summary>
    public static SafeFileHandle Temporary() => File.OpenHandle(Path.Combine(Path.GetTempPath(), Path.GetRandomFileName()),
        FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, FileOptions.DeleteOnClose);

    /// <summary>The color in the middle, as RRGGBB.</summary>
    public static string Color(DecodedImage image)
    {
        var pixel = image.Pixels.Slice(image.Height / 2 * image.Stride + image.Width / 2 * 4, 4);
        return $"{pixel[2]:x2}{pixel[1]:x2}{pixel[0]:x2}";
    }

    private static string FindCorpus()
    {
        var folder = new DirectoryInfo(AppContext.BaseDirectory);
        while (folder is not null && !File.Exists(Path.Combine(folder.FullName, "prepare.ps1"))) folder = folder.Parent;
        var corpus = Path.Combine(folder?.FullName ?? "", ".build", "corpus");
        return Directory.Exists(corpus) ? corpus : throw new DirectoryNotFoundException($"{corpus}: run prepare.ps1");
    }
}
