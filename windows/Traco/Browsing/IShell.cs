using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>What the screens ask of what is around them.</summary>
internal interface IShell
{
    /// <summary>Files and folders opened last, the newest first.</summary>
    IReadOnlyList<string> Recent { get; }
    void ClearRecent();
    /// <summary>Asks for a file of the computer.</summary>
    void OpenFile();
    void OpenFolder();
    void Open(string path);
    void OpenManga(int id, string title);
    void OpenSource(Source source, string search = "");
    void OpenSearch(string text, Source[] sources);
    /// <summary>What a source has.</summary>
    void AddToLibrary(MangaCard card);
    void Read(Manga manga, Chapter[] chapters, int index);
    /// <summary>A chapter of which only the number is known.</summary>
    void Read(ListedChapter chapter);
    void ManageCategories();
    /// <param name="onlyIfAny">Without any category, there is nothing to ask.</param>
    void ChooseCategories(int manga, bool onlyIfAny = false);
    void Track(int manga, string title);
    /// <summary>None if there is already another dialog.</summary>
    Task<ContentDialogResult> Show(ContentDialog dialog);
    void Notice(string text);
    /// <summary>Tells when the server does not do what was asked. Returns whether it did.</summary>
    Task<bool> Try(Func<Task> change);
    /// <summary>Tells when it fails, unless it is the first load: the screen itself shows that.</summary>
    Task<bool> Load(Loader model, Task<Exception?> work);
}

/// <summary>A screen with something of the server.</summary>
internal interface IScreen
{
    /// <summary>Its top, in the bar of the window.</summary>
    HeaderBar Header { get; }
    /// <summary>It is on the screen: from now on it shows what changes.</summary>
    void Enter();
    void Leave();
    /// <summary>Asks the server for what it shows, which may be other now. Only while the server is running.</summary>
    void Load();
    /// <summary>What F5 does.</summary>
    void Refresh() => Load();
    /// <summary>Returns false if there is nothing to search in it.</summary>
    bool FocusSearch() => false;
}
