using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Traco.Decoding;

/// <summary>Where a page is in a file.</summary>
public readonly record struct Extent(long Offset, long Length);

/// <summary>What an image must fit in or, with <see cref="Cover"/>, cover. It is never enlarged.</summary>
public readonly record struct Target(int Width, int Height, bool Cover = false)
{
    /// <summary>
    /// Limits of a page, in pixels, as in the Linux app. Larger ones are scaled down: it saves memory, and stays below the
    /// largest texture of the graphics cards.
    /// </summary>
    public static Target Page => new(1800, 16000);
}

/// <summary>
/// Decodes files in a process without permissions, one request at a time. It starts with the first request, and
/// again after a file that made it stop.
/// </summary>
public sealed class Decoder(string program, TimeSpan? pageTimeout = null) : IDisposable
{
    private const int MaxPages = 100_000;

    private enum Kind : byte { OpenPdf, PdfPage, Extract, Image, ListZip, ZipPage }

    /// <summary>
    /// How long a page that nobody wants anymore may still take. Starting another process takes longer than most pages, and
    /// whoever goes fast through a book leaves many behind.
    /// </summary>
    private const int StartAttempts = 5;
    private static readonly TimeSpan Patience = TimeSpan.FromMilliseconds(300);

    /// <summary>Longest time for a page: a real one takes milliseconds.</summary>
    private readonly TimeSpan pageTimeout = pageTimeout ?? TimeSpan.FromSeconds(20);
    private readonly SemaphoreSlim turn = new(1);
    private DecoderProcess? process;
    /// <summary>The PDF that the process has open.</summary>
    private SafeFileHandle? openPdf;

    /// <summary>The number of pages of a PDF.</summary>
    public Task<int> OpenPdf(SafeFileHandle file, CancellationToken cancellation) =>
        Ask(pageTimeout, cancellation, run => Open(run, file));

    public Task<DecodedImage> PdfPage(SafeFileHandle file, int index, Target target, CancellationToken cancellation) =>
        Ask(pageTimeout, cancellation, run =>
        {
            // Another document, or another process after a page that stopped it.
            if (openPdf != file) Open(run, file);
            Send(run, Kind.PdfPage, 0, w => { w.Write(index); w.Write(target.Width); w.Write(target.Height); });
            return ReadImage(run, target);
        });

    /// <summary>
    /// Extracts the images of an archive to <paramref name="output"/>, one after the other, and returns where each one
    /// is, in reading order.
    /// </summary>
    public Task<Extent[]> Extract(SafeFileHandle file, SafeFileHandle output, CancellationToken cancellation) =>
        // Without a time limit: a large archive in a slow disk takes long, and whoever waits can cancel.
        Ask(Timeout.InfiniteTimeSpan, cancellation, run =>
        {
            Send(run, Kind.Extract, run.Give(file), w => w.Write(run.Give(output)));
            var extents = new Extent[ReadCount(run)];
            foreach (ref var extent in extents.AsSpan()) extent = new(run.Reader.ReadInt64(), run.Reader.ReadInt64());
            return extents;
        });

    public Task<DecodedImage> Image(SafeFileHandle file, Extent extent, Target target, CancellationToken cancellation) =>
        Ask(pageTimeout, cancellation, run =>
        {
            Send(run, Kind.Image, run.Give(file), w =>
            {
                w.Write(extent.Offset);
                w.Write(extent.Length);
                w.Write(target.Width);
                w.Write(target.Height);
                w.Write(target.Cover);
            });
            return ReadImage(run, target);
        });

    /// <summary>The pages of a ZIP, in reading order, for <see cref="ZipPage"/>; none when it is another format.</summary>
    public Task<int[]> ListZip(SafeFileHandle file, CancellationToken cancellation) =>
        Ask(pageTimeout, cancellation, run =>
        {
            Send(run, Kind.ListZip, run.Give(file));
            var numbers = new int[ReadCount(run)];
            foreach (ref var number in numbers.AsSpan()) number = run.Reader.ReadInt32();
            return numbers;
        });

    public Task<DecodedImage> ZipPage(SafeFileHandle file, int number, Target target, CancellationToken cancellation) =>
        Ask(pageTimeout, cancellation, run =>
        {
            Send(run, Kind.ZipPage, run.Give(file), w => { w.Write(number); w.Write(target.Width); w.Write(target.Height); });
            return ReadImage(run, target);
        });

    /// <summary>Ends the process, which takes no memory until the next request.</summary>
    public async Task Rest()
    {
        await turn.WaitAsync();
        try { Drop(); }
        finally { turn.Release(); }
    }

    public void Dispose() => Drop();

    private int Open(DecoderProcess run, SafeFileHandle file)
    {
        openPdf = null;
        Send(run, Kind.OpenPdf, run.Give(file));
        var count = ReadCount(run);
        openPdf = file;
        return count;
    }

    private async Task<T> Ask<T>(TimeSpan timeout, CancellationToken cancellation, Func<DecoderProcess, T> request)
    {
        await turn.WaitAsync(cancellation).ConfigureAwait(false);
        try
        {
            return await Task.Run(() => Answer(timeout, cancellation, request), cancellation).ConfigureAwait(false);
        }
        finally { turn.Release(); }
    }

    private T Answer<T>(TimeSpan timeout, CancellationToken cancellation, Func<DecoderProcess, T> request)
    {
        var run = process ??= Start();
        using var limit = new CancellationTokenSource(timeout);
        using var hurry = cancellation.Register(() => limit.CancelAfter(timeout == Timeout.InfiniteTimeSpan ? TimeSpan.Zero : Patience));
        // Nothing can stop a decoder from inside: it is ended, and the read below fails.
        using var end = limit.Token.Register(run.Kill);
        try
        {
            return request(run);
        }
        catch (Exception e) when (e is IOException or DecoderException { Error: DecoderError.Stopped })
        {
            var reason = limit.IsCancellationRequested ? new DecoderException(DecoderError.TooSlow) : run.ExitReason();
            Drop();
            cancellation.ThrowIfCancellationRequested();
            throw reason;
        }
        finally
        {
            // Killed after it answered: the next request needs another one.
            if (limit.IsCancellationRequested) Drop();
        }
    }

    private DecoderProcess Start()
    {
        for (var attempt = 1; ; attempt++)
        {
            try { return new DecoderProcess(program); }
            // Windows also refuses while another program creates the profile of its container, or this one in another process.
            catch (ExternalException) when (attempt < StartAttempts) { Thread.Sleep(50); }
            catch (ExternalException e) { throw new DecoderException(DecoderError.Stopped, e.Message); }
        }
    }

    private void Drop()
    {
        process?.Dispose();
        process = null;
        openPdf = null;
    }

    private static void Send(DecoderProcess run, Kind kind, ulong file, Action<BinaryWriter>? rest = null)
    {
        run.Writer.Write((byte)kind);
        run.Writer.Write(file);
        rest?.Invoke(run.Writer);
        run.Writer.Flush();
        if (run.Reader.ReadByte() is not 0 and var error) throw new DecoderException((DecoderError)error);
    }

    private static int ReadCount(DecoderProcess run)
    {
        var count = run.Reader.ReadUInt32();
        // The answer of a process that a file may have taken over is not trusted.
        return count <= MaxPages ? (int)count : throw new DecoderException(DecoderError.Stopped);
    }

    private static DecodedImage ReadImage(DecoderProcess run, Target target)
    {
        ulong handle = run.Reader.ReadUInt64();
        uint width = run.Reader.ReadUInt32(), height = run.Reader.ReadUInt32();
        using var section = run.Take(handle);
        // An image that covers the target may be larger than it, on one side.
        uint limit = target.Cover ? ushort.MaxValue : (uint)Math.Max(target.Width, target.Height);
        if (width is 0 || height is 0 || width > limit || height > limit || (ulong)width * height * 4 > int.MaxValue)
            throw new DecoderException(DecoderError.Stopped);
        return new DecodedImage(section, (int)width, (int)height);
    }
}
