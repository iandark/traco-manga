using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml.Media.Imaging;
using Traco.Decoding;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>
/// Covers, reduced to the size in which they are shown. They have a decoder of their own, so that a book does not wait for
/// them. It belongs to the thread of the window.
/// </summary>
internal static class Covers
{
    private const long LargestCache = 64 << 20;
    private const int AtOnce = 8;
    /// <summary>After this without covers to load, the decoder ends and frees its memory.</summary>
    private static readonly TimeSpan Idle = TimeSpan.FromSeconds(10);

    private static readonly Decoder Decoder = new(Path.Combine(AppContext.BaseDirectory, "TracoDecoder.exe"));
    private static readonly Dictionary<(string Path, int Width), Entry> Cache = [];
    private static ImageSource? source;
    private static long size, uses;
    private static int loading;

    private sealed class Entry(WriteableBitmap image)
    {
        public WriteableBitmap Image => image;
        public long Size => 4L * image.PixelWidth * image.PixelHeight;
        public long LastUse;
    }

    /// <summary>Where they come from now.</summary>
    public static void Use(Api api) => source = new(api, AtOnce);

    public static WriteableBitmap? Find(string path, int width)
    {
        if (!Cache.TryGetValue((path, width), out var entry)) return null;
        entry.LastUse = ++uses;
        return entry.Image;
    }

    /// <param name="width">In pixels, as the height.</param>
    public static async Task<WriteableBitmap> Load(string path, int width, int height, CancellationToken cancellation)
    {
        if (source is not { } images) throw new ServerException(ServerError.NotAnswering);
        loading++;
        try
        {
            using var decoded = await Task.Run(async () =>
            {
                using var file = await images.File(path, cancellation);
                return await Decoder.Image(file, new(0, RandomAccess.GetLength(file)), new(width, height, Cover: true), cancellation);
            }, cancellation);
            var image = new WriteableBitmap(decoded.Width, decoded.Height);
            using (var pixels = image.PixelBuffer.AsStream()) pixels.Write(decoded.Pixels);
            Keep((path, width), new(image) { LastUse = ++uses });
            return image;
        }
        finally
        {
            loading--;
            _ = RestLater(uses);
        }
    }

    /// <summary>Those of another server have the same addresses.</summary>
    public static void Forget()
    {
        Cache.Clear();
        size = 0;
    }

    public static void End() => Decoder.Dispose();

    private static void Keep((string, int) key, Entry entry)
    {
        if (Cache.Remove(key, out var old)) size -= old.Size;
        Cache[key] = entry;
        size += entry.Size;
        if (size <= LargestCache) return;
        // Some more than needed, not to do this again at each new one.
        foreach (var (oldest, other) in Cache.OrderBy(pair => pair.Value.LastUse).ToArray())
        {
            if (size <= LargestCache * 3 / 4) break;
            Cache.Remove(oldest);
            size -= other.Size;
        }
    }

    private static async Task RestLater(long usesThen)
    {
        await Task.Delay(Idle);
        if (loading == 0 && uses == usesThen) await Decoder.Rest();
    }
}
