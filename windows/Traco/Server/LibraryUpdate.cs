namespace Traco.Server;

/// <summary>How following an update of the library ended.</summary>
public enum UpdateEnd
{
    /// <summary>None was running nor was asked for.</summary>
    None,
    Done,
    /// <summary>Done, but the filters of the server left some manga out.</summary>
    Skipped,
    /// <summary>It ended before going through every manga.</summary>
    Stopped,
    /// <summary>Asked for, but never seen running: it ended between two checks, or did not start.</summary>
    Unconfirmed,
    /// <summary>The server does not answer; the update may still be running.</summary>
    Lost,
}

public sealed record UpdateResult(UpdateEnd End, UpdateJobs? Jobs = null, Exception? Failure = null);

/// <summary>Follows an update of the library until it ends, with the rules of linux/src/updates.rs.</summary>
/// <param name="ask">Asks the server how it goes.</param>
/// <param name="pause">Waits between two checks.</param>
public sealed class LibraryUpdate(Func<Task<UpdateJobs>> ask, Func<Task> pause)
{
    private const int MaxFailures = 5;
    /// <summary>Answers without an update that are taken as "not started yet", after asking for one.</summary>
    private const int Grace = 3;

    private bool? asked;

    /// <summary>One was asked for, maybe while another is followed.</summary>
    /// <param name="isRunning">What the server said of it.</param>
    public void WasAsked(bool isRunning) => asked = isRunning;

    public async Task<UpdateResult> Follow(Action<UpdateJobs> show)
    {
        var (wasRunning, wasAsked, grace, failures) = (false, false, 0, 0);
        while (true)
        {
            if (asked is { } isStarted)
            {
                (asked, wasAsked, grace, failures) = (null, true, Grace, 0);
                wasRunning |= isStarted;
            }
            try
            {
                var jobs = await ask();
                // An answer to a check made before the new request says nothing of it.
                if (asked is not null) continue;
                failures = 0;
                if (jobs.IsRunning)
                {
                    wasRunning = true;
                    show(jobs);
                }
                else if (wasRunning || grace == 0) return Result(jobs, wasRunning, wasAsked);
                else grace--;
            }
            catch (ServerException e)
            {
                if (asked is not null) continue;
                if (++failures == MaxFailures) return wasRunning || wasAsked ? new(UpdateEnd.Lost, null, e) : new(UpdateEnd.None);
            }
            await pause();
        }
    }

    private static UpdateResult Result(UpdateJobs jobs, bool wasRunning, bool wasAsked) => new((wasRunning, wasAsked) switch
    {
        (false, false) => UpdateEnd.None,
        (true, _) when jobs.FinishedJobs < jobs.TotalJobs => UpdateEnd.Stopped,
        _ when jobs.SkippedMangasCount > 0 => UpdateEnd.Skipped,
        (true, _) => UpdateEnd.Done,
        _ => UpdateEnd.Unconfirmed,
    }, jobs);
}
