using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Traco.Browsing;
using Traco.Look;
using Traco.Server;
using Windows.System;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Traco;

/// <summary>In the order in which they are listed.</summary>
public enum Section { Library, Updates, History, Browse, Downloads, Settings }

/// <summary>Everything but the reader: the sections, each one with the screens that were opened over it.</summary>
internal sealed partial class Shell : UserControl, IShell
{
    private static readonly TimeSpan NoticeTime = TimeSpan.FromSeconds(5);
    /// <summary>In a narrower window, the sections are only shown when asked for.</summary>
    private const double SmallestWidth = 860;

    private readonly PreferencesFile preferences;
    private readonly LibraryServer server;
    private readonly Sections sections;
    private readonly DispatcherQueueTimer noticeTimer;
    private readonly Dictionary<Section, Stack<UserControl>> screens = [];
    private ContentDialog? dialog;
    /// <summary>The one that was told that it is on the screen.</summary>
    private UserControl? shown;
    private bool isNarrow;

    public Shell(Section section, PreferencesFile preferences, LibraryServer server, Sections sections)
    {
        (this.preferences, this.server, this.sections) = (preferences, server, sections);
        InitializeComponent();
        noticeTimer = DispatcherQueue.CreateTimer();
        (noticeTimer.Interval, noticeTimer.IsRepeating) = (NoticeTime, false);
        noticeTimer.Tick += (_, _) => NoticeBox.Visibility = Visibility.Collapsed;
        // The button of the mouse to go back, also over a list.
        Root.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            if (e.GetCurrentPoint(null).Properties.IsXButton1Pressed) e.Handled = GoBack();
        }), handledEventsToo: true);
        foreach (var other in Enum.GetValues<Section>())
        {
            ItemOf(other).Checked += (_, _) => Choose(other);
            ItemOf(other).ChosenAgain += GoHome;
            AddShortcut(other);
        }
        ItemOf(section).IsChecked = true;
    }

    public Section Section { get; private set; }
    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;

    public event Action? FileAsked;
    public event Action? FolderAsked;
    public event Action<string>? FileChosen;
    public event Action? AppearanceChanged;
    /// <summary>With the address of a remote server, or none for the one of this computer.</summary>
    public event Action<string?>? ServerChosen;
    public event Action<Manga, Chapter[], int>? ChapterAsked;
    public event Action<ListedChapter>? ListedChapterAsked;

    private bool NeedsServer => Section != Section.Settings;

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

    private SideItem ItemOf(Section section) => (SideItem)Items.Children[(int)section];

    /// <summary>Alt and its number.</summary>
    private void AddShortcut(Section section)
    {
        var shortcut = new KeyboardAccelerator { Modifiers = VirtualKeyModifiers.Menu, Key = VirtualKey.Number1 + (int)section };
        shortcut.Invoked += (_, e) =>
        {
            ItemOf(section).IsChecked = true;
            e.Handled = true;
        };
        Root.KeyboardAccelerators.Add(shortcut);
    }

    private void Choose(Section section)
    {
        Section = section;
        ShowSide(false);
        if (IsLoaded) ShowSection();
    }

    /// <summary>To the first screen of the section.</summary>
    private void GoHome()
    {
        ShowSide(false);
        if (!screens.TryGetValue(Section, out var stack) || stack.Count == 1) return;
        while (stack.Count > 1) stack.Pop();
        ShowSection();
    }

    private void SizeWasChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width < SmallestWidth == isNarrow) return;
        isNarrow = !isNarrow;
        SideColumn.Width = new(isNarrow ? 0 : Side.Width);
        ShowSide(false);
        UpdateHeader();
    }

    /// <summary>In a wide window it is always there.</summary>
    private void ShowSide(bool isOpen)
    {
        Shade.Visibility = isNarrow && isOpen ? Visibility.Visible : Visibility.Collapsed;
        Side.Visibility = !isNarrow || isOpen ? Visibility.Visible : Visibility.Collapsed;
        if (isNarrow && isOpen) ItemOf(Section).Focus(FocusState.Programmatic);
    }

    private void ShadeWasTapped(object sender, TappedRoutedEventArgs e) => ShowSide(false);

    /// <summary>The first button of the screen: back or, in a narrow window, the sections.</summary>
    private void UpdateHeader()
    {
        if (shown is not IScreen screen) return;
        if (screens[Section].Count > 1) screen.Header.SetStart("\uE76B", Strings.Get("Back"), () => GoBack());
        else if (isNarrow) screen.Header.SetStart("\uE700", Strings.Get("Sections"), () => ShowSide(Side.Visibility == Visibility.Collapsed));
        else screen.Header.SetStart(null);
    }

    private void ShowSection()
    {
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
        UpdateHeader();
        // The settings are also where another server is chosen: they do not try again one that failed.
        if (server.State == ServerState.Stopped || NeedsServer && server.State == ServerState.Failed) server.Start();
        else ShowServer();
    }

    /// <summary>In the place of the section, until the server is ready. Then the section asks it for what it shows.</summary>
    private void ShowServer()
    {
        var isWaiting = NeedsServer && server.State != ServerState.Ready;
        ServerArea.Visibility = isWaiting ? Visibility.Visible : Visibility.Collapsed;
        if (!isWaiting)
        {
            Status.Hide();
            Reload();
        }
        else if (server.IsRemote)
        {
            if (server.State == ServerState.Failed) Status.ShowFailure(Strings.Get("CouldNotConnect"), Strings.Format("ServerAddressHelp", server.Name, Strings.Reason(server.Failure!)), server.Start);
            else Status.ShowBusy(Strings.Get("ConnectingTo"), server.Name);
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
        _ => CreateSettings(),
    };

    private SettingsPage CreateSettings()
    {
        var page = new SettingsPage(preferences.Values, server, sections, this);
        page.ServerChosen += address => ServerChosen?.Invoke(address);
        page.AppearanceChanged += () =>
        {
            preferences.Save();
            AppearanceChanged?.Invoke();
        };
        return page;
    }

    // What the screens ask

    public IReadOnlyList<string> Recent => preferences.Values.Recent;
    public void OpenFile() => FileAsked?.Invoke();
    public void OpenFolder() => FolderAsked?.Invoke();
    public void Open(string path) => FileChosen?.Invoke(path);

    public void ClearRecent()
    {
        preferences.Values.Recent.Clear();
        preferences.Save();
    }

    public void OpenManga(int id, string title) => Open(new DetailsPage(sections.Manga(id, title), this));
    public void OpenSource(Source source, string search = "") => Open(new SourcePage(sections.Source(source, search), sections.Marks, this));
    public void OpenSearch(string text, Source[] sources) => Open(new SearchPage(sections.Search(text, sources), sections.Marks, this));

    public async void AddToLibrary(MangaCard card)
    {
        if (server.Api is not { } api) return;
        var isAdded = await Try(() => api.SetInLibrary(card.Id, true));
        // Also when it failed: its button waits for the answer.
        sections.Marks.Set(card.Id, isAdded);
        if (isAdded) Notice(Strings.Format("NamedAddedToLibrary", card.Title));
    }

    public void Read(Manga manga, Chapter[] chapters, int index) => ChapterAsked?.Invoke(manga, chapters, index);
    public void Read(ListedChapter chapter) => ListedChapterAsked?.Invoke(chapter);

    public async void ManageCategories()
    {
        await Show(new CategoriesDialog(sections.Categories()));
        Reload();
    }

    public async void ChooseCategories(int manga, bool onlyIfAny)
    {
        var categories = sections.Categories(manga);
        // If they cannot be read now, there is nothing to ask either.
        if (onlyIfAny && (await categories.Load() is not null || categories.Categories.Length == 0)) return;
        // The choices stay while the categories are changed.
        while (await Show(new ChooseCategoriesDialog(categories)) == ContentDialogResult.Secondary) await Show(new CategoriesDialog(categories));
    }

    public async void Track(int manga, string title) => await Show(new TrackingDialog(sections.Tracking(manga), title));

    public async Task<ContentDialogResult> Show(ContentDialog dialog)
    {
        if (this.dialog is not null || XamlRoot is null) return ContentDialogResult.None;
        this.dialog = dialog;
        (dialog.XamlRoot, dialog.RequestedTheme) = (XamlRoot, ActualTheme);
        try { return await dialog.ShowAsync(); }
        finally { this.dialog = null; }
    }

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

    private void Tell(Exception failure) => Notice(Strings.Format("ErrorWith", Strings.Reason(failure)));

    public void Notice(string text)
    {
        (NoticeText.Text, NoticeBox.Visibility) = (text, Visibility.Visible);
        noticeTimer.Stop();
        noticeTimer.Start();
        FrameworkElementAutomationPeer.FromElement(NoticeText)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    private void NoticeWasClosed(object sender, RoutedEventArgs e) => NoticeBox.Visibility = Visibility.Collapsed;

    // Shortcuts

    private bool GoBack()
    {
        if (!screens.TryGetValue(Section, out var stack) || stack.Count == 1) return false;
        stack.Pop();
        ShowSection();
        return true;
    }

    private void BackWasPressed(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs e) 
    {
        e.Handled = true;
        if (Shade.Visibility == Visibility.Visible) ShowSide(false); else e.Handled = GoBack();
    }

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
        ItemOf(Section.Library).IsChecked = true;
        while (screens[Section.Library].Count > 1) GoBack();
        // Once it is on the screen.
        DispatcherQueue.TryEnqueue(() => (shown as IScreen)?.FocusSearch());
    }
}
