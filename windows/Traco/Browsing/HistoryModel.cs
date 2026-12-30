using Traco.Server;

namespace Traco.Browsing;

/// <summary>The last chapter opened of each manga. The server deletes none: here they are only hidden.</summary>
public sealed class HistoryModel(Func<Api?> api, PreferencesFile file) : Loader
{
    private const int Limit = 150;

    /// <summary>The newest first.</summary>
    public ListedChapter[] Chapters { get; private set; } = [];

    public async Task<Exception?> Load()
    {
        if (api() is not { } server) return null;
        // As they are now: the request runs in another thread.
        var (cleared, hidden) = (file.Values.HistoryCleared, new Dictionary<string, long>(file.Values.HistoryHidden));
        return await Load(() => server.History(Limit, IsShown), found => Chapters = found);

        bool IsShown(ListedChapter chapter) => chapter.LastRead > Math.Max(cleared, hidden.GetValueOrDefault(Key(chapter)));
    }

    private static string Key(ListedChapter chapter) => $"{LocalServer.Name} {chapter.Manga.Id}";

    /// <summary>Until the manga is read again.</summary>
    public void Hide(ListedChapter chapter)
    {
        file.Values.HistoryHidden[Key(chapter)] = chapter.LastRead;
        file.Save();
        Chapters = [.. Chapters.Where(other => other.Manga.Id != chapter.Manga.Id)];
        Notify();
    }

    public void Clear()
    {
        file.Values.HistoryCleared = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        file.Values.HistoryHidden.Clear();
        file.Save();
        Chapters = [];
        Notify();
    }
}
