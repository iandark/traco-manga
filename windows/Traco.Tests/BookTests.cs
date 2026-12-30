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
                using var page = await book.Page(index, Cancellation);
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
}
