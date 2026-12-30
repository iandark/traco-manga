using System.Windows.Automation;
using static Traco.E2E.AppDriver;

namespace Traco.E2E;

/// <summary>The published app, used as a person would, with a Suwayomi of its own.</summary>
[TestClass]
public sealed class AppTests : IDisposable
{
    private readonly string data = Sample.Copy();
    private AppDriver? app;

    public required TestContext TestContext { get; init; }

    private AppDriver Start(string? file = null)
    {
        app?.Dispose();
        return app = new(data, file);
    }

    [TestCleanup]
    public void Photograph()
    {
        if (app is null || TestContext.CurrentTestOutcome == UnitTestOutcome.Passed) return;
        var file = Path.Combine(Directory.CreateDirectory(TestContext.TestRunResultsDirectory!).FullName, $"{TestContext.TestName}.png");
        app.Photograph(file);
        TestContext.AddResultFile(file);
    }

    public void Dispose()
    {
        app?.Dispose();
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                Directory.Delete(data, recursive: true);
                return;
            }
            // Java was ended, and Windows still closes its files.
            catch (Exception e) when (attempt < 20 && e is IOException or UnauthorizedAccessException) { Thread.Sleep(100); }
        }
    }

    // Files

    [TestMethod]
    public void AFileRemembersItsPageAndStartsNoServer()
    {
        var file = Path.Combine(Sample.Files, "order.cbz");
        var first = Start(file);
        first.SeesPage(1);
        first.Type("{PGDN}");
        first.SeesPage(2);
        CollectionAssert.DoesNotContain(first.Children(), "java");
        first.Close();
        var second = Start(file);
        second.SeesPage(2);
        CollectionAssert.DoesNotContain(second.Children(), "java");
        // Only what comes after the book needs it.
        second.Type("{ESC}");
        second.Find(ControlType.ListItem, "Alpha*");
        CollectionAssert.Contains(second.Children(), "java");
        second.Close();
    }

    [TestMethod]
    public void APdfOpensAndADamagedOneIsExplained()
    {
        var opened = Start(Path.Combine(Sample.Files, "sample.pdf"));
        opened.SeesPage(1);
        opened.Close();
        var damaged = Start(Path.Combine(Sample.Files, "damaged.pdf"));
        damaged.Sees(Text("CouldNotOpen"));
        CollectionAssert.DoesNotContain(damaged.Children(), "java");
        damaged.Close();
    }

    [TestMethod]
    public void ModesAndFullScreen()
    {
        var app = Start(Path.Combine(Sample.Files, "order.cbz"));
        app.SeesPage(1);
        foreach (var mode in (string[])["ModeDouble", "ModeWebtoon", "ModeSingle"])
        {
            app.Type("m");
            Until(mode, () => app.Has(ControlType.Text, Text(mode)) || app.Has(ControlType.Button, Text(mode) + "*"));
        }
        var place = app.Place;
        app.Type("{F11}");
        Until("full screen", () => app.Place is var full && full.Width >= place.Width && full.Height > place.Height);
        app.SeesPage(1);
        app.Type("{F11}");
        Until("the window again", () => app.Place == place);
        app.Close();
    }

    // Library

    [TestMethod]
    public void EverySectionOpensAndTheSearchFilters()
    {
        var app = Start();
        app.Find(ControlType.ListItem, "Beta*");
        app.Write(Text("SearchLibrary"), "alp");
        app.SeesNo(ControlType.ListItem, "Beta*");
        Assert.IsTrue(app.Has(ControlType.ListItem, "Alpha*"));
        app.Section("Updates");
        app.Section("History");
        app.Sees(Text("NoHistory"));
        app.Section("Browse");
        app.Find(ControlType.ListItem, $"{Text("LocalSource")}*");
        app.Section("Downloads");
        app.Sees(Text("NoDownloads"));
        app.Section("Settings");
        app.Sees(Text("Appearance"));
        app.Close();
    }

    [TestMethod]
    public void CategoriesAreCreatedAndChosen()
    {
        var app = Start();
        app.Find(ControlType.ListItem, "Alpha*");
        app.Press(Text("ManageCategories"));
        app.Write(Text("NewCategory"), "E2E");
        app.Press(Text("Save"), isLast: true);
        Until("the category", () => app.Find(ControlType.Edit, Text("Name")).GetCurrentPropertyValue(ValuePattern.ValueProperty) is "E2E");
        // In English, the window has a button with this name too.
        app.Press(Text("Close"), isLast: true);
        app.Open("Alpha*");
        app.Press(Text("Categories"));
        Pattern<TogglePattern>(app.Find(ControlType.CheckBox, "E2E")).Toggle();
        app.Press(Text("Save"));
        app.SeesNo(ControlType.CheckBox, "E2E");
        app.Press(Text("Back"));
        app.Choose("E2E, 1");
        app.SeesNo(ControlType.ListItem, "Beta*");
        Assert.IsTrue(app.Has(ControlType.ListItem, "Alpha*"));
        app.Close();
    }

    [TestMethod]
    public void ReadingIsSavedAndResumed()
    {
        var app = Start();
        app.Open("Alpha*");
        app.Press(Text("StartReading"));
        app.SeesPage(1, 3);
        app.Type("{PGDN}");
        app.SeesPage(2, 3);
        // Closed with the chapter open: the page goes to the server before it ends.
        app.Close();
        app = Start();
        app.Open("Alpha*");
        app.Press(Text("Continue", "")[..^1].TrimEnd() + "*");
        app.SeesPage(2, 3);
        app.Type("{PGDN}");
        app.SeesPage(3, 3);
        // The next chapter.
        app.Type("{PGDN}");
        app.Type("{PGDN}");
        app.SeesPage(1, 20);
        app.Type("{ESC}");
        app.Sees($"{Text("Chapters", 3)}*");
        app.Press(Text("Back"));
        app.Section("History");
        app.Sees("Alpha");
        app.Close();
    }

    [TestMethod]
    public void AMangaOfTheLocalSourceIsAdded()
    {
        var app = Start();
        app.Find(ControlType.ListItem, "Alpha*");
        app.Section("Browse");
        app.Open($"{Text("LocalSource")}*");
        app.Open("Delta*");
        app.Press(Text("AddToLibrary"));
        app.Find(ControlType.Button, Text("InLibrary"));
        app.Press(Text("Back"));
        app.Press(Text("Back"));
        app.Section("Library");
        app.Find(ControlType.ListItem, "Delta*");
        app.Close();
    }

    // Settings

    [TestMethod]
    public void ABackupIsCreatedAndRestored()
    {
        var backup = Path.Combine(data, "e2e.tachibk");
        var app = Start();
        app.Find(ControlType.ListItem, "Alpha*");
        app.Section("Settings");
        Pattern<InvokePattern>(app.Setting($"{Text("CreateBackup")}*", ControlType.Button)).Invoke();
        app.ChooseFile(backup);
        Until("the backup", () => File.Exists(backup) && new FileInfo(backup).Length > 0);
        Pattern<InvokePattern>(app.Setting($"{Text("RestoreBackup")}*", ControlType.Button)).Invoke();
        app.ChooseFile(backup);
        app.Press(Text("Restore"));
        app.Sees($"{Text("RestoredNone")}*");
        app.Close();
    }

    [TestMethod]
    public void ASettingOfTheServerStays()
    {
        foreach (var expected in (ToggleState[])[ToggleState.Off, ToggleState.On])
        {
            var app = Start();
            app.Find(ControlType.ListItem, "Alpha*");
            app.Section("Settings");
            var setting = Pattern<TogglePattern>(app.Setting(Text("SaveAsCbz"), ControlType.Button));
            Until("the value", () => setting.Current.ToggleState == expected);
            setting.Toggle();
            app.Close();
        }
    }

    [TestMethod]
    public void AnotherServerNeedsHttpsAndItsFailureIsExplained()
    {
        // Nothing answers in this port.
        File.WriteAllText(Path.Combine(data, "preferences.json"), """{"server":"http://127.0.0.1:9"}""");
        var app = Start();
        app.Sees(Text("CouldNotConnect"));
        CollectionAssert.DoesNotContain(app.Children(), "java");
        app.Section("Settings");
        Pattern<InvokePattern>(app.Setting($"{Text("ServerPlace")}*", ControlType.Button)).Invoke();
        app.Write(Text("Address"), "http://manga.example");
        app.Press(Text("Connect"));
        app.Sees($"{Text("ErrorWith", Text("ServerAddressInsecure")).Split(". ")[0]}*");
        // Back to the one of this computer.
        app.Choose(Text("ThisComputer"));
        app.Press(Text("Connect"));
        app.Section("Library");
        app.Find(ControlType.ListItem, "Alpha*");
        app.Close();
    }
}
