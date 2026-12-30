using System.Diagnostics;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.AppLifecycle;
using Microsoft.Windows.Storage.Pickers;
using Traco.Browsing;
using Traco.Decoding;
using Traco.Reading;
using Traco.Server;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Win32;
using Windows.Win32.Foundation;
using WinRT;

namespace Traco;

/// <summary>The window: the library and the other sections, or a book.</summary>
public sealed partial class MainWindow : Window
{
    private static readonly string[] Archives = [".cbz", ".zip", ".cbr", ".rar", ".cb7", ".7z", ".cbt", ".tar", ".pdf"];
    private static readonly SizeInt32 UsualSize = new(1280, 820), SmallestSize = new(420, 400);
    /// <summary>What opens faster than this goes from one screen to the other, without a third one between them.</summary>
    private static readonly TimeSpan OpeningDelay = TimeSpan.FromMilliseconds(300);

    private static readonly TimeSpan SaveLimit = TimeSpan.FromSeconds(10);

    private readonly PreferencesFile preferences;
    private readonly Decoder decoder = new(Path.Combine(AppContext.BaseDirectory, "TracoDecoder.exe"));
    private LibraryServer server;
    private Sections sections;
    /// <summary>The end of the servers that were in use before.</summary>
    private Task retired = Task.CompletedTask;
    private PageCanvas? canvas;
    private Shell? shell;
    private ReaderView? reader;
    /// <summary>The chapter that is open, if it is not a file.</summary>
    private ChapterReading? chapter;
    private CancellationTokenSource? opening;
    /// <summary>Its place when it is neither maximized nor in full screen.</summary>
    private RectInt32 place;
    private bool isEnding;

    public MainWindow(PreferencesFile preferences)
    {
        this.preferences = preferences;
        (server, sections) = ConnectServer();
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
        AppWindow.Closing += IsClosing;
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
        // With a book to open, the rest is not even built, and the server does not start.
        if (path is null) ShowShell(); else Open(path);
        Activate();
        if (preferences.Problem is { } problem) Notice(Strings.Get($"Preferences{problem}"));
    }

    public void ComeToFront(string? path)
    {
        if (isEnding)
        {
            // It was asked just before: another one takes over.
            Process.Start(Environment.ProcessPath!, path is null ? [] : [path]).Dispose();
            return;
        }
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
            if (await Task.WhenAny(work, Task.Delay(OpeningDelay, token)) != work && !token.IsCancellationRequested) ShowOpening(new(Path.GetFileName(path)));
            var book = await work;
            if (token.IsCancellationRequested)
            {
                book.Dispose();
                return;
            }
            Show(book, new FileReading(book.Key, book.Start, preferences));
            Remember(preferences => preferences.AddRecent(path));
        }
        catch (Exception) when (token.IsCancellationRequested) { }
        catch (Exception e) when (e is DecoderException or IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception
            or ArgumentException or NotSupportedException)
        {
            Timing.Log($"failed: {e.Message}");
            if (e is FileNotFoundException or DirectoryNotFoundException) Remember(preferences => preferences.Recent.Remove(path));
            ShowOpening(new(Strings.Get("CouldNotOpen"), Path.GetFileName(path), Strings.Reason(e), () => Open(path)));
        }
        finally
        {
            if (opening == cancellation) opening = null;
            cancellation.Dispose();
        }
    }

    private void Read(Manga manga, Chapter[] chapters, int index, ReadingStart start) => Read(chapters[index].Name, () => Task.FromResult((manga, chapters, index)), start);

    /// <summary>From the updates or the history. Its manga and the other chapters are asked for first.</summary>
    private void Read(ListedChapter chapter) => Read(chapter.Name, async () =>
    {
        var (manga, chapters) = await (server.Api ?? throw new ServerException(ServerError.NotAnswering)).Manga(chapter.Manga.Id);
        // It may have left the source: another one would be a surprise.
        return Array.FindIndex(chapters, other => other.Id == chapter.Id) is >= 0 and var index ? (manga, chapters, index)
            : throw new ServerException(ServerError.ChapterGone);
    }, ReadingStart.Resume);

    private async void Read(string name, Func<Task<(Manga, Chapter[], int)>> find, ReadingStart start)
    {
        if (server.Api is not { } api || server.Progress is not { } progress) return;
        // From another chapter, its name tells that it changed.
        var isNext = chapter is not null;
        opening?.Cancel();
        var cancellation = opening = new();
        try
        {
            var work = Prepare();
            if (await Task.WhenAny(work, Task.Delay(OpeningDelay)) != work && !cancellation.IsCancellationRequested) ShowOpening(new(name));
            var (manga, chapters, index, opened) = await work;
            if (cancellation.IsCancellationRequested) return;
            var reading = new ChapterReading(server.Name, manga, chapters, index, opened, start, progress, preferences);
            reading.Left += (chapters, index, start) => Read(manga, chapters, index, start);
            Show(Book.OfChapter(decoder, api, $"{manga.Title} – {name}", opened.Pages), reading);
            chapter = reading;
            if (isNext) Notice(name);
        }
        catch (ServerException) when (cancellation.IsCancellationRequested) { }
        catch (ServerException e)
        {
            ShowOpening(new(Strings.Get("CouldNotOpenChapter"), name, Strings.Reason(e), () => Read(name, find, start)));
        }
        finally
        {
            if (opening == cancellation) opening = null;
            cancellation.Dispose();
        }

        async Task<(Manga, Chapter[], int, OpenedChapter)> Prepare()
        {
            var (manga, chapters, index) = await find();
            return (manga, chapters, index, await OpenedChapter.Open(progress, chapters[index]));
        }
    }

    /// <summary>Back from a chapter: tells if the progress did not get to the server, and shows the new one.</summary>
    private async Task Finish(ChapterReading chapter)
    {
        if (server.Progress is not { } progress) return;
        var outcome = await progress.Flush(SaveLimit, chapter.Manga.Id);
        if (isEnding) return;
        if (outcome != ProgressOutcome.Saved) Notice(Strings.Get(outcome == ProgressOutcome.Failed ? "ProgressNotSaved" : "ProgressNotConfirmed"));
        if (reader is null) shell?.Reload();
        progress.Track(chapter.Manga.Id);
    }

    private void Show(Book book, IReading reading)
    {
        canvas ??= new(ElementCompositionPreview.GetElementVisual(Root).Compositor);
        var view = new ReaderView(book, reading, canvas, preferences) { IsFullScreen = IsFullScreen };
        view.FirstPageShown += () => Timing.Log("page");
        view.Closed += ShowShell;
        view.FullScreenToggled += ToggleFullScreen;
        view.BarsChanged += UpdateTitleBar;
        Show(view, view.TitleBar);
        reader = view;
        Title = $"{book.Title} – Traçô";
        UpdateTitleBar();
        Timing.MeasureScroll(view);
    }

    // Screens

    private void ShowShell()
    {
        opening?.Cancel();
        if (IsFullScreen) ToggleFullScreen();
        shell ??= CreateShell(Section.Library);
        Show(shell, shell.TitleBar);
        shell.Enter();
    }

    private Shell CreateShell(Section section)
    {
        var created = new Shell(section, preferences, server, sections);
        created.FileAsked += () => _ = PickFile();
        created.FolderAsked += () => _ = PickFolder();
        created.FileChosen += Open;
        created.ChapterAsked += (manga, chapters, index) => Read(manga, chapters, index, ReadingStart.Resume);
        created.ListedChapterAsked += Read;
        created.AppearanceChanged += () =>
        {
            // With other colors, the screens have to be built again.
            if (ApplyAppearance()) Rebuild(created);
        };
        created.ServerChosen += address =>
        {
            Remember(preferences => preferences.Server = address);
            created.Leave();
            server.Changed -= ServerWasChanged;
            sections.Updates.Ended -= UpdateHasEnded;
            retired = Task.WhenAll(retired, server.Stop());
            Covers.Forget();
            (server, sections) = ConnectServer();
            Rebuild(created);
        };
        return created;
    }

    private void Rebuild(Shell old)
    {
        shell = null;
        old.Leave();
        shell = CreateShell(old.Section);
        Show(shell, shell.TitleBar);
        shell.Enter();
    }

    /// <summary>The one that the preferences say. It only starts when a screen needs it.</summary>
    private (LibraryServer, Sections) ConnectServer()
    {
        var remote = preferences.Values.Server is { } address ? new RemoteServer(address, () => ServerLogin.Read(address)) : null;
        var chosen = new LibraryServer(new(Path.Combine(Program.DataFolder, "server")), Path.Combine(AppContext.BaseDirectory, "java", "bin", "java.exe"), remote);
        var all = new Sections(chosen, preferences);
        chosen.Changed += ServerWasChanged;
        all.Updates.Ended += UpdateHasEnded;
        return (chosen, all);
    }

    private void ShowOpening(OpeningPage page)
    {
        page.Canceled += ShowShell;
        Show(page, page.TitleBar);
    }

    private void ServerWasChanged()
    {
        if (server.Api is not { } api) return;
        Covers.Use(api);
        sections.Updates.Follow();
    }

    private void UpdateHasEnded(UpdateResult result)
    {
        if (isEnding) return;
        Notice(result.End switch
        {
            UpdateEnd.Skipped => Strings.Format("UpdateSkipped", result.Jobs!.SkippedMangasCount),
            UpdateEnd.Stopped => Strings.Format("UpdateStopped", result.Jobs!.FinishedJobs, result.Jobs.TotalJobs),
            UpdateEnd.Lost => Strings.Format("UpdateLost", Strings.Reason(result.Failure!)),
            _ => Strings.Get($"Update{result.End}"),
        });
        shell?.Reload();
    }

    private void Show(UserControl screen, UIElement titleBar)
    {
        if (screen != shell) shell?.Leave();
        // It sends the last page.
        reader?.Dispose();
        reader = null;
        if (chapter is { } left && screen is not ReaderView) _ = Finish(left);
        chapter = null;
        Title = "Traçô";
        Root.Children.Clear();
        Root.Children.Add(screen);
        SetTitleBar(titleBar);
        UpdateTitleBar();
    }

    private void Notice(string text)
    {
        if (reader is not null) reader.Notice(text);
        else shell?.Notice(text);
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

    /// <summary>The server ends before the app, without the window waiting for it.</summary>
    private async void IsClosing(AppWindow sender, AppWindowClosingEventArgs e)
    {
        if (!server.HasWork && retired.IsCompleted) return;
        e.Cancel = true;
        if (isEnding) return;
        isEnding = true;
        sender.Hide();
        reader?.Dispose();
        // The app may be opened again meanwhile: with its own preferences, and a server that waits for this one to end.
        SavePlace();
        preferences.Dispose();
        AppInstance.GetCurrent().UnregisterKey();
        await sections.Settings.Flush(SaveLimit);
        await Task.WhenAll(retired, server.Stop());
        Close();
    }

    private void SavePlace()
    {
        var isMaximized = Frame is { State: OverlappedPresenterState.Maximized };
        Remember(preferences => preferences.Window = new(place.X, place.Y, place.Width, place.Height, isMaximized));
    }

    private void End()
    {
        opening?.Cancel();
        if (!isEnding) SavePlace();
        reader?.Dispose();
        canvas?.Dispose();
        decoder.Dispose();
        Covers.End();
        preferences.Dispose();
        // Everything was saved and ended. A timer or a cover that arrived now would look for a window that is gone, and crash.
        Environment.Exit(0);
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
