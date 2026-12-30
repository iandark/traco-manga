using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
using Traco.Decoding;
using Traco.Reading;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Win32;
using Windows.Win32.Foundation;
using WinRT;

namespace Traco;

/// <summary>The window: the start, the settings or a book.</summary>
public sealed partial class MainWindow : Window
{
    private static readonly string[] Archives = [".cbz", ".zip", ".cbr", ".rar", ".cb7", ".7z", ".cbt", ".tar", ".pdf"];
    private static readonly SizeInt32 UsualSize = new(1100, 800), SmallestSize = new(480, 400);
    /// <summary>What opens faster than this goes from one screen to the other, without a third one between them.</summary>
    private static readonly TimeSpan OpeningDelay = TimeSpan.FromMilliseconds(300);

    private readonly PreferencesFile preferences;
    private readonly Decoder decoder = new(Path.Combine(AppContext.BaseDirectory, "TracoDecoder.exe"));
    private PageCanvas? canvas;
    private ReaderView? reader;
    private CancellationTokenSource? opening;
    /// <summary>Its place when it is neither maximized nor in full screen.</summary>
    private RectInt32 place;

    public MainWindow(PreferencesFile preferences)
    {
        this.preferences = preferences;
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Traco.ico"));
        ApplyAppearance();
        RestorePlace();
        AppWindow.Changed += PlaceWasChanged;
        Root.Loaded += (_, _) => Timing.Log("window");
        // The graphics card may have restarted in the meantime.
        Activated += (_, e) =>
        {
            if (e.WindowActivationState != WindowActivationState.Deactivated) canvas?.Recover();
        };
        Closed += (_, _) => End();
        preferences.SaveFailed += () => DispatcherQueue.TryEnqueue(() => Notice(Strings.Get("PreferencesNotSaved")));
    }

    /// <summary>What it is out of the full screen. Native AOT does not know the class of the presenter by itself.</summary>
    private OverlappedPresenter? Frame =>
        AppWindow.Presenter is { Kind: AppWindowPresenterKind.Overlapped } presenter ? presenter.As<OverlappedPresenter>() : null;
    private bool IsFullScreen => AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen;

    /// <summary>Shows the window for the first time.</summary>
    public void Start(string? path)
    {
        // With a book to open, the start is not even built.
        if (path is null) ShowStart(); else Open(path);
        Activate();
        if (preferences.Problem is { } problem) Notice(Strings.Get($"Preferences{problem}"));
    }

    public void ComeToFront(string? path)
    {
        if (Frame is { State: OverlappedPresenterState.Minimized } frame) frame.Restore();
        Activate();
        PInvoke.SetForegroundWindow((HWND)WinRT.Interop.WindowNative.GetWindowHandle(this));
        if (path is not null) Open(path);
    }

    // Books

    private async void Open(string path)
    {
        opening?.Cancel();
        var cancellation = opening = new();
        var token = cancellation.Token;
        try
        {
            var work = Book.Open(decoder, path, token);
            if (await Task.WhenAny(work, Task.Delay(OpeningDelay, token)) != work && !token.IsCancellationRequested) ShowStart().ShowOpening(Path.GetFileName(path));
            var book = await work;
            if (token.IsCancellationRequested)
            {
                book.Dispose();
                return;
            }
            Show(book);
            Remember(preferences => preferences.AddRecent(path));
        }
        catch (Exception) when (token.IsCancellationRequested) { }
        catch (Exception e) when (e is DecoderException or IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception
            or ArgumentException or NotSupportedException)
        {
            Timing.Log($"failed: {e.Message}");
            if (e is FileNotFoundException or DirectoryNotFoundException) Remember(preferences => preferences.Recent.Remove(path));
            ShowStart().ShowFailure(Path.GetFileName(path), Strings.Reason(e), () => Open(path));
        }
        finally
        {
            if (opening == cancellation) opening = null;
            cancellation.Dispose();
        }
    }

    private void Show(Book book)
    {
        canvas ??= new(ElementCompositionPreview.GetElementVisual(Root).Compositor);
        var view = new ReaderView(book, canvas, preferences) { IsFullScreen = IsFullScreen };
        view.FirstPageShown += () => Timing.Log("page");
        view.Closed += () => ShowStart();
        view.FullScreenToggled += ToggleFullScreen;
        view.BarsChanged += UpdateTitleBar;
        Show(view, view.TitleBar);
        reader = view;
        Title = $"{book.Title} – Traçô";
        UpdateTitleBar();
        Timing.MeasureScroll(view);
    }

    // Screens

    private StartPage ShowStart()
    {
        opening = null;
        if (IsFullScreen) ToggleFullScreen();
        var page = new StartPage(preferences.Values.Recent);
        page.FileAsked += () => _ = PickFile();
        page.FolderAsked += () => _ = PickFolder();
        page.Chosen += Open;
        page.Cleared += () => Remember(preferences => preferences.Recent.Clear());
        page.SettingsAsked += () => ShowSettings(isThemeChosen: false);
        page.Canceled += () =>
        {
            opening?.Cancel();
            ShowStart();
        };
        Show(page, page.TitleBar);
        return page;
    }

    private void ShowSettings(bool isThemeChosen)
    {
        var page = new SettingsPage(preferences.Values, isThemeChosen);
        page.Changed += () =>
        {
            preferences.Save();
            // With other colors, the screen has to be built again.
            if (ApplyAppearance()) ShowSettings(isThemeChosen: true);
        };
        page.Closed += () => ShowStart();
        Show(page, page.TitleBar);
    }

    private void Show(UserControl screen, UIElement titleBar)
    {
        reader?.Dispose();
        reader = null;
        Title = "Traçô";
        Root.Children.Clear();
        Root.Children.Add(screen);
        SetTitleBar(titleBar);
        UpdateTitleBar();
    }

    private void Notice(string text)
    {
        if (reader is not null) reader.Notice(text);
        else (Root.Children.FirstOrDefault() as StartPage)?.Notice(text);
    }

    private void Remember(Action<Preferences> change)
    {
        change(preferences.Values);
        preferences.Save();
    }

    // Window

    /// <summary>Says whether the colors are others.</summary>
    private bool ApplyAppearance()
    {
        var isChanged = Themes.Apply(preferences.Values.Theme);
        var (theme, titleBar) = preferences.Values.Scheme switch
        {
            Scheme.Light => (ElementTheme.Light, TitleBarTheme.Light),
            Scheme.Dark => (ElementTheme.Dark, TitleBarTheme.Dark),
            _ => (ElementTheme.Default, TitleBarTheme.UseDefaultAppMode),
        };
        // The background of the window only looks for its brush again when the variant changes.
        if (isChanged) Root.RequestedTheme = theme == ElementTheme.Light ? ElementTheme.Dark : ElementTheme.Light;
        Root.RequestedTheme = theme;
        AppWindow.TitleBar.PreferredTheme = titleBar;
        return isChanged;
    }

    /// <summary>In the reader, the buttons of the window go away with the bars.</summary>
    private void UpdateTitleBar()
    {
        var isShown = reader?.AreBarsShown != false;
        AppWindow.TitleBar.PreferredHeightOption = isShown ? TitleBarHeightOption.Tall : TitleBarHeightOption.Collapsed;
        AppWindow.TitleBar.PreferredTheme = reader is null && preferences.Values.Scheme != Scheme.Dark
            ? preferences.Values.Scheme == Scheme.Light ? TitleBarTheme.Light : TitleBarTheme.UseDefaultAppMode
            : TitleBarTheme.Dark;
        if (isShown) reader?.SetCaptionWidth(IsFullScreen ? 0 : AppWindow.TitleBar.RightInset / (Root.XamlRoot?.RasterizationScale ?? 1));
    }

    private void ToggleFullScreen()
    {
        AppWindow.SetPresenter(IsFullScreen ? AppWindowPresenterKind.Default : AppWindowPresenterKind.FullScreen);
        if (reader is not null) reader.IsFullScreen = IsFullScreen;
        UpdateTitleBar();
    }

    private void RestorePlace()
    {
        var presenter = Frame!;
        var scale = PInvoke.GetDpiForWindow((HWND)WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        (presenter.PreferredMinimumWidth, presenter.PreferredMinimumHeight) = (Scaled(SmallestSize.Width), Scaled(SmallestSize.Height));
        if (preferences.Values.Window is { } saved)
        {
            place = new(saved.X, saved.Y, saved.Width, saved.Height);
            // The screen where it was may be gone.
            var area = DisplayArea.GetFromRect(place, DisplayAreaFallback.Nearest).WorkArea;
            place.Width = Math.Clamp(place.Width, Math.Min(presenter.PreferredMinimumWidth.Value, area.Width), area.Width);
            place.Height = Math.Clamp(place.Height, Math.Min(presenter.PreferredMinimumHeight.Value, area.Height), area.Height);
            place.X = Math.Clamp(place.X, area.X, area.X + area.Width - place.Width);
            place.Y = Math.Clamp(place.Y, area.Y, area.Y + area.Height - place.Height);
            AppWindow.MoveAndResize(place);
            if (saved.IsMaximized) presenter.Maximize();
            return;
        }
        var work = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        var (width, height) = (Math.Min(Scaled(UsualSize.Width), work.Width), Math.Min(Scaled(UsualSize.Height), work.Height));
        place = new(work.X + (work.Width - width) / 2, work.Y + (work.Height - height) / 2, width, height);
        AppWindow.MoveAndResize(place);

        int Scaled(int size) => (int)(size * scale);
    }

    private void PlaceWasChanged(AppWindow sender, AppWindowChangedEventArgs e)
    {
        if ((e.DidPositionChange || e.DidSizeChange) && Frame is { State: OverlappedPresenterState.Restored })
            place = new(sender.Position.X, sender.Position.Y, sender.Size.Width, sender.Size.Height);
        if (e.DidPresenterChange && reader is not null) reader.IsFullScreen = IsFullScreen;
        if (e.DidSizeChange) UpdateTitleBar();
    }

    private void End()
    {
        opening?.Cancel();
        var isMaximized = Frame is { State: OverlappedPresenterState.Maximized };
        Remember(preferences => preferences.Window = new(place.X, place.Y, place.Width, place.Height, isMaximized));
        reader?.Dispose();
        canvas?.Dispose();
        decoder.Dispose();
        preferences.Dispose();
    }

    // Choosing

    private async void OpenFileWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e)
    {
        e.Handled = true;
        await PickFile();
    }

    private async void OpenFolderWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e)
    {
        e.Handled = true;
        await PickFolder();
    }

    private async Task PickFile()
    {
        var picker = new FileOpenPicker(AppWindow.Id);
        foreach (var extension in (string[])[.. Archives, .. PageNames.ImageExtensions]) picker.FileTypeFilter.Add(extension);
        if (await picker.PickSingleFileAsync() is { } file) Open(file.Path);
    }

    private async Task PickFolder()
    {
        if (await new FolderPicker(AppWindow.Id).PickSingleFolderAsync() is { } folder) Open(folder.Path);
    }

    private void SomethingIsOver(object sender, DragEventArgs e) =>
        e.AcceptedOperation = e.DataView.Contains(StandardDataFormats.StorageItems) ? DataPackageOperation.Copy : DataPackageOperation.None;

    private async void SomethingWasDropped(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var items = await e.DataView.GetStorageItemsAsync();
        // Without a path: something that is not in the computer, such as an attachment of a message.
        if (items.FirstOrDefault(item => item.Path.Length > 0) is { } item) Open(item.Path);
    }
}
