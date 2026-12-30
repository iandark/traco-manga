using Traco.Server;

namespace Traco.Browsing;

/// <summary>What was put in the library, or taken out of it, after the sources told what they have.</summary>
public sealed class LibraryMarks
{
    private readonly Dictionary<int, bool> changes = [];

    public event Action? Changed;

    public bool Has(SourceManga manga) => changes.GetValueOrDefault(manga.Id, manga.InLibrary);

    public void Set(int manga, bool isInLibrary)
    {
        changes[manga] = isInLibrary;
        Changed?.Invoke();
    }
}
