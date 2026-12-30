using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Traco.Browsing;
using Traco.Server;
using Windows.System;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Traco;

/// <summary>In the order in which they are listed.</summary>
public enum Section { Library, Updates, History, Browse, Downloads, Files, Settings }

/// <summary>Everything but the reader: the sections, each one with the screens that were opened over it.</summary>
internal sealed partial class Shell : UserControl, IShell
{
    private static readonly TimeSpan NoticeTime = TimeSpan.FromSeconds(5);

    private readonly PreferencesFile preferences;
    private readonly LocalServer server;
    private readonly Sections sections;
    private readonly DispatcherQueueTimer noticeTimer;
    private readonly Dictionary<Section, Stack<UserControl>> screens = [];
    /// <summary>The one that was told that it is on the screen.</summary>
    private UserControl? shown;

    public Shell(Section section, PreferencesFile preferences, LocalServer server, Sections sections)
    {
        (this.preferences, this.server, this.sections) = (preferences, server, sections);
        InitializeComponent();
        noticeTimer = DispatcherQueue.CreateTimer();
        (noticeTimer.Interval, noticeTimer.IsRepeating) = (NoticeTime, false);
        noticeTimer.Tick += (_, _) => NoticeBar.IsOpen = false;
        // The button of the mouse to go back, also over a list.
        Root.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            if (e.GetCurrentPoint(null).Properties.IsXButton1Pressed) e.Handled = GoBack();
        }), handledEventsToo: true);
        foreach (var other in Enum.GetValues<Section>()) AddShortcut(other);
        Navigation.SelectedItem = ItemOf(section);
    }

    public Section Section { get; private set; }
    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;

    public event Action? FileAsked;
    public event Action? FolderAsked;
    public event Action<string>? FileChosen;
    public event Action? AppearanceChanged;
    public event Action<Manga, Chapter[], int>? ChapterAsked;
    public event Action<ListedChapter>? ListedChapterAsked;

    private bool NeedsServer => Section is not (Section.Files or Section.Settings);

    /// <summary>It is on the screen, and not a book: only now the server is needed.</summary>
    public void Enter()
    {
        server.Changed -= ShowServer;
        server.Changed += ShowServer;
        ShowSection();
    }

    /// <summary>A book takes its place.</summary>
    public void Leave()
    {
        server.Changed -= ShowServer;
        (shown as IScreen)?.Leave();
        shown = null;
    }

    /// <summary>What is on the screen may be other in the server now.</summary>
    public void Reload()
    {
        if (server.State == ServerState.Ready) (shown as IScreen)?.Load();
    }

    // Sections

    private NavigationViewItem ItemOf(Section section) => section switch
    {
        Section.Library => LibraryItem,
        Section.Updates => UpdatesItem,
        Section.History => HistoryItem,
        Section.Browse => BrowseItem,
        Section.Downloads => DownloadsItem,
        Section.Files => FilesItem,
        _ => SettingsItem,
    };

    /// <summary>Alt and its number.</summary>
    private void AddShortcut(Section section)
    {
        var shortcut = new KeyboardAccelerator { Modifiers = VirtualKeyModifiers.Menu, Key = VirtualKey.Number1 + (int)section };
        shortcut.Invoked += (_, e) =>
        {
            Navigation.SelectedItem = ItemOf(section);
            e.Handled = true;
        };
        Root.KeyboardAccelerators.Add(shortcut);
    }

    /// <summary>Comes before the section changes: when it is already the one, goes back to its first screen.</summary>
    private void SectionWasInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs e)
    {
        if (e.InvokedItemContainer != ItemOf(Section) || !screens.TryGetValue(Section, out var stack) || stack.Count == 1) return;
        while (stack.Count > 1) stack.Pop();
        ShowSection();
    }

    private void SectionWasChosen(NavigationView sender, NavigationViewSelectionChangedEventArgs e)
    {
        Section = Enum.Parse<Section>((string)e.SelectedItemContainer.Tag);
        if (IsLoaded) ShowSection();
    }

    private void ShowSection()
    {
        // These two show the preferences as they are now.
        if (!NeedsServer) screens.Remove(Section);
        if (!screens.TryGetValue(Section, out var stack)) screens[Section] = stack = new([Create(Section)]);
        var screen = stack.Peek();
        if (screen != shown)
        {
            (shown as IScreen)?.Leave();
            shown = screen;
            if (Host.Children.Count == 0 || Host.Children[0] != screen)
            {
                Host.Children.Clear();
                Host.Children.Add(screen);
            }
            (screen as IScreen)?.Enter();
        }
        BackButton.IsEnabled = stack.Count > 1;
        if (NeedsServer && server.State is ServerState.Stopped or ServerState.Failed) server.Start();
        else ShowServer();
    }

    /// <summary>In the place of the section, until the server is ready. Then the section asks it for what it shows.</summary>
    private void ShowServer()
    {
        var isWaiting = NeedsServer && server.State != ServerState.Ready;
        Host.Visibility = isWaiting ? Visibility.Collapsed : Visibility.Visible;
        if (!isWaiting)
        {
            Status.Hide();
            Reload();
        }
        else if (server.State == ServerState.Failed)
            Status.ShowFailure(Strings.Get("CouldNotStartServer"), $"{Strings.Reason(server.Failure!)}\n{Strings.Format("ServerLog", server.Log)}", server.Start);
        else if (server.State == ServerState.Downloading)
            Status.ShowBusy(Strings.Get("DownloadingServer"), server.Downloaded.ToString("P0"), server.Downloaded);
        else Status.ShowBusy(Strings.Get("StartingServer"));
    }

    private UserControl Create(Section section) => section switch
    {
        Section.Library => new LibraryPage(sections.Library, sections.Updates, this),
        Section.Updates => new UpdatesPage(sections.Updates, sections.Downloads, this),
        Section.History => new HistoryPage(sections.History, this),
        Section.Browse => new BrowsePage(sections, server.LocalMangaFolder, this),
        Section.Downloads => new DownloadsPage(sections.Downloads, this),
        Section.Files => CreateFiles(),
        _ => CreateSettings(),
    };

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

    // What the screens ask

    public void OpenManga(int id, string title) => Open(new DetailsPage(sections.Manga(id, title), this));
    public void OpenSource(Source source, string search = "") => Open(new SourcePage(sections.Source(source, search), this));
    public void OpenSearch(string text, Source[] sources) => Open(new SearchPage(sections.Search(text, sources), this));
    public void Read(Manga manga, Chapter[] chapters, int index) => ChapterAsked?.Invoke(manga, chapters, index);
    public void Read(ListedChapter chapter) => ListedChapterAsked?.Invoke(chapter);

    /// <summary>Over the section that is on the screen.</summary>
    private void Open(UserControl screen)
    {
        screens[Section].Push(screen);
        ShowSection();
        screen.Focus(FocusState.Programmatic);
    }

    public async Task<bool> Load(Loader model, Task<Exception?> work)
    {
        if (await work is not { } failure) return true;
        if (model.IsLoaded) Tell(failure);
        return false;
    }

    public async Task<bool> Try(Func<Task> change)
    {
        try
        {
            await change();
            return true;
        }
        catch (ServerException e)
        {
            Tell(e);
            return false;
        }
    }

    private void Tell(Exception failure) => Notice(Strings.Format("ErrorWith", Strings.Reason(failure)), InfoBarSeverity.Warning);

    public void Notice(string text, InfoBarSeverity severity = InfoBarSeverity.Informational)
    {
        (NoticeBar.Message, NoticeBar.Severity, NoticeBar.IsOpen) = (text, severity, true);
        noticeTimer.Stop();
        noticeTimer.Start();
    }

    // Shortcuts

    private bool GoBack()
    {
        if (!screens.TryGetValue(Section, out var stack) || stack.Count == 1) return false;
        stack.Pop();
        ShowSection();
        return true;
    }

    private void BackWasClicked(object sender, RoutedEventArgs e) => GoBack();
    private void BackWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e) => e.Handled = GoBack();

    private void RefreshWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e)
    {
        if (server.State != ServerState.Ready || shown is not IScreen screen) return;
        e.Handled = true;
        screen.Refresh();
    }

    /// <summary>In what is on the screen or, if there is nothing to search there, in the library.</summary>
    private void SearchWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e)
    {
        e.Handled = true;
        if (server.State != ServerState.Ready || (shown as IScreen)?.FocusSearch() == true) return;
        Navigation.SelectedItem = LibraryItem;
        while (screens[Section.Library].Count > 1) GoBack();
        // Once it is on the screen.
        DispatcherQueue.TryEnqueue(() => (shown as IScreen)?.FocusSearch());
    }
}
