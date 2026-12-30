using System.Text.Json;

namespace Traco;

/// <summary>What went wrong with the file of the preferences.</summary>
public enum PreferencesProblem
{
    /// <summary>It was invalid: it was kept aside, and the preferences are the initial ones.</summary>
    Reset,
    /// <summary>It could not be read nor kept aside: nothing is saved, not to destroy what may still be recovered.</summary>
    Unreadable,
    NotSaved,
}

/// <summary>
/// The preferences and their file. Changes are written together, a moment after the last one: a page is turned much more
/// often than the disk needs to know.
/// </summary>
public sealed class PreferencesFile : IDisposable
{
    private static readonly TimeSpan Delay = TimeSpan.FromSeconds(1);

    private readonly string path;
    private readonly bool isWritable = true;
    private readonly Timer timer;
    private readonly Lock writing = new();
    private byte[]? pending;
    private bool hasFailed;

    public PreferencesFile(string path)
    {
        this.path = path;
        timer = new(_ => Flush());
        try
        {
            Values = JsonSerializer.Deserialize(File.ReadAllBytes(path), PreferencesFormat.Default.Preferences) ?? throw new JsonException();
            return;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { }
        catch (JsonException) { (isWritable, Problem) = KeepAside() ? (true, PreferencesProblem.Reset) : (false, PreferencesProblem.Unreadable); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { (isWritable, Problem) = (false, PreferencesProblem.Unreadable); }
        Values = new();
    }

    public Preferences Values { get; }
    /// <summary>What happened when it was read.</summary>
    public PreferencesProblem? Problem { get; }
    /// <summary>Saving failed, for the first time since it last worked. It comes from any thread.</summary>
    public event Action? SaveFailed;

    /// <summary>To call after changing the values, in the thread that changes them.</summary>
    public void Save()
    {
        if (!isWritable) return;
        var contents = JsonSerializer.SerializeToUtf8Bytes(Values, PreferencesFormat.Default.Preferences);
        lock (writing) pending = contents;
        timer.Change(Delay, Timeout.InfiniteTimeSpan);
    }

    /// <summary>Writes now what was not written yet.</summary>
    public void Flush()
    {
        lock (writing)
        {
            if (pending is null) return;
            try
            {
                Write(pending);
                hasFailed = false;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                if (!hasFailed) SaveFailed?.Invoke();
                hasFailed = true;
            }
            pending = null;
        }
    }

    public void Dispose()
    {
        timer.Dispose();
        Flush();
    }

    /// <summary>Through another file, renamed at the end: a full disk or a power cut leaves the old contents or the new ones.</summary>
    private void Write(byte[] contents)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + ".new";
        using (var file = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None))
        {
            file.Write(contents);
            file.Flush(flushToDisk: true);
        }
        File.Move(temporary, path, overwrite: true);
    }

    private bool KeepAside()
    {
        try
        {
            File.Move(path, $"{path}.broken-{DateTime.UtcNow:yyyyMMddHHmmssfff}");
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }
}
