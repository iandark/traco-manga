using Traco.Server;

namespace Traco.Browsing;

/// <summary>What is known of the restore before a new one.</summary>
public enum PreviousRestore
{
    /// <summary>There was none, or it ended.</summary>
    None,
    Running,
    /// <summary>It may still run.</summary>
    Unknown,
}

/// <summary>
/// Restores a backup in the server and follows it until its end. One whose end was not seen may still run, and another over it
/// would mix with it: the server is asked about it first, or who uses the app decides.
/// </summary>
/// <param name="poll">Between two questions about it.</param>
/// <param name="stall">How long it may take without advancing.</param>
public sealed class RestoreModel(Func<Api?> server, TimeSpan? poll = null, TimeSpan? stall = null)
{
    private const int MostFailures = 15;
    private readonly TimeSpan poll = poll ?? TimeSpan.FromMilliseconds(800), stall = stall ?? TimeSpan.FromMinutes(10);

    /// <summary>One started, or may have started, and its end was not seen.</summary>
    private bool isUnconfirmed;
    /// <summary>To ask about it; none if the server did not answer to its start.</summary>
    private string? id;

    /// <summary>Null until the server tells how far it is.</summary>
    public RestoreStatus? Status { get; private set; }
    public event Action? Advanced;

    private Api Server => server() ?? throw new ServerException(ServerError.NotAnswering);

    public async Task<PreviousRestore> Previous()
    {
        if (!isUnconfirmed) return PreviousRestore.None;
        if (id is null) return PreviousRestore.Unknown;
        try
        {
            if (await Server.RestoreStatus(id) is { HasEnded: false }) return PreviousRestore.Running;
            isUnconfirmed = false;
            return PreviousRestore.None;
        }
        catch (ServerException) { return PreviousRestore.Unknown; }
    }

    /// <summary>Until its end. Returns how many manga it added.</summary>
    public async Task<int> Restore(string name, byte[] file)
    {
        // Not even sent: what was known of the one before stays.
        var api = Server;
        string? started;
        ServerException? refusal;
        try { (started, refusal) = await api.Restore(name, file); }
        catch (ServerException)
        {
            (isUnconfirmed, id) = (true, null);
            throw;
        }
        if (refusal is not null) throw refusal;
        (isUnconfirmed, id) = (true, started);
        return await Follow();
    }

    /// <summary>The last one that started.</summary>
    public async Task<int> Follow()
    {
        Status = null;
        Advanced?.Invoke();
        var failures = 0;
        var lastAdvance = Environment.TickCount64;
        while (true)
        {
            await Task.Delay(poll);
            RestoreStatus? status;
            try { status = await Server.RestoreStatus(id!); }
            catch (ServerException) when (++failures < MostFailures) { continue; }
            failures = 0;
            if (status is null or { HasEnded: true })
            {
                isUnconfirmed = false;
                return status is null ? throw new ServerException(ServerError.RestoreGone)
                    : status.State == "SUCCESS" ? status.TotalManga : throw new ServerException(ServerError.RestoreFailed);
            }
            if (status != Status)
            {
                (Status, lastAdvance) = (status, Environment.TickCount64);
                Advanced?.Invoke();
            }
            else if (Environment.TickCount64 - lastAdvance > stall.TotalMilliseconds) throw new ServerException(ServerError.RestoreStalled);
        }
    }

    /// <summary>After a failure: the restore may go on without the app knowing.</summary>
    public bool IsLost => isUnconfirmed && id is not null;
}
