using Microsoft.Win32.SafeHandles;

namespace Traco.Server;

/// <summary>Gets images of the server, a few at a time. The time limit of a request starts only when it goes.</summary>
public sealed class ImageSource(Api api, int atOnce)
{
    private static readonly TimeSpan RetryDelay = TimeSpan.FromSeconds(2);
    private readonly SemaphoreSlim free = new(atOnce);

    /// <summary>
    /// The first time, the server still asks the source for it, and slow sources time out: a second attempt usually finds it
    /// there.
    /// </summary>
    public async Task<SafeFileHandle> File(string path, CancellationToken cancellation)
    {
        await free.WaitAsync(cancellation);
        try
        {
            try { return await api.File(path, cancellation); }
            catch (ServerException)
            {
                await Task.Delay(RetryDelay, cancellation);
                return await api.File(path, cancellation);
            }
        }
        finally { free.Release(); }
    }
}
