namespace Traco.Reading;

/// <summary>What the reader is used for: a file of the computer, or a chapter of the server. It keeps where the reading is.</summary>
public interface IReading
{
    /// <summary>The page to open at.</summary>
    int FirstPage { get; }
    ReadingMode Mode { get; set; }
    ReadingDirection Direction { get; set; }
    /// <summary>Whether there are chapters before and after.</summary>
    bool HasChapters { get; }

    /// <summary>The page is on the screen.</summary>
    /// <param name="isAtEnd">So is the last one, with its image.</param>
    void Shows(int page, bool isAtEnd);
    /// <summary>To the next chapter, or to the previous one. False if there is none.</summary>
    /// <param name="fromEnd">Opens it at its last page.</param>
    bool Go(int step, bool fromEnd);
    /// <summary>Saves what is not saved yet.</summary>
    void End();
}

/// <summary>A file or folder: its last page is remembered here, and the mode is the same for all of them.</summary>
/// <param name="key">What the last page is remembered under.</param>
/// <param name="start">The page to open at, instead of the last one.</param>
public sealed class FileReading(string key, int? start, PreferencesFile file) : IReading
{
    private int page = start ?? file.Values.Pages.GetValueOrDefault(key);

    public int FirstPage { get; } = start ?? file.Values.Pages.GetValueOrDefault(key);
    public ReadingMode Mode { get => file.Values.Mode; set => file.Values.Mode = value; }
    public ReadingDirection Direction { get => file.Values.Direction; set => file.Values.Direction = value; }
    public bool HasChapters => false;

    public void Shows(int page, bool isAtEnd)
    {
        if (page == this.page) return;
        this.page = file.Values.Pages[key] = page;
        file.Save();
    }

    public bool Go(int step, bool fromEnd) => false;
    public void End() { }
}
