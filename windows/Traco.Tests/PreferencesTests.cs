namespace Traco.Tests;

[TestClass]
public sealed class PreferencesTests : IDisposable
{
    private readonly string folder = Directory.CreateTempSubdirectory("traco-tests-").FullName;
    private string FilePath => Path.Combine(folder, "in", "preferences.json");

    public void Dispose() => Directory.Delete(folder, recursive: true);

    [TestMethod]
    public void WhatChangedIsThereNextTime()
    {
        using (var file = new PreferencesFile(FilePath))
        {
            Assert.IsNull(file.Problem);
            Assert.AreEqual((ReadingMode.Single, Scheme.Dark, 760.0), (file.Values.Mode, file.Values.Scheme, file.Values.WebtoonWidth));
            file.Values.Mode = ReadingMode.Webtoon;
            file.Values.WebtoonWidth = 9999;
            file.Values.Pages[@"C:\Comics\A.cbz"] = 7;
            file.Values.Window = new(1, 2, 800, 600, true);
            file.Values.AddRecent(@"C:\a.cbz");
            file.Values.AddRecent(@"C:\b.cbz");
            file.Values.AddRecent(@"c:\A.CBZ");
            file.Save();
            Assert.IsFalse(File.Exists(FilePath));
        }
        using var again = new PreferencesFile(FilePath);
        Assert.AreEqual((ReadingMode.Webtoon, 2400.0), (again.Values.Mode, again.Values.WebtoonWidth));
        // Windows does not tell apart upper and lower case in a path.
        Assert.AreEqual(7, again.Values.Pages[@"c:\comics\a.CBZ"]);
        Assert.AreEqual(new(1, 2, 800, 600, true), again.Values.Window);
        CollectionAssert.AreEqual((string[])[@"c:\A.CBZ", @"C:\b.cbz"], again.Values.Recent);
        Assert.HasCount(1, Directory.GetFiles(Path.GetDirectoryName(FilePath)!));
    }

    [TestMethod]
    [DataRow("{ \"mode\": ")]
    [DataRow("{ \"mode\": \"Triple\" }")]
    [DataRow("null")]
    [DataRow("")]
    public void AnInvalidFileIsKeptAside(string contents)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
        File.WriteAllText(FilePath, contents);
        using var file = new PreferencesFile(FilePath);
        Assert.AreEqual(PreferencesProblem.Reset, file.Problem);
        Assert.AreEqual(contents, File.ReadAllText(Directory.GetFiles(Path.GetDirectoryName(FilePath)!, "*.broken-*").Single()));
        file.Save();
        file.Flush();
        Assert.IsTrue(File.Exists(FilePath));
    }

    /// <summary>In use by another program: what is in it is not replaced.</summary>
    [TestMethod]
    public void AFileThatCannotBeReadIsNotReplaced()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
        File.WriteAllText(FilePath, "{}");
        PreferencesFile file;
        using (File.Open(FilePath, FileMode.Open, FileAccess.Read, FileShare.None)) file = new(FilePath);
        Assert.AreEqual(PreferencesProblem.Unreadable, file.Problem);
        file.Save();
        file.Dispose();
        Assert.AreEqual("{}", File.ReadAllText(FilePath));
    }

    [TestMethod]
    public void AFailureToSaveIsToldOnce()
    {
        using var file = new PreferencesFile(FilePath);
        var told = 0;
        file.SaveFailed += () => told++;
        // A file where the folder should be.
        File.WriteAllText(Path.GetDirectoryName(FilePath)!, "");
        for (var time = 0; time < 2; time++)
        {
            file.Save();
            file.Flush();
        }
        Assert.AreEqual(1, told);
    }
}
