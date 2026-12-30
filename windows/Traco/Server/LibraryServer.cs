namespace Traco.Server;

public enum ServerState { Stopped, Downloading, Starting, Ready, Stopping, Failed }

/// <summary>
/// The server that the library comes from: the one of this app or, if there is a remote one, that one. It starts on the first
/// screen that needs it, never for a local file. It belongs to the thread of the window.
/// </summary>
/// <param name="java">java.exe.</param>
public sealed class LibraryServer(ServerFiles files, string java, RemoteServer? remote = null)
{
    private static readonly TimeSpan StartLimit = TimeSpan.FromSeconds(120), SaveLimit = TimeSpan.FromSeconds(5), HoldLimit = TimeSpan.FromSeconds(20);
    private const int StartAttempts = 3;

    /// <summary>In what is remembered of its manga: their numbers are other ones in each server.</summary>
    public string Name => remote?.Address ?? "local";
    public bool IsRemote => remote is not null;

    private CancellationTokenSource? starting;
    private Task start = Task.CompletedTask;
    private ServerProcess? process;
    /// <summary>While this is open, no other app uses the folder of the server.</summary>
    private IDisposable? hold;

    public ServerState State { get; private set; }
    /// <summary>How much of the download is done, from 0 to 1.</summary>
    public double Downloaded { get; private set; }
    /// <summary>Why it failed.</summary>
    public Exception? Failure { get; private set; }
    /// <summary>The progress not saved yet outlives the server, which may stop and start again.</summary>
    public ProgressQueue? Progress { get; private set; }
    public Api? Api => State == ServerState.Ready ? Progress!.Api : null;
    public string Log => files.Log;
    /// <summary>Where it keeps everything, if it is the one of this app.</summary>
    public string Folder => files.Folder;
    /// <summary>Its source of the manga of the computer.</summary>
    public string LocalMangaFolder => Path.Combine(files.Data, "local");

    public event Action? Changed;

    /// <summary>Starts it, unless it is starting or running, or the app is ending.</summary>
    public void Start()
    {
        if (State is not (ServerState.Stopped or ServerState.Failed)) return;
        starting = new();
        start = Run(starting.Token);
    }

    private async Task Run(CancellationToken cancellation)
    {
        Set(ServerState.Starting);
        try
        {
            if (remote is not null)
            {
                var login = await Task.Run(remote.Login, cancellation);
                // The file of the preferences may have been changed by hand.
                var api = new Api(RemoteServer.Check(remote.Address, RemoteServer.AllowsHttp), login.UserName, login.Password);
                await api.Greet(cancellation);
                cancellation.ThrowIfCancellationRequested();
                Use(api);
                return;
            }
            hold ??= await files.Take(HoldLimit, cancellation);
            if (!files.HasJar)
            {
                Downloaded = 0;
                Set(ServerState.Downloading);
                await files.Download(Api.Client, new Progress<double>(Advance), cancellation);
                Set(ServerState.Starting);
            }
            var run = await StartProcess(cancellation);
            Use(run.Api);
            Watch(run);
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        // Whatever it is, the screen that needs the server shows it.
        catch (Exception e) { Fail(e); }
    }

    private void Use(Api api)
    {
        if (Progress is null) Progress = new(api); else Progress.Api = api;
        Set(ServerState.Ready);
    }

    private void Advance(double fraction)
    {
        // One that comes late does not bring the download back.
        if (State != ServerState.Downloading || fraction < Downloaded + 0.005) return;
        Downloaded = fraction;
        Changed?.Invoke();
    }

    private async Task<ServerProcess> StartProcess(CancellationToken cancellation)
    {
        for (var attempt = 1; ; attempt++)
        {
            cancellation.ThrowIfCancellationRequested();
            var run = process = new(files, java);
            try
            {
                await run.Ready(StartLimit, cancellation);
                return run;
            }
            catch (Exception e)
            {
                run.Dispose();
                process = null;
                if (e is not StartupRaceException) throw;
                if (attempt == StartAttempts) throw new ServerException(ServerError.NotAnswering);
            }
        }
    }

    private async void Watch(ServerProcess run)
    {
        var code = await run.Ended;
        if (process != run || State != ServerState.Ready) return;
        process = null;
        run.Dispose();
        Fail(new ServerException(ServerError.Stopped, code));
    }

    /// <summary>Sends the progress that waits and ends the server, for good: the app is ending.</summary>
    public async Task Stop()
    {
        var wasReady = State == ServerState.Ready;
        Set(ServerState.Stopping);
        starting?.Cancel();
        if (wasReady) await Progress!.Flush(SaveLimit);
        // One that was starting ends its own process.
        await start;
        if (process is { } run)
        {
            await run.Stop();
            run.Dispose();
            process = null;
        }
        hold?.Dispose();
    }

    /// <summary>Whether there is something to do before the app ends.</summary>
    public bool HasWork => process is not null || IsRemote && State == ServerState.Ready || State is ServerState.Starting or ServerState.Downloading;

    private void Fail(Exception failure)
    {
        if (State == ServerState.Stopping) return;
        Failure = failure;
        Set(ServerState.Failed);
    }

    private void Set(ServerState state)
    {
        // Nothing comes after it.
        if (State == ServerState.Stopping) return;
        State = state;
        Changed?.Invoke();
    }
}
