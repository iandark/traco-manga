using Traco.Decoding;
using Traco.Reading;

namespace Traco.Tests;

/// <summary>The same cases as in linux/src/book.rs, linux/src/reader.rs and the macOS app.</summary>
[TestClass]
public sealed class PageRulesTests
{
    private static readonly Area Screen = new(1000, 800);
    private static readonly Area Tall = new(1000, 2000);

    [TestMethod]
    public void NaturalOrder()
    {
        string[] names = ["p10.jpg", "p2.jpg", "P1.jpg", "p02b.jpg", "cap 3.png", "cap 10.png"];
        Array.Sort(names, PageNames.Compare);
        CollectionAssert.AreEqual((string[])["cap 3.png", "cap 10.png", "P1.jpg", "p2.jpg", "p02b.jpg", "p10.jpg"], names);
        Assert.AreEqual(0, PageNames.Compare("page 007.jpg", "PAGE 7.JPG"));
        Assert.IsLessThan(0, PageNames.Compare("99999999999999999999.jpg", "100000000000000000000.jpg"));
    }

    [TestMethod]
    public void OnlyVisibleImagesArePages()
    {
        Assert.IsTrue(PageNames.IsPage("P1.JPEG"));
        foreach (var name in (string[])["._p1.jpg", "ComicInfo.xml", "png"]) Assert.IsFalse(PageNames.IsPage(name), name);
    }

    [TestMethod]
    public void DoublePagePairs()
    {
        var flow = new PageFlow(6, true, page => page == 3 ? PageShape.Wide : PageShape.Narrow);
        // Cover alone, 1+2 together, 2 cannot pair with wide 3, 3 is wide, 4+5, 5 is last.
        CollectionAssert.AreEqual((bool[])[false, true, false, false, true, false], Enumerable.Range(0, 6).Select(flow.PairsWithNext).ToArray());
    }

    /// <summary>Whatever is known of each page (3 states, 1 to 7 pages), none is skipped in either direction.</summary>
    [TestMethod]
    [DataRow(false)]
    [DataRow(true)]
    public void EveryPageIsShown(bool isDouble)
    {
        for (var count = 1; count <= 7; count++)
        {
            for (var combination = 0; combination < (int)Math.Pow(3, count); combination++)
            {
                var states = combination;
                var flow = new PageFlow(count, isDouble, page => (PageShape)(states / (int)Math.Pow(3, page) % 3));
                Assert.AreEqual(count, Seen(0, flow.Next), $"forward, {count} pages, {combination}");
                Assert.AreEqual(count, Seen(count - 1, flow.Previous), $"back, {count} pages, {combination}");

                int Seen(int first, Func<int, int?> move)
                {
                    var seen = new HashSet<int>();
                    for (int? page = first; page is { } current; page = move(current))
                    {
                        seen.Add(current);
                        if (flow.PairsWithNext(current)) seen.Add(current + 1);
                    }
                    return seen.Count;
                }
            }
        }
    }

    [TestMethod]
    public void FitPage()
    {
        var (content, one) = PageLayout.Place([Tall], PageFit.Page, Screen, 2);
        Assert.AreEqual(Screen, content);
        CollectionAssert.AreEqual((Frame[])[new(300, 0, 400, 800)], one);
        // Two touch at the center.
        CollectionAssert.AreEqual((Frame[])[new(100, 0, 400, 800), new(500, 0, 400, 800)], PageLayout.Place([Tall, Tall], PageFit.Page, Screen, 2).Pages);
        CollectionAssert.AreEqual((Frame[])[new(0, 150, 1000, 500)], PageLayout.Place([new Area(2000, 1000)], PageFit.Page, Screen, 2).Pages);
    }

    [TestMethod]
    public void OtherFits()
    {
        Assert.AreEqual(new(1000, 2000), PageLayout.Place([Tall], PageFit.Width, Screen, 2).Content);
        Assert.AreEqual(new(1000, 1000), PageLayout.Place([Tall, Tall], PageFit.Width, Screen, 2).Content);
        Assert.AreEqual(new Frame(300, 0, 400, 800), PageLayout.Place([Tall], PageFit.Height, Screen, 2).Pages[0]);
        // A pixel of the image is a pixel of the screen; smaller than the screen, it is centered.
        Assert.AreEqual(new Frame(250, 0, 500, 1000), PageLayout.Place([Tall], PageFit.Original, Screen, 2).Pages[0]);
        Assert.AreEqual(800, PageLayout.Place([null], PageFit.Original, Screen, 2).Pages[0].Height);
    }

    [TestMethod]
    public void PagesAreReducedToTheScreen()
    {
        Assert.AreEqual(new Target(1500, 1200), PageLayout.TargetOf(PageFit.Page, Screen, 1.5));
        Assert.AreEqual(new Target(1500, Target.Page.Height), PageLayout.TargetOf(PageFit.Width, Screen, 1.5));
        Assert.AreEqual(new Target(Target.Page.Width, 1200), PageLayout.TargetOf(PageFit.Height, Screen, 1.5));
        Assert.AreEqual(Target.Page, PageLayout.TargetOf(PageFit.Original, Screen, 1.5));
        Assert.AreEqual(new Target(Target.Page.Width, 1600), PageLayout.TargetOf(PageFit.Page, Screen, 2));
        Assert.AreEqual(new Target(1140, Target.Page.Height), PageLayout.TargetOfStrip(760, 1.5));
    }

    [TestMethod]
    public void TheStripKeepsThePlace()
    {
        var strip = new Strip(4);
        strip.SetWidth(100);
        Assert.AreEqual(600, strip.Height);
        var place = strip.PositionAt(375);
        Assert.AreEqual(new(2, 0.5), place);
        // Other heights above, and another width: the same part of the same page.
        Assert.IsTrue(strip.SetRatio(0, 5));
        Assert.IsFalse(strip.SetRatio(0, 5));
        Assert.AreEqual(725, strip.TopOf(place));
        strip.SetWidth(200);
        Assert.AreEqual(1450, strip.TopOf(place));
    }

    [TestMethod]
    public void CurrentPageOfTheStrip()
    {
        var strip = new Strip(4);
        strip.SetWidth(100);
        Assert.AreEqual(0, strip.CurrentAt(0, 200));
        Assert.AreEqual(0, strip.CurrentAt(89, 200));
        Assert.AreEqual(1, strip.CurrentAt(90, 200));
        Assert.AreEqual(3, strip.CurrentAt(400, 200));   // The end.
        Assert.AreEqual((0, 1, 3), (strip.PageAt(-50), strip.PageAt(150), strip.PageAt(1000)));
    }

    [TestMethod]
    public void AMouseTurnsAtEachStepButNotTooFast()
    {
        var wheel = new WheelTurns();
        Assert.IsTrue(wheel.Turns(-120, At(0)));
        Assert.IsFalse(wheel.Turns(-120, At(50)));
        Assert.IsTrue(wheel.Turns(-120, At(200)));
        Assert.IsTrue(wheel.Turns(120, At(1000)));
    }

    [TestMethod]
    public void AGestureOfATouchpadTurnsOnePage()
    {
        var wheel = new WheelTurns();
        Assert.AreEqual(1, Enumerable.Range(0, 100).Count(step => wheel.Turns(-13, At(step * 10))));
        Assert.AreEqual(1, Enumerable.Range(0, 100).Count(step => wheel.Turns(-13, At(2000 + step * 10))));
        // One that scrolled to the edge of the page does not turn it; the next one does.
        wheel.Scrolled(At(4000));
        Assert.AreEqual(0, Enumerable.Range(1, 50).Count(step => wheel.Turns(-13, At(4000 + step * 10))));
        Assert.AreEqual(1, Enumerable.Range(0, 50).Count(step => wheel.Turns(-13, At(6000 + step * 10))));
    }

    private static TimeSpan At(int milliseconds) => TimeSpan.FromMilliseconds(milliseconds);
}
