using System.Buffers;
using System.Security.Cryptography;

namespace Traco.Server;

/// <summary>A release of Suwayomi-Server, with the size and digest that the download must have.</summary>
public sealed record ServerRelease(Uri Address, long Size, string Sha256)
{
    /// <summary>The one of linux/src/server.rs: a change in one must be made in the other.</summary>
    public static ServerRelease Tested { get; } = new(
        new("https://github.com/Suwayomi/Suwayomi-Server/releases/download/v2.4.2373/Suwayomi-Server-v2.4.2373.jar"),
        182_957_524, "dd05d523cc785b7acf90c9feac0bc84c53d5fb3af5ab2a33653646e2076e5217");
}

/// <summary>The files of the included server: its program, downloaded on the first use, and its data.</summary>
public sealed class ServerFiles(string folder, ServerRelease? release = null)
{
    private readonly ServerRelease release = release ?? ServerRelease.Tested;

    public string Folder => folder;
    public string Jar => Path.Combine(folder, Path.GetFileName(release.Address.LocalPath));
    public string Data => Path.Combine(folder, "data");
    public string Log => Path.Combine(folder, "server.log");

    /// <summary>Its digest was checked before it got this name; with another size, the disk lost part of it.</summary>
    public bool HasJar => new FileInfo(Jar) is { Exists: true } jar && jar.Length == release.Size;

    /// <summary>
    /// Waits until no other server uses the folder, such as the one of an app that is ending, and keeps it until the result is
    /// closed.
    /// </summary>
    public async Task<IDisposable> Take(TimeSpan limit, CancellationToken cancellation)
    {
        Directory.CreateDirectory(folder);
        var end = Environment.TickCount64 + (long)limit.TotalMilliseconds;
        while (true)
        {
            // Windows closes it however the app ends.
            try { return new FileStream(Path.Combine(folder, "lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException) when (Environment.TickCount64 < end) { await Task.Delay(100, cancellation); }
        }
    }

    /// <summary>Downloads the program. It gets its name only after it is known to be the released one.</summary>
    /// <param name="progress">How much of it is done, from 0 to 1.</param>
    public async Task Download(HttpClient client, IProgress<double> progress, CancellationToken cancellation)
    {
        Directory.CreateDirectory(folder);
        var partial = Jar + ".part";
        try
        {
            await using (var file = new FileStream(partial, FileMode.Create, FileAccess.Write, FileShare.None, 0, useAsync: true))
                await Fetch(client, file, progress, cancellation);
            File.Move(partial, Jar, overwrite: true);
        }
        finally { File.Delete(partial); }
        // The ones of earlier versions of the app.
        foreach (var old in Directory.EnumerateFiles(folder, "*.jar").Where(path => !path.Equals(Jar, StringComparison.OrdinalIgnoreCase)))
        {
            try { File.Delete(old); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { /* It only takes space, and the next download tries again. */ }
        }
    }

    private async Task Fetch(HttpClient client, FileStream file, IProgress<double> progress, CancellationToken cancellation)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var buffer = ArrayPool<byte>.Shared.Rent(1 << 18);
        long size = 0;
        try
        {
            using var response = await client.GetAsync(release.Address, HttpCompletionOption.ResponseHeadersRead, cancellation);
            response.EnsureSuccessStatusCode();
            await using var body = await response.Content.ReadAsStreamAsync(cancellation);
            while (await Read() is > 0 and var count)
            {
                size += count;
                if (size > release.Size) break;
                hash.AppendData(buffer, 0, count);
                await file.WriteAsync(buffer.AsMemory(0, count), cancellation);
                progress.Report((double)size / release.Size);
            }

            // A connection that stalls fails, instead of holding the start forever.
            async Task<int> Read()
            {
                using var limit = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
                limit.CancelAfter(TimeSpan.FromSeconds(30));
                return await body.ReadAsync(buffer, limit.Token);
            }
        }
        catch (Exception e) when (!cancellation.IsCancellationRequested && e is HttpRequestException or OperationCanceledException or HttpIOException)
        {
            cancellation.ThrowIfCancellationRequested();
            throw new ServerException(ServerError.DownloadFailed, e.Message);
        }
        finally { ArrayPool<byte>.Shared.Return(buffer); }
        if (size != release.Size || !Convert.ToHexString(hash.GetHashAndReset()).Equals(release.Sha256, StringComparison.OrdinalIgnoreCase))
            throw new ServerException(ServerError.WrongDownload);
        file.Flush(flushToDisk: true);
    }
}
