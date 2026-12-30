using Traco.Reading;
using Windows.System;

namespace Traco.Tests;

/// <summary>The reader without a window: the pages arrive at once, or when the test says so.</summary>
[TestClass]
public sealed class ReaderTests : IDisposable
{
    private sealed class Image(int width, int height, Action freed) : IPageImage
    {
        public int Width => width;
        public int Height => height;
        public void Dispose() => freed();
    }

    /// <summary>A page three screens tall in the fits that scroll, and a screen of 100.</summary>
    private sealed class FakeScreen(Reader reader) : IReaderScreen
    {
        private const double Page = 300;
        public double Offset, Content = 100;
        public int Closed;
        public double ScreenHeight => 100;
        public bool IsFullScreen { get; private set; }
        public bool IsAtEnd => Offset + ScreenHeight >= Content;
        public void ToggleFullScreen() => IsFullScreen = !IsFullScreen;
        public void Close() => Closed++;
        public void ImageArrived(int page) { }

        public void Refresh(bool isRestarting)
        {
            Content = reader.IsWebtoon ? reader.PageCount * Page : reader.Fit == PageFit.Width ? Page : ScreenHeight;
            if (isRestarting) Offset = reader.IsWebtoon ? reader.Current * Page : 0;
            if (reader.IsWebtoon) reader.Load([reader.Current], reader.Current - 1, reader.Current + 1);
        }

        public bool Scroll(double distance)
        {
            var target = Math.Clamp(Offset + distance, 0, Content - ScreenHeight);
            if (target == Offset) return false;
            Offset = target;
            if (reader.IsWebtoon)
            {
                reader.Scrolled((int)(Offset / Page));
                reader.Report();
            }
            return true;
        }
    }

    private readonly string folder = Directory.CreateTempSubdirectory("traco-tests-").FullName;
    private readonly PreferencesFile file;
    private readonly List<ReaderNotice> notices = [];
    private readonly HashSet<int> alive = [];
    private readonly HashSet<int> wide = [];
    private readonly HashSet<int> failing = [];
    /// <summary>Pages that wait for the test.</summary>
    private readonly Dictionary<int, TaskCompletionSource<IPageImage>> held = [];
    private bool isHolding;

    public ReaderTests() => file = new(Path.Combine(folder, "preferences.json"));

    public void Dispose()
    {
        file.Dispose();
        Directory.Delete(folder, recursive: true);
    }

    private (Reader Reader, FakeScreen Screen) Open(int pages = 6, int? start = null)
    {
        var reader = new Reader(new FileReading("book", start, file), pages, file, (page, _) =>
        {
            if (failing.Contains(page)) return Task.FromException<IPageImage>(new IOException());
            if (!isHolding) return Task.FromResult(Arrive(page));
            return (held[page] = new()).Task;
        });
        var screen = new FakeScreen(reader);
        reader.Screen = screen;
        reader.Noticed += notices.Add;
        reader.Refresh(isRestarting: true);
        return (reader, screen);
    }

    private IPageImage Arrive(int page)
    {
        alive.Add(page);
        return new Image(wide.Contains(page) ? 80 : 40, 60, () => alive.Remove(page));
    }

    private static string Pages(Reader reader) => string.Join('+', reader.PagesOnScreen);

    [TestMethod]
    public void KeysTurnPages()
    {
        var (reader, screen) = Open();
        foreach (var (key, page) in ((VirtualKey, int)[])[(VirtualKey.Right, 1), (VirtualKey.Space, 2), (VirtualKey.J, 3), (VirtualKey.Left, 2),
            (VirtualKey.Back, 1), (VirtualKey.End, 5), (VirtualKey.L, 5), (VirtualKey.Home, 0), (VirtualKey.A, 0)])
        {
            Assert.IsTrue(reader.Press(key));
            Assert.AreEqual(page, reader.Current, key.ToString());
        }
        CollectionAssert.AreEqual((ReaderNotice[])[ReaderNotice.EndOfFile, ReaderNotice.FirstPage], notices);
        // From right to left, the left side goes forward, but the space always does.
        reader.SetDirection(ReadingDirection.RightToLeft);
        reader.Press(VirtualKey.Left);
        reader.Press(VirtualKey.Space);
        Assert.AreEqual(2, reader.Current);
        Assert.IsFalse(reader.Press(VirtualKey.L, withControl: true));
        Assert.IsFalse(reader.Press(VirtualKey.X));
        // Out of the full screen first, and then out of the book.
        reader.Press(VirtualKey.F11);
        reader.Press(VirtualKey.Escape);
        Assert.AreEqual((false, 0), (screen.IsFullScreen, screen.Closed));
        reader.Press(VirtualKey.Escape);
        Assert.AreEqual(1, screen.Closed);
    }

    [TestMethod]
    public void PairsAndWidePages()
    {
        file.Values.Mode = ReadingMode.Double;
        wide.Add(3);
        var (reader, _) = Open();
        var seen = new List<string> { Pages(reader) };
        for (var turn = 0; turn < 3; turn++)
        {
            reader.Next();
            seen.Add(Pages(reader));
        }
        Assert.AreEqual("0 1+2 3 4+5", string.Join(' ', seen));
        for (var turn = 0; turn < 3; turn++) reader.Previous();
        Assert.AreEqual("0", Pages(reader));
    }

    /// <summary>Alone until its neighbor is known to be narrow, so that a wide one is not hidden.</summary>
    [TestMethod]
    public void ASecondPageAppearsWhenItArrives()
    {
        file.Values.Mode = ReadingMode.Double;
        isHolding = true;
        var (reader, _) = Open(start: 1);
        Assert.IsTrue(reader.IsLoading);
        held[1].SetResult(Arrive(1));
        Assert.AreEqual("1", Pages(reader));
        Assert.IsFalse(reader.IsLoading);
        held[2].SetResult(Arrive(2));
        Assert.AreEqual("1+2", Pages(reader));
    }

    [TestMethod]
    public void PageAndPreferencesAreRemembered()
    {
        var (reader, _) = Open();
        reader.GoTo(4);
        reader.SetFit(PageFit.Width);
        reader.Dispose();
        (reader, _) = Open();
        Assert.AreEqual((4, PageFit.Width), (reader.Current, reader.Fit));
        Assert.AreEqual(2, Open(start: 2).Reader.Current);
        // The file has fewer pages now.
        Assert.AreEqual(1, Open(pages: 2).Reader.Current);
    }

    /// <summary>A page taller than the screen scrolls to its end before turning, and the next starts at the top.</summary>
    [TestMethod]
    public void TallPagesScrollFirst()
    {
        file.Values.Fit = PageFit.Width;
        var (reader, screen) = Open();
        foreach (var expected in ((int, double)[])[(0, 85), (0, 170), (0, 200), (1, 0)])
        {
            reader.Press(VirtualKey.Space);
            Assert.AreEqual(expected, (reader.Current, screen.Offset));
        }
    }

    [TestMethod]
    public void ImagesFarFromThePageAreFreed()
    {
        var (reader, _) = Open(pages: 30);
        reader.GoTo(20);
        CollectionAssert.AreEquivalent((int[])[19, 20, 21, 22], reader.Images.Keys.ToArray());
        CollectionAssert.AreEquivalent(reader.Images.Keys.ToArray(), alive.ToArray());
        reader.Dispose();
        Assert.IsEmpty(alive);
    }

    /// <summary>What was asked for a page that is no longer near arrives late: it is freed, and nothing shows it.</summary>
    [TestMethod]
    public void ALateImageIsFreed()
    {
        isHolding = true;
        var (reader, _) = Open(pages: 30);
        var late = held[0];
        reader.GoTo(20);
        late.SetResult(Arrive(0));
        Assert.IsEmpty(reader.Images);
        Assert.IsEmpty(alive);
        reader.Dispose();
        held[20].SetResult(Arrive(20));
        Assert.IsEmpty(alive);
    }

    /// <summary>Shown larger, the image is loaded again, and the one that there is stays until then, or if it fails.</summary>
    [TestMethod]
    public void ARenewedImageReplacesTheOther()
    {
        var (reader, _) = Open(pages: 30);
        var first = reader.Images[0];
        isHolding = true;
        reader.Renew(0);
        reader.Renew(0);
        Assert.AreSame(first, reader.Images[0]);
        held[0].SetException(new IOException());
        Assert.AreSame(first, reader.Images[0]);
        Assert.IsNull(reader.Failure);
        reader.Renew(0);
        held[0].SetResult(Arrive(0));
        Assert.AreNotSame(first, reader.Images[0]);
        // Not one that is not there.
        reader.Renew(25);
        Assert.IsFalse(held.ContainsKey(25));
    }

    [TestMethod]
    public void AFailedPageIsTriedAgainOnComingBack()
    {
        failing.Add(0);
        var (reader, _) = Open(pages: 30);
        Assert.IsInstanceOfType<IOException>(reader.Failure);
        Assert.IsFalse(reader.IsLoading);
        failing.Clear();
        reader.GoTo(20);
        reader.GoTo(0);
        Assert.IsNull(reader.Failure);
        Assert.IsTrue(reader.Images.ContainsKey(0));
    }

    [TestMethod]
    public void TheWebtoonScrollsAndZooms()
    {
        var (reader, screen) = Open();
        reader.GoTo(3);
        Assert.IsFalse(reader.Press((VirtualKey)0xBB, withControl: true));
        reader.SetMode(ReadingMode.Webtoon);
        Assert.AreEqual((3, 900.0), (reader.Current, screen.Offset));
        for (var press = 0; press < 3; press++) reader.Press(VirtualKey.Down);
        Assert.AreEqual((4, 1260.0), (reader.Current, screen.Offset));
        Assert.IsTrue(reader.Press((VirtualKey)0xBB, withControl: true));
        Assert.AreEqual(840, reader.WebtoonWidth);
        reader.Press(VirtualKey.End);
        reader.Press(VirtualKey.PageDown);
        reader.Press(VirtualKey.PageDown);
        reader.Press(VirtualKey.PageDown);
        reader.Press(VirtualKey.PageDown);
        CollectionAssert.AreEqual((ReaderNotice[])[ReaderNotice.WebtoonWidth, ReaderNotice.EndOfFile], notices);
        reader.SetMode(ReadingMode.Single);
        Assert.AreEqual(5, reader.Current);
    }
}
