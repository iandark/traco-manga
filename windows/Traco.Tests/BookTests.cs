using Traco.Decoding;
using Traco.Reading;

namespace Traco.Tests;

/// <summary>What the reader opens, whatever the way in which its pages are read.</summary>
[TestClass]
public sealed class BookTests : IDisposable
{
    private readonly Decoder decoder = new(Files.Program);

    public TestContext TestContext { get; set; } = null!;
    private CancellationToken Cancellation => TestContext.CancellationToken;

    public void Dispose() => decoder.Dispose();

    [TestMethod]
    [DataRow("order.cbz", "ffff00 ff0000 00ff00 0000ff")]
    [DataRow("really-a-zip.cbr", "ffff00 ff0000 00ff00 0000ff")]
    [DataRow("order.cbt", "ffff00 ff0000 00ff00 0000ff")]
    [DataRow("order.cb7", "ff0000 00ff00 0000ff")]
    [DataRow("sample.cbr", "0080ff")]
    [DataRow("sample.cbz", "ff00ff ff8000")]
    [DataRow("bad-page.cbz", "ff0000 TooLarge 00ff00")]
    [DataRow("bomb.cbz", "TooLargeExtracted")]
    public async Task PagesComeInOrder(string name, string expected)
    {
        using var book = await Book.Open(decoder, Files.Named(name), Cancellation);
        var found = new List<string>();
        for (var index = 0; index < book.PageCount; index++)
        {
            try
            {
                using var page = await book.Page(index, Target.Page, Cancellation);
                found.Add(Files.Color(page));
            }
            catch (DecoderException e) { found.Add(e.Error.ToString()); }
        }
        Assert.AreEqual(expected, string.Join(' ', found));
    }

    [TestMethod]
    [DataRow("truncated.cbz", DecoderError.Damaged)]
    [DataRow("empty.cbz", DecoderError.Empty)]
    [DataRow("no-images.cbz", DecoderError.Empty)]
    [DataRow("password.cbz", DecoderError.Password)]
    [DataRow("damaged.pdf", DecoderError.Damaged)]
    public async Task BadFilesAreRefused(string name, DecoderError error)
    {
        var thrown = await Assert.ThrowsExactlyAsync<DecoderException>(() => Book.Open(decoder, Files.Named(name), Cancellation));
        Assert.AreEqual(error, thrown.Error);
    }

    /// <summary>A folder opens in natural order, at the chosen image, and without what is not a page.</summary>
    [TestMethod]
    public async Task FoldersAndImages()
    {
        var folder = Directory.CreateTempSubdirectory("traco-tests-").FullName;
        try
        {
            await Assert.ThrowsExactlyAsync<DecoderException>(() => Book.Open(decoder, folder, Cancellation));
            foreach (var (name, color) in ((string, byte)[])[("10.bmp", 3), ("2.bmp", 2), ("1.bmp", 1), (".hidden.bmp", 9)])
                await File.WriteAllBytesAsync(Path.Combine(folder, name), Bitmap(color), Cancellation);
            await File.WriteAllTextAsync(Path.Combine(folder, "notes.txt"), "", Cancellation);

            using (var book = await Book.Open(decoder, folder + "\\", Cancellation))
            {
                Assert.AreEqual((folder, Path.GetFileName(folder), 3, null), (book.Key, book.Title, book.PageCount, book.Start));
                for (var index = 0; index < 3; index++)
                {
                    using var page = await book.Page(index, Target.Page, Cancellation);
                    Assert.AreEqual($"0000{index + 1:x2}", Files.Color(page));
                }
            }
            using (var chosen = await Book.Open(decoder, Path.Combine(folder, "2.BMP"), Cancellation))
                Assert.AreEqual((folder, 3, 1), (chosen.Key, chosen.PageCount, chosen.Start));
            using (var hidden = await Book.Open(decoder, Path.Combine(folder, ".hidden.bmp"), Cancellation))
                Assert.AreEqual((1, 0), (hidden.PageCount, hidden.Start));
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    /// <summary>One pixel, with this much blue.</summary>
    private static byte[] Bitmap(byte blue)
    {
        using var file = new MemoryStream();
        using var writer = new BinaryWriter(file);
        writer.Write("BM"u8);
        foreach (var value in (int[])[58, 0, 54, 40, 1, 1, 1 | 24 << 16, 0, 4, 0, 0, 0, 0]) writer.Write(value);
        writer.Write((byte[])[blue, 0, 0, 0]);
        return file.ToArray();
    }
}
