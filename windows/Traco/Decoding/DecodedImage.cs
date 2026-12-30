using Microsoft.Win32.SafeHandles;
using Windows.Win32;
using Windows.Win32.System.Memory;

namespace Traco.Decoding;

/// <summary>
/// The pixels of a page, in the memory where the decoder wrote them: BGRA, rows without padding.
/// Kept only until they are on the graphics card.
/// </summary>
public sealed unsafe class DecodedImage : IDisposable
{
    private readonly MEMORY_MAPPED_VIEW_ADDRESS view;
    private bool isDisposed;

    /// <summary>The size comes from the decoder: Windows refuses a view larger than the memory.</summary>
    internal DecodedImage(SafeFileHandle section, int width, int height)
    {
        Width = width;
        Height = height;
        view = PInvoke.MapViewOfFile(section, FILE_MAP.FILE_MAP_READ, 0, 0, (nuint)ByteCount);
        if (view.Value == null) throw new DecoderException(DecoderError.Stopped);
    }

    ~DecodedImage() => Release();

    public int Width { get; }
    public int Height { get; }
    public int Stride => Width * 4;
    public long ByteCount => (long)Stride * Height;

    public ReadOnlySpan<byte> Pixels
    {
        get
        {
            ObjectDisposedException.ThrowIf(isDisposed, this);
            return new(view.Value, checked((int)ByteCount));
        }
    }

    public void Dispose()
    {
        Release();
        GC.SuppressFinalize(this);
    }

    private void Release()
    {
        if (isDisposed || view.Value == null) return;
        isDisposed = true;
        PInvoke.UnmapViewOfFile(view);
    }
}
