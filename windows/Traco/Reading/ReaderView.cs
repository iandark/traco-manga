using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Traco.Decoding;

namespace Traco.Reading;

internal enum ReadingMode { SinglePage, Webtoon }

/// <summary>Shows a book. Only the pages near the screen are in memory.</summary>
internal sealed partial class ReaderView : Grid, IDisposable
{
    private const double WebtoonWidth = 900;
    /// <summary>Height over width of the pages not seen yet.</summary>
    private const double UsualRatio = 1.5;

    private sealed class Page
    {
        public double Ratio = UsualRatio;
        public double Left, Top, Width, Height;
        public SpriteVisual? Visual;
        public CompositionDrawingSurface? Surface;
        public CancellationTokenSource? Loading;
        public bool HasFailed;
    }

    private readonly Book book;
    private readonly PageCanvas canvas;
    private readonly Page[] pages;
    private readonly ContainerVisual container;
    private readonly Canvas strip = new();
    private readonly ScrollViewer scroll = new()
    {
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        IsTabStop = true, UseSystemFocusVisuals = false,
    };
    private bool isDisposed;

    public ReaderView(Book book, PageCanvas canvas, Compositor compositor)
    {
        (this.book, this.canvas) = (book, canvas);
        pages = [.. Enumerable.Range(0, book.PageCount).Select(_ => new Page())];
        container = compositor.CreateContainerVisual();
        ElementCompositionPreview.SetElementChildVisual(strip, container);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Black);
        scroll.Content = strip;
        Children.Add(scroll);
        scroll.SizeChanged += (_, _) => Arrange();
        scroll.ViewChanged += (_, _) => Update();
    }

    public ReadingMode Mode { get; private set; } = ReadingMode.SinglePage;
    public int Current { get; private set; }
    /// <summary>The first page is on the screen.</summary>
    public event Action? FirstPageShown;

    public void Change(ReadingMode mode)
    {
        Mode = mode;
        Arrange();
        if (mode == ReadingMode.Webtoon) scroll.ChangeView(null, pages[Current].Top, null, disableAnimation: true);
        Update();
    }

    public void GoTo(int index)
    {
        index = Math.Clamp(index, 0, pages.Length - 1);
        if (Mode == ReadingMode.Webtoon) scroll.ChangeView(null, pages[index].Top, null);
        else
        {
            Current = index;
            Update();
        }
    }

    public void ScrollBy(double screens) => scroll.ChangeView(null, scroll.VerticalOffset + screens * scroll.ViewportHeight, null);

    /// <summary>For the measurements: a position of the strip, without animation.</summary>
    public double ScrollTo(double offset)
    {
        scroll.ChangeView(null, offset, null, disableAnimation: true);
        return scroll.ScrollableHeight;
    }

    public void TakeFocus() => scroll.Focus(FocusState.Programmatic);

    /// <summary>Gives each page its place.</summary>
    private void Arrange()
    {
        double width = scroll.ActualWidth, height = scroll.ActualHeight;
        if (width == 0 || height == 0) return;
        if (Mode == ReadingMode.SinglePage)
        {
            (strip.Width, strip.Height) = (width, height);
            foreach (var page in pages)
            {
                var pageWidth = Math.Min(width, height / page.Ratio);
                page.Height = pageWidth * page.Ratio;
                page.Top = (height - page.Height) / 2;
                (page.Left, page.Width) = ((width - pageWidth) / 2, pageWidth);
                Place(page);
            }
        }
        else
        {
            var pageWidth = Math.Min(width, WebtoonWidth);
            var top = 0.0;
            foreach (var page in pages)
            {
                page.Top = top;
                page.Height = pageWidth * page.Ratio;
                top += page.Height;
                (page.Left, page.Width) = ((width - pageWidth) / 2, pageWidth);
                Place(page);
            }
            (strip.Width, strip.Height) = (width, top);
        }
        Update();
    }

    private static void Place(Page page)
    {
        if (page.Visual is not { } visual) return;
        visual.Offset = new((float)page.Left, (float)page.Top, 0);
        visual.Size = new((float)page.Width, (float)page.Height);
    }

    /// <summary>Loads the pages near the screen, the visible ones first, and frees the others.</summary>
    private void Update()
    {
        if (isDisposed || scroll.ActualHeight == 0) return;
        int first, last;
        if (Mode == ReadingMode.SinglePage) (first, last) = (Current - 1, Current + 2);
        else
        {
            double top = scroll.VerticalOffset, height = scroll.ViewportHeight;
            Current = Math.Max(0, Array.FindLastIndex(pages, p => p.Top <= top + height / 2));
            first = Array.FindIndex(pages, p => p.Top + p.Height > top - height);
            last = Array.FindLastIndex(pages, p => p.Top < top + 3 * height);
        }
        for (var index = 0; index < pages.Length; index++)
        {
            if (index < first || index > last) Unload(pages[index]);
            else if (pages[index].Visual is { } visual) visual.IsVisible = IsShown(index);
        }
        for (var index = Current; index <= last; index++) Load(index);
        for (var index = Current - 1; index >= first; index--) Load(index);
    }

    private bool IsShown(int index) => Mode == ReadingMode.Webtoon || index == Current;

    private async void Load(int index)
    {
        if (index < 0 || index >= pages.Length) return;
        var page = pages[index];
        if (page.Visual is not null || page.Loading is not null || page.HasFailed) return;
        var loading = page.Loading = new();
        try
        {
            var surface = await Task.Run(async () =>
            {
                using var image = await book.Page(index, loading.Token);
                return canvas.Upload(image);
            }, loading.Token);
            if (loading.IsCancellationRequested)
            {
                surface.Dispose();
                return;
            }
            page.Surface = surface;
            page.Visual = canvas.Show(surface);
            page.Visual.IsVisible = IsShown(index);
            container.Children.InsertAtTop(page.Visual);
            Place(page);
            SetRatio(page, surface.SizeInt32.Height / (double)surface.SizeInt32.Width);
            if (index == Current) FirstPageShown?.Invoke();
            FirstPageShown = index == Current ? null : FirstPageShown;
        }
        catch (OperationCanceledException) { }
        catch (Exception e) when (e is DecoderException or IOException or ObjectDisposedException or System.Runtime.InteropServices.COMException)
        {
            page.HasFailed = true;
            Timing.Log($"page {index + 1} failed: {e.Message}");
        }
        finally
        {
            if (page.Loading == loading) page.Loading = null;
            loading.Dispose();
        }
    }

    /// <summary>What is on the screen stays where it is when a page above it turns out to have another height.</summary>
    private void SetRatio(Page page, double ratio)
    {
        if (page.Ratio == ratio) return;
        var before = page.Height;
        var isAbove = page.Top + page.Height <= scroll.VerticalOffset;
        page.Ratio = ratio;
        Arrange();
        if (Mode == ReadingMode.Webtoon && isAbove && page.Height != before)
            scroll.ChangeView(null, scroll.VerticalOffset + page.Height - before, null, disableAnimation: true);
    }

    private void Unload(Page page)
    {
        page.Loading?.Cancel();
        page.Loading = null;
        if (page.Visual is null) return;
        container.Children.Remove(page.Visual);
        page.Visual.Brush?.Dispose();
        page.Visual.Dispose();
        page.Surface?.Dispose();
        (page.Visual, page.Surface) = (null, null);
    }

    public void Dispose()
    {
        if (isDisposed) return;
        isDisposed = true;
        foreach (var page in pages) Unload(page);
        book.Dispose();
    }
}
