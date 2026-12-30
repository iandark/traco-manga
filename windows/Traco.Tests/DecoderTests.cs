using System.Diagnostics;
using Microsoft.Win32.SafeHandles;
using Traco.Decoding;

namespace Traco.Tests;

[TestClass]
public sealed class DecoderTests : IDisposable
{
    private readonly Decoder decoder = new(Files.Program);

    public TestContext TestContext { get; set; } = null!;
    private CancellationToken Cancellation => TestContext.CancellationToken;

    public void Dispose() => decoder.Dispose();

    /// <summary>The screens know how to show this error, and no other.</summary>
    [TestMethod]
    public async Task ADecoderThatDoesNotStartIsAnErrorOfTheFile()
    {
        using var missing = new Decoder(Files.Program + ".missing");
        using var file = Files.Open("order.cbz");
        using var pages = Files.Temporary();
        var error = await Assert.ThrowsExactlyAsync<DecoderException>(() => missing.Extract(file, pages, Cancellation));
        Assert.AreEqual(DecoderError.Stopped, error.Error);
    }

    /// <summary>The first four colors of the archives, in the order of reading: the path outside, 3/2, 3/10 and 10/1.</summary>
    [TestMethod]
    [DataRow("order.cbz", "ffff00 ff0000 00ff00 0000ff")]
    [DataRow("really-a-zip.cbr", "ffff00 ff0000 00ff00 0000ff")]
    [DataRow("order.cbt", "ffff00 ff0000 00ff00 0000ff")]
    [DataRow("order.cb7", "ff0000 00ff00 0000ff")]
    [DataRow("sample.cbr", "0080ff")]
    [DataRow("sample.cbz", "ff00ff ff8000")]
    public async Task ArchivesGiveTheirPagesInOrder(string name, string colors)
    {
        using var file = Files.Open(name);
        using var pages = Files.Temporary();
        var extents = await decoder.Extract(file, pages, Cancellation);
        var found = new List<string>();
        foreach (var extent in extents)
        {
            using var image = await decoder.Image(pages, extent, Target.Page, Cancellation);
            found.Add(Files.Color(image));
        }
        Assert.AreEqual(colors, string.Join(' ', found));
    }

    [TestMethod]
    [DataRow("truncated.cbz", DecoderError.Damaged)]
    [DataRow("empty.cbz", DecoderError.Empty)]
    [DataRow("no-images.cbz", DecoderError.Empty)]
    [DataRow("password.cbz", DecoderError.Password)]
    [DataRow("bomb.cbz", DecoderError.TooLargeExtracted)]
    [DataRow("damaged.pdf", DecoderError.UnrecognizedFormat)]
    public async Task BadArchivesAreRefused(string name, DecoderError error)
    {
        using var file = Files.Open(name);
        using var pages = Files.Temporary();
        await Refused(error, decoder.Extract(file, pages, Cancellation));
    }

    [TestMethod]
    public async Task ABadPageDoesNotAffectTheOthers()
    {
        using var file = Files.Open("bad-page.cbz");
        using var pages = Files.Temporary();
        var extents = await decoder.Extract(file, pages, Cancellation);
        await Refused(DecoderError.TooLarge, decoder.Image(pages, extents[1], Target.Page, Cancellation));
        using var last = await decoder.Image(pages, extents[2], Target.Page, Cancellation);
        Assert.AreEqual("00ff00", Files.Color(last));
    }

    [TestMethod]
    public async Task PdfPagesAreDrawnToFit()
    {
        using var file = Files.Open("large-image.pdf");
        Assert.AreEqual(1, await decoder.OpenPdf(file, Cancellation));
        using var page = await decoder.PdfPage(file, 0, Target.Page, Cancellation);
        Assert.AreEqual((1800, 2700), (page.Width, page.Height));
        Assert.AreEqual("00ff00", Files.Color(page));
        await Refused(DecoderError.NoPage, decoder.PdfPage(file, 1, Target.Page, Cancellation));
    }

    /// <summary>The pages of PDF_PAGES in release_test.py: two bombs, and a page after them that still opens.</summary>
    [TestMethod]
    public async Task EveryKindOfPdfPageIsDrawn()
    {
        using var file = Files.Open("sample.pdf");
        var found = new List<string>();
        var count = await decoder.OpenPdf(file, Cancellation);
        for (var index = 0; index < count; index++)
        {
            try
            {
                using var page = await decoder.PdfPage(file, index, Target.Page, Cancellation);
                found.Add(Files.Color(page));
            }
            catch (DecoderException e) { found.Add(e.Error.ToString()); }
        }
        Assert.AreEqual("ff00ff ed1d24 0000ff 00ff00 00ffff Stopped Stopped ffff00", string.Join(' ', found));
    }

    [TestMethod]
    public async Task ADamagedPdfIsRefused()
    {
        using var file = Files.Open("damaged.pdf");
        await Refused(DecoderError.Damaged, decoder.OpenPdf(file, Cancellation));
    }

    /// <summary>A few kilobytes that ask for gigabytes: the page fails, the next document opens.</summary>
    [TestMethod]
    [DataRow("bomb-lying-size.pdf")]
    [DataRow("bomb-in-mask.pdf")]
    public async Task ABombStaysWithinTheMemoryLimit(string name)
    {
        using var file = Files.Open(name);
        try { (await decoder.PdfPage(file, 0, Target.Page, Cancellation)).Dispose(); }
        catch (DecoderException e) { TestContext.WriteLine($"{name}: {e.Error}"); }
        using var good = Files.Open("large-image.pdf");
        using var page = await decoder.PdfPage(good, 0, Target.Page, Cancellation);
        Assert.AreEqual("00ff00", Files.Color(page));
    }

    [TestMethod]
    public async Task CancelingEndsASlowPageAtOnce()
    {
        using var file = Files.Open("slow.pdf");
        await decoder.OpenPdf(file, Cancellation);
        using var cancel = new CancellationTokenSource(300);
        var watch = Stopwatch.StartNew();
        await Assert.ThrowsAsync<OperationCanceledException>(() => decoder.PdfPage(file, 0, Target.Page, cancel.Token));
        Assert.IsLessThan(2000, watch.ElapsedMilliseconds);
        using var good = Files.Open("large-image.pdf");
        (await decoder.PdfPage(good, 0, Target.Page, Cancellation)).Dispose();
    }

    [TestMethod]
    public async Task ASlowPageEndsByItself()
    {
        using var file = Files.Open("slow.pdf");
        using var impatient = new Decoder(Files.Program, TimeSpan.FromSeconds(1));
        await Refused(DecoderError.TooSlow, impatient.PdfPage(file, 0, Target.Page, Cancellation));
    }

    [TestMethod]
    public async Task ImagesAreReducedToCover()
    {
        using var file = Files.Open("order.cbz");
        using var pages = Files.Temporary();
        var extents = await decoder.Extract(file, pages, Cancellation);
        using var cover = await decoder.Image(pages, extents[0], new(30, 30, Cover: true), Cancellation);
        Assert.AreEqual((30, 45), (cover.Width, cover.Height));
    }

    private static async Task Refused<T>(DecoderError error, Task<T> request) =>
        Assert.AreEqual(error, (await Assert.ThrowsExactlyAsync<DecoderException>(() => request)).Error);
}
