namespace Traco.Server;

public enum ProgressOutcome
{
    /// <summary>The server confirmed every position.</summary>
    Saved,
    /// <summary>One could not be saved, even after a retry.</summary>
    Failed,
    /// <summary>Nothing failed, but one queued later is not confirmed yet.</summary>
    Pending,
    /// <summary>The server did not finish in time; what is queued may still be sent.</summary>
    TimedOut,
}

/// <summary>
/// Sends the reading progress, one change at a time and in order, and keeps each position until the server confirms it. The
/// rules are those of linux/src/progress.rs. It belongs to the thread of the window.
/// </summary>
public sealed class ProgressQueue(Api api)
{
    private static readonly TimeSpan RetryDelay = TimeSpan.FromMilliseconds(500);

    /// <param name="Marks">
    /// Sent only while the chapter has this many manual marks; null: whatever was marked, as it is what the reader did since.
    /// </param>
    private sealed record Entry(int Manga, ReadingPosition Position, int Number, int? Marks, bool HasFailed = false);

    /// <summary>The newest position of each chapter that the server does not have yet.</summary>
    private readonly Dictionary<int, Entry> entries = [];
    /// <summary>How many manual marks of each chapter the server confirmed.</summary>
    private readonly Dictionary<int, int> marks = [];
    private int lastNumber;
    private Task last = Task.CompletedTask;

    /// <summary>Changes when the server starts again, in another port.</summary>
    public Api Api { get; set; } = api;

    /// <summary>Taken before the position a chapter opens at is read, it tells later whether that position is out of date.</summary>
    public int Marks(int chapter) => marks.GetValueOrDefault(chapter);

    /// <summary>
    /// Queues a position, in place of an older one of the chapter. With marks, it is dropped if a manual mark was saved since:
    /// decided when its turn comes.
    /// </summary>
    public void Save(int manga, int chapter, ReadingPosition position, int? marks = null)
    {
        entries[chapter] = new(manga, position, ++lastNumber, marks);
        Send(chapter, lastNumber);
    }

    /// <summary>
    /// Sends again the position of a chapter that the server does not have, under its own number: a mark queued before keeps
    /// replacing it.
    /// </summary>
    public ReadingPosition? Resend(int chapter)
    {
        if (!entries.TryGetValue(chapter, out var entry)) return null;
        entries[chapter] = entry with { HasFailed = false };
        Send(chapter, entry.Number);
        return entry.Position;
    }

    /// <summary>Marks chapters by hand, after the progress queued so far, which would otherwise overwrite it.</summary>
    public Task SetRead(IReadOnlyCollection<int> chapters, bool isRead)
    {
        var before = lastNumber;
        return InTurn(async () =>
        {
            await Api.SetRead(chapters, isRead);
            foreach (var chapter in chapters)
            {
                marks[chapter] = Marks(chapter) + 1;
                if (entries.TryGetValue(chapter, out var entry) && entry.Number <= before) entries.Remove(chapter);
            }
            return true;
        });
    }

    /// <summary>
    /// Tells the trackers how far the reading of a manga is, once the server has it. With a newer position waiting, after that
    /// one. If it could not be saved, or the trackers do not answer, the next reading tells them.
    /// </summary>
    public async void Track(int manga)
    {
        while (await InTurn(async () =>
        {
            var state = State(manga);
            if (state == ProgressOutcome.Saved) await Twice(() => Api.TrackProgress(manga));
            return state;
        }) == ProgressOutcome.Pending) { }
    }

    /// <summary>
    /// Tells, once what is queued so far was sent, whether the server has every position of the manga, or of all of them.
    /// </summary>
    public async Task<ProgressOutcome> Flush(TimeSpan limit, int? manga = null)
    {
        var answer = InTurn(() => Task.FromResult(State(manga)));
        return await Task.WhenAny(answer, Task.Delay(limit)) == answer ? await answer : ProgressOutcome.TimedOut;
    }

    private ProgressOutcome State(int? manga)
    {
        Entry[] waiting = [.. entries.Values.Where(entry => manga is null || entry.Manga == manga)];
        return waiting.Length == 0 ? ProgressOutcome.Saved : waiting.Any(entry => entry.HasFailed) ? ProgressOutcome.Failed : ProgressOutcome.Pending;
    }

    private void Send(int chapter, int number) => InTurn(async () =>
    {
        // Replaced by a newer position, whose turn comes later, or by a manual mark.
        if (!entries.TryGetValue(chapter, out var entry) || entry.Number != number) return false;
        if (entry.Marks is { } known && known != Marks(chapter)) return entries.Remove(chapter);
        var isSaved = await Twice(() => Api.SetProgress(chapter, entry.Position));
        // A newer one, queued meanwhile, decides.
        if (!entries.TryGetValue(chapter, out entry) || entry.Number != number) return isSaved;
        if (isSaved) entries.Remove(chapter); else entries[chapter] = entry with { HasFailed = true };
        return isSaved;
    });

    /// <summary>Tries again once. Says whether it worked.</summary>
    private static async Task<bool> Twice(Func<Task> request)
    {
        for (var attempt = 0; attempt < 2; attempt++)
        {
            if (attempt > 0) await Task.Delay(RetryDelay);
            try
            {
                await request();
                return true;
            }
            catch (ServerException) { }
        }
        return false;
    }

    private Task<T> InTurn<T>(Func<Task<T>> job)
    {
        var previous = last;
        var task = Run();
        last = task;
        return task;

        async Task<T> Run()
        {
            // Whoever asked for it knows if it failed.
            await previous.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing | ConfigureAwaitOptions.ContinueOnCapturedContext);
            return await job();
        }
    }
}
