using Microsoft.Win32.SafeHandles;
using Traco.Decoding;

namespace Traco.Reading;

/// <summary>A comic or PDF of the computer, open in the reader.</summary>
public sealed class Book : IDisposable
{
    /// <summary>The file, or the one with the extracted pages.</summary>
    private readonly SafeFileHandle file;
    private readonly Func<int, CancellationToken, Task<DecodedImage>> page;

    private Book(string path, SafeFileHandle file, int count, Func<int, CancellationToken, Task<DecodedImage>> page)
    {
        (this.file, this.page) = (file, page);
        (Title, PageCount) = (Path.GetFileNameWithoutExtension(path), count);
    }

    public string Title { get; }
    public int PageCount { get; }

    public static async Task<Book> Open(Decoder decoder, string path, CancellationToken cancellation)
    {
        var file = File.OpenHandle(path, options: FileOptions.RandomAccess);
        try
        {
            if (Path.GetExtension(path).Equals(".pdf", StringComparison.OrdinalIgnoreCase))
            {
                var count = await decoder.OpenPdf(file, cancellation);
                return new(path, file, count, (index, token) => decoder.PdfPage(file, index, Target.Page, token));
            }
            var numbers = await decoder.ListZip(file, cancellation);
            if (numbers.Length > 0)
                return new(path, file, numbers.Length, (index, token) => decoder.ZipPage(file, numbers[index], Target.Page, token));
        }
        catch
        {
            file.Dispose();
            throw;
        }
        using (file) return await Extract(decoder, path, file, cancellation);
    }

    public Task<DecodedImage> Page(int index, CancellationToken cancellation) => page(index, cancellation);

    public void Dispose() => file.Dispose();

    private static async Task<Book> Extract(Decoder decoder, string path, SafeFileHandle file, CancellationToken cancellation)
    {
        // Windows deletes it when it is closed, however the app ends.
        var pages = File.OpenHandle(Path.Combine(Path.GetTempPath(), $"traco-{Guid.NewGuid():N}"), FileMode.CreateNew,
            FileAccess.ReadWrite, FileShare.None, FileOptions.DeleteOnClose);
        try
        {
            var extents = await decoder.Extract(file, pages, cancellation);
            return new(path, pages, extents.Length, (index, token) => decoder.Image(pages, extents[index], Target.Page, token));
        }
        catch
        {
            pages.Dispose();
            throw;
        }
    }
}
