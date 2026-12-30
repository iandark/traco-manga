using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Traco.Decoding;
using Traco.Reading;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.System;

namespace Traco;

public sealed partial class MainWindow : Window
{
    private readonly Decoder decoder = new(Path.Combine(AppContext.BaseDirectory, "TracoDecoder.exe"));
    private PageCanvas? canvas;
    private ReaderView? reader;
    private CancellationTokenSource? opening;

    public MainWindow()
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        Root.DragOver += (_, e) => e.AcceptedOperation = DataPackageOperation.Copy;
        Root.Drop += Drop;
        Root.PreviewKeyDown += KeyDown;
        Root.Loaded += (_, _) => Timing.Log("window");
        Closed += (_, _) =>
        {
            reader?.Dispose();
            canvas?.Dispose();
            decoder.Dispose();
        };
    }

    public async void Open(string path)
    {
        opening?.Cancel();
        var token = (opening = new()).Token;
        try
        {
            var book = await Book.Open(decoder, path, token);
            if (token.IsCancellationRequested)
            {
                book.Dispose();
                return;
            }
            Show(book);
        }
        catch (OperationCanceledException) { }
        catch (Exception e) when (e is DecoderException or IOException or UnauthorizedAccessException)
        {
            Timing.Log($"failed: {e.Message}");
            Message.Text = e.Message;
        }
    }

    private void Show(Book book)
    {
        var compositor = ElementCompositionPreview.GetElementVisual(Root).Compositor;
        canvas ??= new PageCanvas(compositor);
        if (reader is not null)
        {
            Root.Children.Remove(reader);
            reader.Dispose();
        }
        reader = new ReaderView(book, canvas, compositor);
        reader.FirstPageShown += () => Timing.Log("page");
        reader.Loaded += (sender, _) => ((ReaderView)sender).TakeFocus();
        Root.Children.Add(reader);
        Title = $"{book.Title} – Traçô";
        if (Timing.IsOn) MeasureReading(reader);
    }

    /// <summary>For measure.ps1: scrolls the whole book as a webtoon and counts the frames that came late.</summary>
    private async void MeasureReading(ReaderView target)
    {
        if (Environment.GetEnvironmentVariable("TRACO_MEASURE_SCROLL") is null) return;
        await Task.Delay(1500);
        target.Change(ReadingMode.Webtoon);
        await Task.Delay(1500);
        var times = new List<double>();
        var watch = System.Diagnostics.Stopwatch.StartNew();
        var offset = 0.0;
        var end = new TaskCompletionSource();
        void Frame(object? sender, object e)
        {
            var now = watch.Elapsed.TotalSeconds;
            // 4000 points per second, as in the measurements of the macOS app.
            if (times.Count > 0) offset += 4000 * (now - times[^1]);
            times.Add(now);
            if (offset > target.ScrollTo(offset) || now > 20) end.TrySetResult();
        }
        Microsoft.UI.Xaml.Media.CompositionTarget.Rendering += Frame;
        await end.Task;
        Microsoft.UI.Xaml.Media.CompositionTarget.Rendering -= Frame;
        double[] frames = [.. times.Zip(times.Skip(1), (a, b) => (b - a) * 1000).Order()];
        var usual = frames[frames.Length / 2];
        Timing.Log($"scroll frames={frames.Length} usual={usual:0.0}ms late={frames.Count(f => f > usual * 1.5)} worst={frames[^1]:0.0}ms");
    }

    private async void Open(object sender, RoutedEventArgs e)
    {
        var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(AppWindow.Id);
        foreach (var extension in (string[])[".cbz", ".zip", ".cbr", ".rar", ".cb7", ".7z", ".cbt", ".tar", ".pdf"]) picker.FileTypeFilter.Add(extension);
        if (await picker.PickSingleFileAsync() is { } file) Open(file.Path);
    }

    private async void Drop(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var items = await e.DataView.GetStorageItemsAsync();
        if (items.OfType<StorageFile>().FirstOrDefault() is { } file) Open(file.Path);
    }

    private void KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (reader is null) return;
        var isWebtoon = reader.Mode == ReadingMode.Webtoon;
        e.Handled = true;
        switch (e.Key)
        {
            case VirtualKey.M: reader.Change(isWebtoon ? ReadingMode.SinglePage : ReadingMode.Webtoon); break;
            case VirtualKey.F or VirtualKey.F11:
                AppWindow.SetPresenter(AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen ? AppWindowPresenterKind.Default : AppWindowPresenterKind.FullScreen);
                break;
            case VirtualKey.Escape: AppWindow.SetPresenter(AppWindowPresenterKind.Default); break;
            case VirtualKey.Home: reader.GoTo(0); break;
            case VirtualKey.End: reader.GoTo(int.MaxValue); break;
            case VirtualKey.Space or VirtualKey.PageDown or VirtualKey.Down or VirtualKey.Right or VirtualKey.D or VirtualKey.J:
                if (isWebtoon) reader.ScrollBy(0.8); else reader.GoTo(reader.Current + 1);
                break;
            case VirtualKey.Back or VirtualKey.PageUp or VirtualKey.Up or VirtualKey.Left or VirtualKey.A or VirtualKey.K:
                if (isWebtoon) reader.ScrollBy(-0.8); else reader.GoTo(reader.Current - 1);
                break;
            default: e.Handled = false; break;
        }
    }
}
