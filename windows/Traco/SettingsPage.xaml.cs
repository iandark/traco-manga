using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Browsing;
using Traco.Look;
using Traco.Server;
using Windows.System;

namespace Traco;

/// <summary>What is changed in the app, which is here, and in the server, once it says how it is.</summary>
internal sealed partial class SettingsPage : UserControl, IScreen
{
    /// <summary>The system default, and names that are the same in every language.</summary>
    private static readonly string[] ThemeNames = ["Catppuccin", "Gruvbox", "Nord", "Tokyo Night", "Dracula"];

    private readonly SettingsModel settings;
    private readonly TrackersModel trackers;
    private readonly BackupFlow backup;
    private readonly LibraryServer server;
    private readonly IShell shell;
    private readonly string? address;
    private readonly string version = typeof(App).Assembly.GetName().Version?.ToString(3) ?? "";
    /// <summary>The controls are getting the values of the server, which are not changes.</summary>
    private bool isFilling;
    private Tracker[] shownTrackers = [];

    public SettingsPage(Preferences preferences, LibraryServer server, Sections sections, IShell shell)
    {
        (settings, trackers, this.server, this.shell, address) = (sections.Settings, sections.Trackers, server, shell, preferences.Server);
        backup = new(sections.Restore, () => server.Api, shell, () => XamlRoot.ContentIslandEnvironment.AppWindowId);
        InitializeComponent();
        Fill(SchemeBox, [Strings.Get("SystemScheme"), Strings.Get("Light"), Strings.Get("Dark")], (int)preferences.Scheme, index => preferences.Scheme = (Scheme)index);
        Fill(ThemeBox, [Strings.Get("SystemDefault"), .. ThemeNames], (int)preferences.Theme, index => preferences.Theme = (ThemeName)index);
        foreach (var hours in SettingsModel.Intervals) IntervalBox.Items.Add(Strings.Get($"Interval{hours}"));
        IntervalBox.SelectionChanged += (_, _) => Save("globalUpdateInterval", SettingsModel.Intervals[Math.Max(0, IntervalBox.SelectedIndex)]);
        foreach (var (control, name, _) in Switches) control.Toggled += (_, _) => Save(name, control.IsOn);
        VersionRow.Subtitle = version;
        ServerRow.Subtitle = address ?? Strings.Get("ThisComputer");
        FolderRow.Subtitle = server.Folder;
        FolderRow.Visibility = server.IsRemote ? Visibility.Collapsed : Visibility.Visible;
    }

    public event Action? AppearanceChanged;
    /// <summary>With its address, or none for the one of this computer.</summary>
    public event Action<string?>? ServerChosen;

    public HeaderBar Header => Bar;

    private (ToggleSwitch Control, string Name, Func<ServerSettings, bool> Value)[] Switches =>
    [
        (SkipUnreadSwitch, "excludeUnreadChapters", values => values.ExcludeUnreadChapters),
        (SkipNotStartedSwitch, "excludeNotStarted", values => values.ExcludeNotStarted),
        (SkipCompletedSwitch, "excludeCompleted", values => values.ExcludeCompleted),
        (DetailsSwitch, "updateMangas", values => values.UpdateMangas),
        (DownloadSwitch, "autoDownloadNewChapters", values => values.AutoDownloadNewChapters),
        (CbzSwitch, "downloadAsCbz", values => values.DownloadAsCbz),
    ];

    public void Enter()
    {
        settings.Changed += Update;
        settings.SaveFailed += TellFailure;
        trackers.Changed += UpdateTrackers;
        Update();
        UpdateTrackers();
    }

    public void Leave()
    {
        settings.Changed -= Update;
        settings.SaveFailed -= TellFailure;
        trackers.Changed -= UpdateTrackers;
    }

    public void Load()
    {
        _ = shell.Load(settings, settings.Load());
        _ = shell.Load(trackers, trackers.Load());
        BackupGroup.IsEnabled = true;
    }

    private void TellFailure(ServerException failure) => shell.Notice(Strings.Format("ErrorSaving", Strings.Reason(failure)));

    /// <summary>In the order of the values of the enumeration.</summary>
    private void Fill(ComboBox box, string[] names, int chosen, Action<int> choose)
    {
        foreach (var name in names) box.Items.Add(name);
        box.SelectedIndex = chosen;
        box.SelectionChanged += (_, _) =>
        {
            choose(box.SelectedIndex);
            AppearanceChanged?.Invoke();
        };
    }

    // The server

    private void Update()
    {
        FailureGroup.Visibility = settings.Failure is null ? Visibility.Collapsed : Visibility.Visible;
        if (settings.Failure is { } failure) RetryRow.Subtitle = Strings.Reason(failure);
        // Until then, a change would seem to be made and would be lost.
        LibraryGroup.IsEnabled = DownloadGroup.IsEnabled = settings.Values is not null;
        if (settings.Values is not { } values) return;
        isFilling = true;
        foreach (var (control, _, value) in Switches) control.IsOn = value(values);
        IntervalBox.SelectedIndex = settings.Interval;
        isFilling = false;
        ServerVersionRow.Subtitle = settings.Version;
    }

    private void Save(string name, JsonNode value)
    {
        if (!isFilling) _ = shell.Load(settings, settings.Change(name, value));
    }

    private void UpdateTrackers()
    {
        if (trackers.Trackers.Select(tracker => (tracker.Id, tracker.IsLoggedIn)).SequenceEqual(shownTrackers.Select(tracker => (tracker.Id, tracker.IsLoggedIn)))) return;
        shownTrackers = trackers.Trackers;
        TrackerGroup.Rows.Clear();
        foreach (var tracker in shownTrackers)
        {
            var button = new Button
            {
                Style = (Style)Application.Current.Resources[tracker.IsLoggedIn ? "SmallPill" : "SmallAccentPill"], Content = Strings.Get(tracker.IsLoggedIn ? "LogOut" : "LogIn"),
            };
            AutomationProperties.SetName(button, $"{button.Content}, {tracker.Name}");
            button.Click += (_, _) => ToggleLogin(tracker);
            TrackerGroup.Rows.Add(new PreferenceRow
            {
                Title = tracker.Name, Subtitle = Strings.Get(tracker.IsLoggedIn ? "Connected" : "NotConnected"), Children = { button },
                Prefix = new Grid { CornerRadius = new(6), Children = { new CoverView { Width = 28, Height = 28, Path = tracker.Icon ?? "" } } },
            });
        }
        TrackerGroup.Update();
    }

    private async void ToggleLogin(Tracker tracker)
    {
        if (tracker.IsLoggedIn)
        {
            await shell.Try(() => trackers.LogOut(tracker.Id));
            return;
        }
        bool isDone;
        if (tracker.AuthUrl is null)
        {
            var dialog = new PasswordLoginDialog(trackers, tracker);
            await shell.Show(dialog);
            isDone = dialog.IsDone;
        }
        else
        {
            var dialog = new BrowserLoginDialog(trackers, tracker);
            await shell.Show(dialog);
            isDone = dialog.IsDone;
        }
        if (isDone) shell.Notice(Strings.Format("ConnectedTo", tracker.Name));
    }

    private async void RestoreWasClicked(object sender, RoutedEventArgs e)
    {
        RestoreRow.IsEnabled = false;
        if (await backup.Restore()) Load();
        RestoreRow.IsEnabled = true;
    }

    private async void CreateWasClicked(object sender, RoutedEventArgs e)
    {
        CreateRow.IsEnabled = false;
        await backup.Create();
        CreateRow.IsEnabled = true;
    }

    private async void ServerWasClicked(object sender, RoutedEventArgs e)
    {
        var dialog = new ServerDialog(address);
        // The same one again may have another password.
        await shell.Show(dialog);
        if (dialog.IsAccepted && (dialog.Chosen ?? address) is not null) ServerChosen?.Invoke(dialog.Chosen);
    }

    private async void VersionWasClicked(object sender, RoutedEventArgs e) => await shell.Show(new ChangelogDialog(version));
    private async void FolderWasClicked(object sender, RoutedEventArgs e) => await Launcher.LaunchFolderPathAsync(server.Folder);
    private void RetryWasClicked(object sender, RoutedEventArgs e) => Load();
}
