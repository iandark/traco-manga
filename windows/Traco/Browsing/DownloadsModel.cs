using Traco.Server;

namespace Traco.Browsing;

/// <summary>The queue of the downloads. The server is asked for it only while it is on the screen.</summary>
public sealed class DownloadsModel(Func<Api?> api) : Loader
{
    private static readonly TimeSpan CheckDelay = TimeSpan.FromSeconds(1);
    private CancellationTokenSource? watching;

    public bool IsRunning { get; private set; }
    public Download[] Queue { get; private set; } = [];
    public int Pending => Queue.Count(download => download.State != DownloadState.Finished);

    /// <summary>The queue could not be asked for. Told once, until it works again.</summary>
    public event Action<Exception>? CheckFailed;

    public async void Watch()
    {
        watching?.Cancel();
        var mine = watching = new();
        var hasFailed = false;
        while (!mine.IsCancellationRequested)
        {
            var failure = await Load();
            if (failure is not null && !hasFailed && IsLoaded) CheckFailed?.Invoke(failure);
            hasFailed = failure is not null;
            await Task.Delay(CheckDelay, mine.Token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing | ConfigureAwaitOptions.ContinueOnCapturedContext);
        }
        mine.Dispose();
    }

    public void Rest()
    {
        watching?.Cancel();
        watching = null;
    }

    public async Task<Exception?> Load() =>
        api() is { } server ? await Load(server.Downloads, found => (IsRunning, Queue) = (found.IsRunning, found.Queue)) : null;

    public Task Run(bool isRunning) => Change(server => server.RunDownloads(isRunning));
    public Task Clear() => Change(server => server.ClearDownloads());
    public Task Add(int[] chapters) => Change(server => server.Enqueue(chapters));
    public Task Remove(int chapter) => Change(server => server.Dequeue([chapter]));

    private async Task Change(Func<Api, Task> change)
    {
        if (api() is not { } server) return;
        await change(server);
        await Load();
    }
}
