using Microsoft.Win32.SafeHandles;
using Traco.Decoding;
using Traco.Server;

namespace Traco.Reading;

/// <summary>What is open in the reader: a comic, PDF, image or folder of images of the computer, or a chapter of the server.</summary>
public sealed class Book : IDisposable
{
    /// <summary>The file, or the one with the extracted pages; none for images.</summary>
    private readonly SafeFileHandle? file;
    private readonly Func<int, Target, CancellationToken, Task<DecodedImage>> page;

    private Book(string path, SafeFileHandle? file, int count, Func<int, Target, CancellationToken, Task<DecodedImage>> page)
    {
        (this.file, this.page) = (file, page);
        (Key, Title, PageCount) = (path, file is null ? Path.GetFileName(path) : Path.GetFileNameWithoutExtension(path), count);
    }

    /// <summary>What it is known by, to go back to its last page: the path of the file or folder.</summary>
    public string Key { get; }
    public string Title { get; private init; }
    /// <summary>The page to open at, when an image was chosen.</summary>
    public int? Start { get; private init; }
    public int PageCount { get; }

    /// <summary>A chapter, whose pages the server gives one by one.</summary>
    public static Book OfChapter(Decoder decoder, Api api, string title, string[] pages)
    {
        var source = new ImageSource(api, atOnce: 3);
        return new(title, null, pages.Length, async (index, target, token) =>
        {
            using var file = await source.File(pages[index], token);
            return await decoder.Image(file, new(0, RandomAccess.GetLength(file)), target, token);
        })
        { Title = title };
    }

    public static async Task<Book> Open(Decoder decoder, string path, CancellationToken cancellation)
    {
        path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
        if (Directory.Exists(path)) return await Task.Run(() => OpenFolder(decoder, path, null), cancellation);
        if (PageNames.IsImage(path)) return await Task.Run(() => OpenFolder(decoder, Path.GetDirectoryName(path)!, path), cancellation);
        var file = File.OpenHandle(path, options: FileOptions.RandomAccess);
        try
        {
            if (Path.GetExtension(path).Equals(".pdf", StringComparison.OrdinalIgnoreCase))
            {
                var count = await decoder.OpenPdf(file, cancellation);
                return new(path, file, count, (index, target, token) => decoder.PdfPage(file, index, target, token));
            }
            var numbers = await decoder.ListZip(file, cancellation);
            if (numbers.Length > 0)
                return new(path, file, numbers.Length, (index, target, token) => decoder.ZipPage(file, numbers[index], target, token));
        }
        catch
        {
            file.Dispose();
            throw;
        }
        using (file) return await Extract(decoder, path, file, cancellation);
    }

    /// <summary>A page, reduced to fit in the target.</summary>
    public Task<DecodedImage> Page(int index, Target target, CancellationToken cancellation) => page(index, target, cancellation);

    public void Dispose() => file?.Dispose();

    /// <param name="chosen">The image to open the folder at.</param>
    private static Book OpenFolder(Decoder decoder, string folder, string? chosen)
    {
        string[] images = [.. Directory.EnumerateFiles(folder).Where(path => PageNames.IsPage(Path.GetFileName(path)))];
        Array.Sort(images, (a, b) => PageNames.Compare(Path.GetFileName(a), Path.GetFileName(b)));
        // A hidden image is not among the pages, but it was asked for.
        if (chosen is not null && !images.Contains(chosen, StringComparer.OrdinalIgnoreCase)) images = [chosen];
        if (images.Length == 0) throw new DecoderException(DecoderError.Empty);
        return new(folder, null, images.Length, async (index, target, token) =>
        {
            using var file = File.OpenHandle(images[index]);
            return await decoder.Image(file, new(0, RandomAccess.GetLength(file)), target, token);
        })
        { Start = chosen is null ? null : Array.FindIndex(images, path => path.Equals(chosen, StringComparison.OrdinalIgnoreCase)) };
    }

    private static async Task<Book> Extract(Decoder decoder, string path, SafeFileHandle file, CancellationToken cancellation)
    {
        // Windows deletes it when it is closed, however the app ends.
        var pages = File.OpenHandle(Path.Combine(Path.GetTempPath(), $"traco-{Guid.NewGuid():N}"), FileMode.CreateNew,
            FileAccess.ReadWrite, FileShare.None, FileOptions.DeleteOnClose);
        try
        {
            var extents = await decoder.Extract(file, pages, cancellation);
            return new(path, pages, extents.Length, (index, target, token) => decoder.Image(pages, extents[index], target, token));
        }
        catch
        {
            pages.Dispose();
            throw;
        }
    }
}
