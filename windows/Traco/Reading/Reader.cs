using Windows.System;

namespace Traco.Reading;

/// <summary>A page that can be shown.</summary>
public interface IPageImage : IDisposable
{
    int Width { get; }
    int Height { get; }
}

/// <summary>What shows the pages, and the window around it.</summary>
public interface IReaderScreen
{
    /// <summary>A page was chosen, or a preference changed.</summary>
    /// <param name="isRestarting">Shows the page from its start.</param>
    void Refresh(bool isRestarting);
    void ImageArrived(int page);
    /// <summary>Scrolls down, or up if negative; false when already at the edge.</summary>
    bool Scroll(double distance);
    /// <summary>In the webtoon: the last page is on the screen, with its image.</summary>
    bool IsAtEnd { get; }
    double ScreenHeight { get; }
    bool IsFullScreen { get; }
    void ToggleFullScreen();
    void Close();
}

public enum ReaderNotice { EndOfFile, FirstPage, NoNextChapter, FirstChapter, WebtoonWidth }

/// <summary>
/// An open book: page, preferences and images near the page. The behavior is that of linux/src/reader.rs. It belongs to the thread
/// of the window.
/// </summary>
public sealed class Reader : IDisposable
{
    private const double LineHeight = 120;
    private const double ZoomStep = 80;

    private readonly Func<int, CancellationToken, Task<IPageImage>> loadPage;
    private readonly PreferencesFile file;
    private readonly IReading reading;
    private readonly PageShape[] shapes;
    private readonly Dictionary<int, IPageImage> images = [];
    private readonly Dictionary<int, Exception> failures = [];
    private readonly Dictionary<int, CancellationTokenSource> loading = [];
    private bool isDisposed;

    public Reader(IReading reading, int pageCount, PreferencesFile file, Func<int, CancellationToken, Task<IPageImage>> loadPage)
    {
        (this.reading, this.file, this.loadPage) = (reading, file, loadPage);
        PageCount = pageCount;
        shapes = new PageShape[pageCount];
        Current = Math.Clamp(reading.FirstPage, 0, pageCount - 1);
    }

    private Preferences Preferences => file.Values;

    /// <summary>Set before the reader is used.</summary>
    public IReaderScreen Screen { get; set; } = null!;
    public int PageCount { get; }
    public int Current { get; private set; }
    /// <summary>Pages on the screen in the paged modes: 1 or 2.</summary>
    public int Shown { get; private set; } = 1;
    public IReadOnlyDictionary<int, IPageImage> Images => images;

    public ReadingMode Mode => reading.Mode;
    public ReadingDirection Direction => reading.Direction;
    public PageFit Fit => Preferences.Fit;
    public double WebtoonWidth => Preferences.WebtoonWidth;
    public bool IsWebtoon => Mode == ReadingMode.Webtoon;
    public bool IsRightToLeft => !IsWebtoon && Direction == ReadingDirection.RightToLeft;

    /// <summary>The page, what it is loading or a preference.</summary>
    public event Action? Changed;
    public event Action<ReaderNotice>? Noticed;

    /// <summary>Frees everything. The reader is not used afterwards.</summary>
    public void Dispose()
    {
        isDisposed = true;
        reading.End();
        Forget(_ => true);
    }

    // Images

    /// <summary>The pages on the screen, in reading order.</summary>
    public IEnumerable<int> PagesOnScreen => Enumerable.Range(Current, IsWebtoon ? 1 : Shown);
    public bool IsLoading => PagesOnScreen.Any(page => !images.ContainsKey(page) && !failures.ContainsKey(page));
    public Exception? Failure => PagesOnScreen.Select(page => failures.GetValueOrDefault(page)).FirstOrDefault(failure => failure is not null);

    /// <summary>Loads these pages, the first ones first, and forgets the ones out of the range that is kept.</summary>
    public void Load(IEnumerable<int> pages, int firstKept, int lastKept)
    {
        Forget(page => page < firstKept || page > lastKept);
        foreach (var page in pages)
            if (!images.ContainsKey(page) && !loading.ContainsKey(page) && !failures.ContainsKey(page)) Load(page);
    }

    /// <summary>Loads again an image that is shown in another size than it was loaded for. Until the new one arrives, it stays.</summary>
    public void Renew(int page)
    {
        if (images.ContainsKey(page) && !loading.ContainsKey(page)) Load(page);
    }

    /// <summary>The images were lost, as when the graphics card restarts.</summary>
    public void Reload()
    {
        Forget(_ => true);
        Refresh(isRestarting: false);
    }

    private async void Load(int page)
    {
        var cancellation = loading[page] = new();
        try
        {
            var image = await loadPage(page, cancellation.Token);
            if (cancellation.IsCancellationRequested)
            {
                image.Dispose();
                return;
            }
            if (images.Remove(page, out var old)) old.Dispose();
            images[page] = image;
            shapes[page] = image.Width > image.Height ? PageShape.Wide : PageShape.Narrow;
        }
        // Whatever it is, the reader shows it in the place of the page.
        catch (Exception e)
        {
            if (cancellation.IsCancellationRequested) return;
            // The one that there is goes on.
            if (images.ContainsKey(page))
            {
                loading.Remove(page);
                return;
            }
            failures[page] = e;
        }
        finally { cancellation.Dispose(); }
        loading.Remove(page);
        if (!IsWebtoon && (page == Current || page == Current + 1)) ShowPaged();
        Screen.ImageArrived(page);
        Changed?.Invoke();
    }

    private void Forget(Func<int, bool> isForgotten)
    {
        foreach (var page in loading.Keys.Where(isForgotten).ToArray())
        {
            loading.Remove(page, out var cancellation);
            cancellation!.Cancel();
        }
        foreach (var page in images.Keys.Where(isForgotten).ToArray())
        {
            images.Remove(page, out var image);
            image!.Dispose();
        }
        // Forgotten too, so that coming back to the page tries again.
        foreach (var page in failures.Keys.Where(isForgotten).ToArray()) failures.Remove(page);
    }

    // Paged modes

    private PageFlow Flow => new(PageCount, Mode == ReadingMode.Double, page => shapes[page]);

    /// <summary>Decides whether the page has a pair and loads the pages around: two screens ahead, and one behind.</summary>
    private void ShowPaged()
    {
        Shown = Flow.PairsWithNext(Current) ? 2 : 1;
        var screen = Mode == ReadingMode.Double ? 2 : 1;
        int first = Math.Max(0, Current - screen), last = Math.Min(Current + 3 * screen - 1, PageCount - 1);
        Report();
        Load([.. Enumerable.Range(Current, last - Current + 1), .. Enumerable.Range(first, Current - first).Reverse()], first - 1, last + 1);
    }

    /// <summary>Tells what is on the screen. A page still loading, or that failed, does not finish a chapter.</summary>
    public void Report() => reading.Shows(Current,
        IsWebtoon ? Screen.IsAtEnd : Current + Shown == PageCount && PagesOnScreen.All(images.ContainsKey));

    // Navigation

    public void Next()
    {
        if (IsWebtoon)
        {
            if (!Screen.Scroll(Screenful)) GoForward();
        }
        else if (Flow.Next(Current) is { } page) GoTo(page);
        else GoForward();
    }

    public void Previous()
    {
        if (IsWebtoon)
        {
            if (!Screen.Scroll(-Screenful)) GoBack();
        }
        else if (Flow.Previous(Current) is { } page) GoTo(page);
        else GoBack();
    }

    private void GoForward()
    {
        if (reading.HasChapters) NextChapter(); else Noticed?.Invoke(ReaderNotice.EndOfFile);
    }

    /// <summary>To the last page of the previous chapter, where the reading of it ended.</summary>
    private void GoBack()
    {
        if (reading.HasChapters) PreviousChapter(fromEnd: true); else Noticed?.Invoke(ReaderNotice.FirstPage);
    }

    public void NextChapter()
    {
        if (!reading.Go(1, fromEnd: false)) Noticed?.Invoke(ReaderNotice.NoNextChapter);
    }

    public void PreviousChapter(bool fromEnd = false)
    {
        if (!reading.Go(-1, fromEnd)) Noticed?.Invoke(ReaderNotice.FirstChapter);
    }

    /// <summary>Left side, by key, click or gesture: goes forward when reading from right to left.</summary>
    public void Left() => Turn(isForward: IsRightToLeft);
    public void Right() => Turn(isForward: !IsRightToLeft);

    private void Turn(bool isForward)
    {
        if (isForward) Next(); else Previous();
    }

    public void GoTo(int page)
    {
        page = Math.Clamp(page, 0, PageCount - 1);
        if (page == Current) return;
        Current = page;
        Refresh(isRestarting: true);
    }

    /// <summary>The webtoon was scrolled to another page.</summary>
    public void Scrolled(int page)
    {
        if (page == Current) return;
        Current = page;
        Changed?.Invoke();
    }

    private double Screenful => Screen.ScreenHeight * 0.85;

    /// <summary>Down or up the page, and to the next one after its edge. The webtoon only scrolls.</summary>
    private void Move(double distance)
    {
        if (Screen.Scroll(distance) || IsWebtoon) return;
        Turn(isForward: distance > 0);
    }

    /// <summary>Shows everything again. The first call shows the book.</summary>
    public void Refresh(bool isRestarting)
    {
        if (isDisposed) return;
        if (!IsWebtoon) ShowPaged();
        Screen.Refresh(isRestarting);
        Changed?.Invoke();
    }

    // Preferences

    public void SetMode(ReadingMode mode)
    {
        if (mode == Mode) return;
        reading.Mode = mode;
        SaveAndRefresh(isRestarting: true);
    }

    public void SetDirection(ReadingDirection direction)
    {
        if (direction == Direction) return;
        reading.Direction = direction;
        SaveAndRefresh(isRestarting: true);
    }

    public void SetFit(PageFit fit)
    {
        if (fit == Fit) return;
        Preferences.Fit = fit;
        SaveAndRefresh(isRestarting: true);
    }

    /// <summary>Makes the webtoon wider, or narrower if negative.</summary>
    public void Zoom(double steps)
    {
        if (!IsWebtoon) return;
        Preferences.WebtoonWidth += steps * ZoomStep;
        SaveAndRefresh(isRestarting: false);
        Noticed?.Invoke(ReaderNotice.WebtoonWidth);
    }

    private void SaveAndRefresh(bool isRestarting)
    {
        file.Save();
        Refresh(isRestarting);
    }

    private static T After<T>(T value) where T : struct, Enum
    {
        var values = Enum.GetValues<T>();
        return values[(Array.IndexOf(values, value) + 1) % values.Length];
    }

    // Keyboard

    /// <summary>The keys of the Linux app. False if the key is not one of them.</summary>
    public bool Press(VirtualKey key, bool withControl = false)
    {
        // The ones of the main keyboard have no names.
        const VirtualKey plus = (VirtualKey)0xBB, minus = (VirtualKey)0xBD, openBracket = (VirtualKey)0xDB, closeBracket = (VirtualKey)0xDD;
        if (withControl)
        {
            switch (key)
            {
                case plus or VirtualKey.Add when IsWebtoon: Zoom(1); break;
                case minus or VirtualKey.Subtract when IsWebtoon: Zoom(-1); break;
                default: return false;
            }
            return true;
        }
        switch (key)
        {
            case VirtualKey.Left or VirtualKey.H or VirtualKey.A: Left(); break;
            case VirtualKey.Right or VirtualKey.L or VirtualKey.D: Right(); break;
            case VirtualKey.Down or VirtualKey.J or VirtualKey.S: Move(LineHeight); break;
            case VirtualKey.Up or VirtualKey.K or VirtualKey.W: Move(-LineHeight); break;
            case VirtualKey.Space or VirtualKey.PageDown:
                if (IsWebtoon) Next(); else Move(Screenful);
                break;
            case VirtualKey.Back or VirtualKey.PageUp:
                if (IsWebtoon) Previous(); else Move(-Screenful);
                break;
            case VirtualKey.Home: GoTo(0); break;
            case VirtualKey.End: GoTo(PageCount - 1); break;
            case VirtualKey.M: SetMode(After(Mode)); break;
            case VirtualKey.Z when !IsWebtoon: SetFit(After(Fit)); break;
            case closeBracket or VirtualKey.N when reading.HasChapters: NextChapter(); break;
            case openBracket or VirtualKey.P when reading.HasChapters: PreviousChapter(); break;
            case VirtualKey.F or VirtualKey.F11: Screen.ToggleFullScreen(); break;
            case VirtualKey.Escape:
                if (Screen.IsFullScreen) Screen.ToggleFullScreen(); else Screen.Close();
                break;
            default: return false;
        }
        return true;
    }
}
