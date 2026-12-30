using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.System;
using Windows.UI.Core;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Traco.Reading;

/// <summary>Shows a book, with the bars over it. What it does with the keys and the preferences is in <see cref="Reader"/>.</summary>
internal sealed partial class ReaderView : UserControl, IReaderScreen, IDisposable
{
    private static readonly TimeSpan BarTime = TimeSpan.FromSeconds(2.5);
    /// <summary>A page that takes less than this to arrive does not make the ring blink.</summary>
    private static readonly TimeSpan RingDelay = TimeSpan.FromMilliseconds(250);
    private const double SwipeDistance = 40;

    private readonly Reader reader;
    private readonly Book book;
    private readonly PageCanvas canvas;
    private readonly ContainerVisual container;
    private readonly Dictionary<int, (SpriteVisual Visual, PageSurface Image)> visuals = [];
    private readonly Strip strip;
    private readonly WheelTurns wheel = new();
    private readonly DispatcherQueueTimer barTimer, ringTimer, noticeTimer;

    /// <summary>What stays at the top of the screen when heights or the width of the webtoon change.</summary>
    private StripPosition position;
    /// <summary>Where the screen is, also before Windows tells.</summary>
    private double offset;
    /// <summary>Where a smooth scroll is going.</summary>
    private double? scrollTarget;
    /// <summary>The next move of the scroll comes from here, to keep the position. Not the doing of who reads.</summary>
    private bool isPlacing;
    /// <summary>The page is shown from its start until scrolled, also when its size becomes known.</summary>
    private bool isAtStart = true;
    private Area placedScreen;
    private Point lastPointer;
    private bool isPointerOverBar, isCursorHidden, isFullScreen, isDisposed;
    /// <summary>The slider moves because of the page, and not the other way around. Also while it is being created.</summary>
    private bool isUpdating = true;
    private int announcedPage;

    public ReaderView(Book book, IReading reading, PageCanvas canvas, PreferencesFile preferences)
    {
        (this.book, this.canvas) = (book, canvas);
        reader = new(reading, book.PageCount, preferences, Load) { Screen = this };
        strip = new(book.PageCount);
        InitializeComponent();
        container = ElementCompositionPreview.GetElementVisual(Pages).Compositor.CreateContainerVisual();
        ElementCompositionPreview.SetElementChildVisual(Pages, container);
        TitleText.Text = book.Title;
        CountText.Text = Strings.Format(book.PageCount == 1 ? "OnePage" : "Pages", book.PageCount);
        PageSlider.Maximum = book.PageCount;
        PageSlider.Visibility = book.PageCount > 1 ? Visibility.Visible : Visibility.Collapsed;
        PreviousButton.Visibility = NextButton.Visibility = reading.HasChapters ? Visibility.Visible : Visibility.Collapsed;
        announcedPage = reader.Current;
        barTimer = CreateTimer(BarTime, HideBars);
        ringTimer = CreateTimer(RingDelay, () => ShowRing(reader.IsLoading));
        noticeTimer = CreateTimer(BarTime, () => NoticeBox.Opacity = 0);
        reader.Changed += Update;
        reader.Noticed += Notice;
        canvas.Lost += CanvasWasLost;
        Loaded += (_, _) =>
        {
            ScrollArea.Focus(FocusState.Programmatic);
            ShowBars();
        };
    }

    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;
    public bool AreBarsShown { get; private set; } = true;
    public event Action? BarsChanged;
    public event Action? Closed;
    public event Action? FullScreenToggled;
    public event Action? FirstPageShown;

    /// <summary>The buttons of the window take this much of the bar.</summary>
    public void SetCaptionWidth(double width) => CaptionColumn.Width = new(width);

    public void Dispose()
    {
        if (isDisposed) return;
        isDisposed = true;
        foreach (var timer in (DispatcherQueueTimer[])[barTimer, ringTimer, noticeTimer]) timer.Stop();
        canvas.Lost -= CanvasWasLost;
        SetCursorHidden(false);
        Show([]);
        reader.Dispose();
        book.Dispose();
    }

    private DispatcherQueueTimer CreateTimer(TimeSpan interval, Action action)
    {
        var timer = DispatcherQueue.CreateTimer();
        (timer.Interval, timer.IsRepeating) = (interval, false);
        timer.Tick += (_, _) => action();
        return timer;
    }

    private Task<IPageImage> Load(int page, CancellationToken cancellation)
    {
        var target = reader.IsWebtoon ? PageLayout.TargetOfStrip(strip.Width, PixelScale) : PageLayout.TargetOf(reader.Fit, placedScreen, PixelScale);
        return Task.Run<IPageImage>(async () =>
        {
            using var image = await book.Page(page, target, cancellation);
            try { return canvas.Upload(image, target); }
            catch (Exception) when (canvas.Recover()) { return canvas.Upload(image, target); }
        }, cancellation);
    }

    /// <summary>Pixels of the screen for each unit of the layout.</summary>
    private double PixelScale => XamlRoot?.RasterizationScale ?? 1;

    private void CanvasWasLost() => DispatcherQueue.TryEnqueue(() =>
    {
        if (!isDisposed) reader.Reload();
    });

    // What the reader asks

    public double ScreenHeight => ScrollArea.ActualHeight;

    public bool IsFullScreen
    {
        get => isFullScreen;
        set
        {
            isFullScreen = value;
            FullScreenButton.Content = value ? "\uE73F" : "\uE740";
        }
    }

    public void ToggleFullScreen() => FullScreenToggled?.Invoke();
    public void Close() => Closed?.Invoke();

    public void Refresh(bool isRestarting)
    {
        if (isRestarting)
        {
            (isAtStart, scrollTarget) = (true, null);
            position = new(reader.Current, 0);
        }
        Place();
    }

    public void ImageArrived(int page)
    {
        if (isDisposed) return;
        if (!reader.IsWebtoon) Place();
        else if (reader.Images.GetValueOrDefault(page) is { } image && strip.SetRatio(page, (double)image.Height / image.Width)) Place();
        else UpdateStrip();
        if (FirstPageShown is null || !reader.Images.ContainsKey(reader.Current)) return;
        FirstPageShown();
        FirstPageShown = null;
    }

    public bool Scroll(double distance)
    {
        var from = scrollTarget ?? offset;
        var to = Math.Clamp(from + distance, 0, ScrollArea.ScrollableHeight);
        if (Math.Abs(to - from) < 1) return false;
        (scrollTarget, isAtStart) = (to, false);
        ScrollArea.ChangeView(null, to, null);
        return true;
    }

    public bool IsAtEnd
    {
        get
        {
            var bottom = offset + placedScreen.Height;
            int first = strip.PageAt(offset), last = strip.PageAt(bottom - 1);
            return last == reader.PageCount - 1 && (bottom >= strip.Height - 2 || reader.Current == last)
                && Enumerable.Range(first, last - first + 1).All(reader.Images.ContainsKey);
        }
    }

    // Layout

    private void SizeWasChanged(object sender, SizeChangedEventArgs e)
    {
        // The first one shows the book.
        var isFirst = placedScreen == default;
        placedScreen = new(ScrollArea.ActualWidth, ScrollArea.ActualHeight);
        if (isFirst) reader.Refresh(isRestarting: true); else Place();
    }

    private void Place()
    {
        placedScreen = new(ScrollArea.ActualWidth, ScrollArea.ActualHeight);
        if (placedScreen.Width < 1 || placedScreen.Height < 1) return;
        if (reader.IsWebtoon) PlaceStrip(); else PlacePages();
    }

    private void PlacePages()
    {
        int[] numbers = [.. reader.IsRightToLeft ? reader.PagesOnScreen.Reverse() : reader.PagesOnScreen];
        Area?[] sizes = [.. numbers.Select(page => reader.Images.GetValueOrDefault(page) is { } image ? new Area(image.Width, image.Height) : (Area?)null)];
        var (content, frames) = PageLayout.Place(sizes, reader.Fit, placedScreen, PixelScale);
        var fitsWhole = reader.Fit == PageFit.Page;
        SetScrollBars(!fitsWhole, !fitsWhole);
        // What does not scroll can be swiped.
        Pages.ManipulationMode = fitsWhole ? ManipulationModes.TranslateX : ManipulationModes.System;
        (Pages.Width, Pages.Height) = (content.Width, content.Height);
        Show([.. numbers.Zip(frames)]);
        if (isAtStart) MoveTo(reader.IsRightToLeft ? content.Width - placedScreen.Width : 0, 0);
    }

    private void PlaceStrip()
    {
        SetScrollBars(false, true);
        Pages.ManipulationMode = ManipulationModes.System;
        strip.SetWidth(Math.Min(placedScreen.Width, reader.WebtoonWidth));
        (Pages.Width, Pages.Height) = (placedScreen.Width, Math.Max(placedScreen.Height, strip.Height));
        MoveTo(0, strip.TopOf(position));
        UpdateStrip();
    }

    /// <summary>Loads from half a screen above to a screen past the bottom, and keeps a little more than that.</summary>
    private void UpdateStrip()
    {
        double top = offset, height = placedScreen.Height;
        int first = strip.PageAt(top), firstNear = strip.PageAt(top - height * 0.5), lastNear = strip.PageAt(top + height * 2);
        int firstKept = strip.PageAt(top - height), lastKept = strip.PageAt(top + height * 3);
        reader.Load([.. Enumerable.Range(first, lastNear - first + 1), .. Enumerable.Range(firstNear, first - firstNear).Reverse()], firstKept, lastKept);
        var left = (placedScreen.Width - strip.Width) / 2;
        Show([.. Enumerable.Range(firstKept, lastKept - firstKept + 1)
            .Select(page => (page, new Frame(left, strip.Top(page), strip.Width, strip.Top(page + 1) - strip.Top(page))))]);
        reader.Report();
    }

    private void SetScrollBars(bool isWide, bool isTall)
    {
        ScrollArea.HorizontalScrollBarVisibility = isWide ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled;
        ScrollArea.VerticalScrollBarVisibility = isTall ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled;
    }

    /// <summary>Puts these pages on the screen, those that have an image, and takes out the others.</summary>
    private void Show(IReadOnlyCollection<(int Page, Frame Frame)> pages)
    {
        var scale = PixelScale;
        foreach (var (page, shown) in visuals.ToArray())
        {
            if (pages.Any(other => other.Page == page) && reader.Images.GetValueOrDefault(page) == shown.Image) continue;
            container.Children.Remove(shown.Visual);
            shown.Visual.Brush.Dispose();
            shown.Visual.Dispose();
            visuals.Remove(page);
        }
        foreach (var (page, frame) in pages)
        {
            if (reader.Images.GetValueOrDefault(page) is not PageSurface image) continue;
            if (!visuals.TryGetValue(page, out var shown))
            {
                shown = visuals[page] = (canvas.Show(image), image);
                container.Children.InsertAtTop(shown.Visual);
            }
            if (image.IsUnfit(frame.Width * scale)) reader.Renew(page);
            // In whole pixels: the page is sharp, and there is no line between two that touch.
            float left = Snap(frame.X), top = Snap(frame.Y);
            shown.Visual.Offset = new(left, top, 0);
            shown.Visual.Size = new Vector2(Snap(frame.X + frame.Width) - left, Snap(frame.Y + frame.Height) - top);
        }

        float Snap(double value) => (float)(Math.Round(value * scale) / scale);
    }

    private void MoveTo(double x, double y)
    {
        // The new size of the content, which limits the scroll.
        ScrollArea.UpdateLayout();
        x = Math.Clamp(x, 0, ScrollArea.ScrollableWidth);
        y = Math.Clamp(y, 0, ScrollArea.ScrollableHeight);
        offset = y;
        if (Math.Abs(ScrollArea.HorizontalOffset - x) < 0.5 && Math.Abs(ScrollArea.VerticalOffset - y) < 0.5) return;
        isPlacing = ScrollArea.ChangeView(x, y, null, disableAnimation: true);
    }

    private void ViewWasChanged(object sender, ScrollViewerViewChangedEventArgs e)
    {
        if (!e.IsIntermediate) scrollTarget = null;
        // With another size, it is the window being resized: Place comes next.
        if (isDisposed || placedScreen != new Area(ScrollArea.ActualWidth, ScrollArea.ActualHeight)) return;
        offset = ScrollArea.VerticalOffset;
        if (isPlacing)
        {
            isPlacing = false;
            return;
        }
        isAtStart = false;
        if (!reader.IsWebtoon) return;
        position = strip.PositionAt(offset);
        reader.Scrolled(strip.CurrentAt(offset, placedScreen.Height));
        UpdateStrip();
    }

    // Keyboard, mouse and touch

    private static bool IsDown(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    private void KeyWasPressed(object sender, KeyRoutedEventArgs e)
    {
        if (e.KeyStatus.IsMenuKeyDown) return;
        // To the bar, where Windows takes the keyboard by itself.
        if (e.Key == VirtualKey.Tab) ShowBars();
        else e.Handled = reader.Press(e.Key, IsDown(VirtualKey.Control));
    }

    private void BarKeyWasPressed(object sender, KeyRoutedEventArgs e)
    {
        ShowBars();
        if (e.Key == VirtualKey.Escape) e.Handled = ScrollArea.Focus(FocusState.Programmatic);
        else if (e.Key == VirtualKey.F11) e.Handled = reader.Press(e.Key);
    }

    private void WheelWasMoved(object sender, PointerRoutedEventArgs e)
    {
        var properties = e.GetCurrentPoint(Pages).Properties;
        var (delta, isSideways) = (properties.MouseWheelDelta, properties.IsHorizontalMouseWheel);
        if (e.KeyModifiers.HasFlag(VirtualKeyModifiers.Control))
        {
            e.Handled = true;
            reader.Zoom(delta / 120.0);
            return;
        }
        if (reader.IsWebtoon) return;
        var now = TimeSpan.FromMilliseconds(Environment.TickCount64);
        // To the right, or down.
        var isForward = isSideways ? delta > 0 : delta < 0;
        var (place, end) = isSideways ? (ScrollArea.HorizontalOffset, ScrollArea.ScrollableWidth) : (offset, ScrollArea.ScrollableHeight);
        if (isForward ? place < end - 1 : place > 1)
        {
            wheel.Scrolled(now);
            return;
        }
        e.Handled = true;
        if (!wheel.Turns(delta, now)) return;
        if (isSideways) (isForward ? (Action)reader.Right : reader.Left)();
        else (isForward ? (Action)reader.Next : reader.Previous)();
    }

    private void WasSwiped(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        // The page follows the finger: moving it to the left goes to the right.
        if (e.Cumulative.Translation.X < -SwipeDistance) reader.Right();
        else if (e.Cumulative.Translation.X > SwipeDistance) reader.Left();
    }

    private void WasTapped(object sender, TappedRoutedEventArgs e)
    {
        if (TurnedBySide(e.GetPosition(ScrollArea).X)) return;
        if (AreBarsShown) HideBarsNow(); else ShowBars();
    }

    private void WasDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        // Two fast clicks on a side are two pages.
        if (!TurnedBySide(e.GetPosition(ScrollArea).X)) ToggleFullScreen();
    }

    private bool TurnedBySide(double x)
    {
        ScrollArea.Focus(FocusState.Programmatic);
        var side = x / Math.Max(1, ScrollArea.ActualWidth);
        if (reader.IsWebtoon || side is >= 0.3 and <= 0.7) return false;
        if (side < 0.3) reader.Left(); else reader.Right();
        return true;
    }

    // Bars

    private void PointerWasMoved(object sender, PointerRoutedEventArgs e)
    {
        // Windows also sends it when what is under the pointer changes.
        var pointer = e.GetCurrentPoint(Root).Position;
        if (pointer == lastPointer) return;
        lastPointer = pointer;
        ShowBars();
    }

    private void PointerEnteredBar(object sender, PointerRoutedEventArgs e) => isPointerOverBar = true;

    private void PointerLeftBar(object sender, PointerRoutedEventArgs e)
    {
        isPointerOverBar = false;
        ShowBars();
    }

    private void ShowBars()
    {
        if (isDisposed) return;
        SetCursorHidden(false);
        SetBars(true);
        barTimer.Stop();
        barTimer.Start();
    }

    private void HideBars()
    {
        // Not what is in use, by mouse or keyboard.
        if (isPointerOverBar || Menu.IsOpen || FitMenu.IsOpen || ModeMenu.IsOpen || !ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), ScrollArea)) barTimer.Start();
        else HideBarsNow();
    }

    private void HideBarsNow()
    {
        barTimer.Stop();
        SetBars(false);
        if (IsFullScreen) SetCursorHidden(true);
    }

    private void SetBars(bool areShown)
    {
        if (AreBarsShown == areShown) return;
        AreBarsShown = areShown;
        foreach (var bar in (Grid[])[TopBar, BottomBar]) (bar.Opacity, bar.IsHitTestVisible) = (areShown ? 1 : 0, areShown);
        BarsChanged?.Invoke();
    }

    private void SetCursorHidden(bool isHidden)
    {
        if (isCursorHidden == isHidden) return;
        isCursorHidden = isHidden;
        ProtectedCursor = null;
        if (!isHidden) return;
        // WinUI has no way to hide it: with a cursor that no longer exists, it shows none.
        var none = InputSystemCursor.Create(InputSystemCursorShape.Arrow);
        ProtectedCursor = none;
        none.Dispose();
    }

    private void Update()
    {
        isUpdating = true;
        int[] pages = [.. reader.PagesOnScreen.Select(page => page + 1)];
        var description = pages.Length == 2
            ? Strings.Format("TwoDescription", pages[0], pages[1], reader.PageCount)
            : Strings.Format("OneDescription", pages[0], reader.PageCount);
        NumberText.Text = $"{string.Join('–', pages)} / {reader.PageCount}";
        PageSlider.Value = pages[0];
        // The start is on the side where reading starts.
        PageSlider.FlowDirection = reader.IsRightToLeft ? FlowDirection.RightToLeft : FlowDirection.LeftToRight;
        var paged = reader.IsWebtoon ? Visibility.Collapsed : Visibility.Visible;
        (DirectionButton.Visibility, FitButton.Visibility) = (paged, paged);
        DirectionButton.Content = Strings.Get($"Direction{reader.Direction}");
        ToolTipService.SetToolTip(DirectionButton, Strings.Get($"Read{reader.Direction}"));
        FitButton.Content = Strings.Name(reader.Fit);
        ModeButton.Content = Strings.Name(reader.Mode);
        AutomationProperties.SetName(ScrollArea, description);
        if (announcedPage != reader.Current)
        {
            announcedPage = reader.Current;
            Announce(description);
        }
        ShowFailure(reader.Failure);
        if (!reader.IsLoading) ShowRing(false);
        else if (!ringTimer.IsRunning) ringTimer.Start();
        isUpdating = false;
    }

    private void ShowRing(bool isShown)
    {
        ringTimer.Stop();
        if (isShown) FindName(nameof(Ring));
        if (Ring is not null) Ring.IsActive = isShown;
    }

    private void ShowFailure(Exception? failure)
    {
        if (failure is not null) FindName(nameof(FailureBox));
        if (FailureBox is null) return;
        FailureBox.Visibility = failure is null ? Visibility.Collapsed : Visibility.Visible;
        if (failure is null) return;
        FailureText.Text = Strings.Reason(failure);
        Timing.Log($"page {reader.Current + 1} failed: {failure}");
    }

    private void Notice(ReaderNotice notice) => Notice(notice switch
    {
        ReaderNotice.WebtoonWidth => Strings.Format("WebtoonWidth", Math.Round(reader.WebtoonWidth)),
        _ => Strings.Get(notice.ToString()),
    });

    public void Notice(string text)
    {
        NoticeText.Text = text;
        NoticeBox.Opacity = 1;
        noticeTimer.Stop();
        noticeTimer.Start();
        Announce(text);
    }

    /// <summary>To screen readers.</summary>
    private void Announce(string text) => FrameworkElementAutomationPeer.FromElement(ScrollArea)?.RaiseNotificationEvent(
        AutomationNotificationKind.Other, AutomationNotificationProcessing.MostRecent, text, "Traco.Reader");

    private void CloseWasClicked(object sender, RoutedEventArgs e) => Close();
    private void PreviousWasClicked(object sender, RoutedEventArgs e) => reader.PreviousChapter();
    private void NextWasClicked(object sender, RoutedEventArgs e) => reader.NextChapter();
    private void FullScreenWasClicked(object sender, RoutedEventArgs e) => ToggleFullScreen();
    private void DirectionWasClicked(object sender, RoutedEventArgs e) => ToggleDirection();
    private void ToggleDirection() =>
        reader.SetDirection(reader.Direction == ReadingDirection.LeftToRight ? ReadingDirection.RightToLeft : ReadingDirection.LeftToRight);

    private void SliderWasMoved(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (!isUpdating) reader.GoTo((int)Math.Round(e.NewValue) - 1);
    }

    // Menus

    private void FillModes(object? sender, object e) => Fill(ModeMenu.Items, Enum.GetValues<ReadingMode>(), reader.Mode, Strings.Name, reader.SetMode);
    private void FillFits(object? sender, object e) => Fill(FitMenu.Items, Enum.GetValues<PageFit>(), reader.Fit, Strings.Name, reader.SetFit);

    private void FillMenu(object? sender, object e)
    {
        Fill(Menu.Items, Enum.GetValues<ReadingMode>(), reader.Mode, Strings.Name, reader.SetMode);
        Menu.Items.Add(new MenuFlyoutSeparator());
        if (reader.IsWebtoon)
        {
            AddCommand("ZoomIn", "Ctrl +", () => reader.Zoom(1));
            AddCommand("ZoomOut", "Ctrl -", () => reader.Zoom(-1));
            return;
        }
        var fits = new MenuFlyoutSubItem { Text = Strings.Get("Fit") };
        Fill(fits.Items, Enum.GetValues<PageFit>(), reader.Fit, Strings.Name, reader.SetFit);
        Menu.Items.Add(fits);
        var direction = new ToggleMenuFlyoutItem { Text = Strings.Get("ReadRightToLeft"), IsChecked = reader.IsRightToLeft };
        direction.Click += (_, _) => ToggleDirection();
        Menu.Items.Add(direction);

        void AddCommand(string text, string keys, Action action)
        {
            var item = new MenuFlyoutItem { Text = Strings.Get(text), KeyboardAcceleratorTextOverride = keys };
            item.Click += (_, _) => action();
            Menu.Items.Add(item);
        }
    }

    private static void Fill<T>(IList<MenuFlyoutItemBase> items, T[] values, T chosen, Func<T, string> name, Action<T> choose) where T : struct, Enum
    {
        items.Clear();
        foreach (var value in values)
        {
            var item = new RadioMenuFlyoutItem { Text = name(value), GroupName = typeof(T).Name, IsChecked = value.Equals(chosen) };
            item.Click += (_, _) => choose(value);
            items.Add(item);
        }
    }

    // For the measurements

    public void ShowWebtoon() => reader.SetMode(ReadingMode.Webtoon);

    /// <summary>Goes to a height of the strip without animation, and returns where it ends.</summary>
    public double JumpTo(double height)
    {
        ScrollArea.ChangeView(null, height, null, disableAnimation: true);
        return ScrollArea.ScrollableHeight;
    }
}
