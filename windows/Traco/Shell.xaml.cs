using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Traco.Browsing;
using Traco.Server;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Traco;

public enum Section { Library, Files, Settings }

/// <summary>Everything but the reader: the sections, and the manga that is open over the library.</summary>
internal sealed partial class Shell : UserControl
{
    private static readonly TimeSpan NoticeTime = TimeSpan.FromSeconds(5);

    private readonly PreferencesFile preferences;
    private readonly LocalServer server;
    private readonly LibraryModel library;
    private readonly DispatcherQueueTimer noticeTimer;
    private LibraryPage? libraryPage;
    private (DetailsModel Model, DetailsPage Page)? details;

    public Shell(Section section, PreferencesFile preferences, LocalServer server, LibraryModel library)
    {
        (this.preferences, this.server, this.library) = (preferences, server, library);
        InitializeComponent();
        noticeTimer = DispatcherQueue.CreateTimer();
        (noticeTimer.Interval, noticeTimer.IsRepeating) = (NoticeTime, false);
        noticeTimer.Tick += (_, _) => NoticeBar.IsOpen = false;
        // The button of the mouse to go back, also over a list.
        Root.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            if (e.GetCurrentPoint(null).Properties.IsXButton1Pressed) e.Handled = GoBack();
        }), handledEventsToo: true);
        Navigation.SelectedItem = section switch { Section.Library => LibraryItem, Section.Files => FilesItem, _ => SettingsItem };
    }

    public Section Section { get; private set; }
    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;

    public event Action? FileAsked;
    public event Action? FolderAsked;
    public event Action<string>? FileChosen;
    public event Action? AppearanceChanged;
    /// <summary>To read a chapter, by its place in the list of the manga.</summary>
    public event Action<Manga, Chapter[], int>? ChapterAsked;

    /// <summary>It is on the screen, and not a book: only now the server is needed.</summary>
    public void Enter()
    {
        server.Changed -= ShowServer;
        server.Changed += ShowServer;
        ShowSection();
        if (server.State == ServerState.Ready) _ = Reload();
    }

    /// <summary>A book takes its place.</summary>
    public void Leave() => server.Changed -= ShowServer;

    // Sections

    private void SectionWasChosen(NavigationView sender, NavigationViewSelectionChangedEventArgs e)
    {
        Section = Enum.Parse<Section>((string)e.SelectedItemContainer.Tag);
        if (IsLoaded) ShowSection();
    }

    private void ShowSection()
    {
        UserControl page = Section switch
        {
            Section.Library => details?.Page ?? (UserControl)(libraryPage ??= CreateLibrary()),
            Section.Files => CreateFiles(),
            _ => CreateSettings(),
        };
        Host.Children.Clear();
        Host.Children.Add(page);
        BackButton.IsEnabled = Section == Section.Library && details is not null;
        ShowServer();
        if (Section == Section.Library) server.Start();
    }

    /// <summary>In the place of the library, until the server is ready.</summary>
    private void ShowServer()
    {
        var isWaiting = Section == Section.Library && server.State != ServerState.Ready;
        Host.Visibility = isWaiting ? Visibility.Collapsed : Visibility.Visible;
        if (!isWaiting) Status.Hide();
        else if (server.State == ServerState.Failed)
            Status.ShowFailure(Strings.Get("CouldNotStartServer"), $"{Strings.Reason(server.Failure!)}\n{Strings.Format("ServerLog", server.Log)}", server.Start);
        else if (server.State == ServerState.Downloading)
            Status.ShowBusy(Strings.Get("DownloadingServer"), server.Downloaded.ToString("P0"), server.Downloaded);
        else Status.ShowBusy(Strings.Get("StartingServer"));
        if (!isWaiting && server.State == ServerState.Ready && !library.IsLoaded) _ = Reload();
    }

    private LibraryPage CreateLibrary()
    {
        var page = new LibraryPage(library);
        page.ReloadAsked += () => _ = Reload();
        page.Chosen += OpenDetails;
        return page;
    }

    private StartPage CreateFiles()
    {
        var page = new StartPage(preferences.Values.Recent);
        page.FileAsked += () => FileAsked?.Invoke();
        page.FolderAsked += () => FolderAsked?.Invoke();
        page.Chosen += path => FileChosen?.Invoke(path);
        page.Cleared += () =>
        {
            preferences.Values.Recent.Clear();
            preferences.Save();
        };
        return page;
    }

    private SettingsPage CreateSettings()
    {
        var page = new SettingsPage(preferences.Values);
        page.Changed += () =>
        {
            preferences.Save();
            AppearanceChanged?.Invoke();
        };
        return page;
    }

    // Library

    /// <summary>What is loaded of the server, after something that changes it.</summary>
    public async Task Reload()
    {
        var work = library.Load();
        if (details is { } open) await Load(open.Model);
        if (await work is { } failure && library.IsLoaded) Notice(Strings.Format("ErrorWith", Strings.Reason(failure)), InfoBarSeverity.Warning);
    }

    private void OpenDetails(MangaCard manga)
    {
        var model = new DetailsModel(manga.Id, manga.Title, () => server.State == ServerState.Ready ? server.Progress : null);
        var page = new DetailsPage(model);
        details = (model, page);
        page.ReadAsked += index =>
        {
            if (model.Manga is { } known) ChapterAsked?.Invoke(known, model.Chapters, index);
        };
        page.ReloadAsked += () => _ = model.Load();
        page.RefreshAsked += () => _ = Load(model, isRefreshing: true);
        page.LibraryAsked += () => _ = Try(async () =>
        {
            await model.ToggleLibrary();
            Notice(Strings.Get(model.Manga!.InLibrary ? "AddedToLibrary" : "RemovedFromLibrary"));
            await library.Load();
        });
        page.MarkAsked += (chapters, isRead) => _ = Try(async () =>
        {
            await model.SetRead(chapters, isRead);
            await library.Load();
        });
        ShowSection();
        page.Focus(FocusState.Programmatic);
        _ = model.Load();
    }

    /// <summary>The first failure is shown by the page.</summary>
    private async Task Load(DetailsModel model, bool isRefreshing = false)
    {
        if (await model.Load(isRefreshing) is { } failure && model.IsLoaded) Notice(Strings.Format("ErrorWith", Strings.Reason(failure)), InfoBarSeverity.Warning);
    }

    /// <summary>Tells when the server does not do what was asked.</summary>
    private async Task Try(Func<Task> change)
    {
        try { await change(); }
        catch (ServerException e) { Notice(Strings.Format("ErrorWith", Strings.Reason(e)), InfoBarSeverity.Warning); }
    }

    private bool GoBack()
    {
        if (Section != Section.Library || details is null) return false;
        details = null;
        ShowSection();
        return true;
    }

    private void BackWasClicked(object sender, RoutedEventArgs e) => GoBack();
    private void BackWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e) => e.Handled = GoBack();

    /// <summary>In a manga, asks its source for new chapters.</summary>
    private void RefreshWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e)
    {
        if (Section != Section.Library || server.State != ServerState.Ready) return;
        e.Handled = true;
        if (details is { } open) _ = Load(open.Model, isRefreshing: true);
        else _ = Reload();
    }

    public void Notice(string text, InfoBarSeverity severity = InfoBarSeverity.Informational)
    {
        (NoticeBar.Message, NoticeBar.Severity, NoticeBar.IsOpen) = (text, severity, true);
        noticeTimer.Stop();
        noticeTimer.Start();
    }
}
