using Microsoft.UI.Xaml.Controls;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>What the screens ask of what is around them.</summary>
internal interface IShell
{
    void OpenManga(int id, string title);
    void OpenSource(Source source, string search = "");
    void OpenSearch(string text, Source[] sources);
    void Read(Manga manga, Chapter[] chapters, int index);
    /// <summary>A chapter of which only the number is known.</summary>
    void Read(ListedChapter chapter);
    void Notice(string text, InfoBarSeverity severity = InfoBarSeverity.Informational);
    /// <summary>Tells when the server does not do what was asked. Returns whether it did.</summary>
    Task<bool> Try(Func<Task> change);
    /// <summary>Tells when it fails, unless it is the first load: the screen itself shows that.</summary>
    Task<bool> Load(Loader model, Task<Exception?> work);
}

/// <summary>A screen with something of the server.</summary>
internal interface IScreen
{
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
