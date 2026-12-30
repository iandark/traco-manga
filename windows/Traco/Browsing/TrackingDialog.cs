using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;
using Windows.System;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Traco.Browsing;

/// <summary>A manga in each tracker: what it has of it, or the search to link it.</summary>
internal sealed partial class TrackingDialog : Sheet
{
    private readonly TrackingModel model;
    private readonly string title;
    private readonly List<RecordRows> records = [];
    private (int Tracker, int? Record)[]? shown;
    private bool isSearching;
    private int searches;
    private Task last = Task.CompletedTask;

    /// <param name="title">Of the manga, which is what is searched first.</param>
    public TrackingDialog(TrackingModel model, string title) : base(Strings.Get("Tracking"), 480)
    {
        (this.model, this.title) = (model, title);
        model.Changed += Update;
        Closed += (_, _) => model.Changed -= Update;
        Opened += (_, _) => _ = Do(async () => { if (await model.Load() is { } failure) throw failure; });
        // From the search, back to the list.
        SecondaryButtonClick += (_, e) =>
        {
            e.Cancel = true;
            EndSearch();
        };
    }

    /// <summary>What did not change on the screen stays there, with the focus where it was.</summary>
    private void Update()
    {
        if (isSearching || !model.IsLoaded) return;
        (int, int?)[] wanted = [.. model.Links.Select(link => (link.Tracker.Id, link.Record?.Id))];
        if (shown is null || !wanted.SequenceEqual(shown)) Build();
        shown = wanted;
        foreach (var (rows, record) in records.Zip(model.Links.Select(link => link.Record).OfType<TrackRecord>())) rows.Show(record);
    }

    private void Build()
    {
        Body.Children.Clear();
        records.Clear();
        if (model.Links.Length == 0)
        {
            Body.Children.Add(new PreferenceGroup { Rows = { new PreferenceRow { Title = Strings.Get("NoTrackers"), Subtitle = Strings.Get("NoTrackersHelp") } } });
            return;
        }
        foreach (var (tracker, record) in model.Links)
        {
            var group = new PreferenceGroup { Title = tracker.Name };
            if (record is null)
            {
                var link = new RowButton { Title = Strings.Get("NotLinked"), Subtitle = Strings.Get("NotLinkedHelp"), Glyph = "\uE721" };
                link.Click += (_, _) => Search(tracker);
                group.Rows.Add(link);
            }
            else records.Add(new(group, tracker, record, model, change => last = Change(last, change)));
            Body.Children.Add(group);
        }
    }

    /// <summary>In order, as each control already shows what was chosen in it. If it fails, they show again what the tracker has.</summary>
    private async Task Change(Task previous, Func<Task> change)
    {
        await previous;
        if (!await Do(change)) Update();
    }

    private void EndSearch()
    {
        (isSearching, shown, SecondaryButtonText, Title) = (false, null, "", Strings.Get("Tracking"));
        searches++;
        Update();
    }

    private void Search(Tracker tracker)
    {
        (isSearching, Title, SecondaryButtonText) = (true, Strings.Format("LinkOn", tracker.Name), Strings.Get("Back"));
        var entry = new SearchEntry { Placeholder = Strings.Get("LinkSearch"), Text = title };
        var results = new PreferenceGroup();
        Body.Children.Clear();
        Body.Children.Add(entry);
        Body.Children.Add(results);
        entry.Submitted += Find;
        Find(title);
        entry.FocusText();

        async void Find(string text)
        {
            if (text.Length == 0) return;
            // Only the newest one counts.
            var mine = ++searches;
            FoundTrack[] found = [];
            var ring = new ProgressRing { Width = 24, Height = 24 };
            Fill([new PreferenceRow { Title = Strings.Format("SearchFor", text), Children = { ring } }]);
            var failure = "";
            try { found = await model.Search(tracker, text); }
            catch (ServerException e) { failure = Strings.Format("ErrorWith", Strings.Reason(e)); }
            if (mine != searches) return;
            Fill(failure.Length > 0 ? [new PreferenceRow { Title = failure }]
                : found.Length == 0 ? [new PreferenceRow { Title = Strings.Get("NothingFound") }] : [.. found.Select(Create)]);
        }

        void Fill(UIElement[] rows)
        {
            results.Rows.Clear();
            foreach (var row in rows) results.Rows.Add(row);
            results.Update();
        }

        UIElement Create(FoundTrack found)
        {
            var row = new RowButton
            {
                Title = found.Title,
                Subtitle = string.Join(" · ", ((string?[])[found.PublishingType, found.StartDate, found.TotalChapters > 0 ? Strings.Count("Chapters", found.TotalChapters) : null])
                    .Where(text => !string.IsNullOrEmpty(text))),
            };
            if (!string.IsNullOrEmpty(found.CoverUrl))
                row.Row.Prefix = new Grid { CornerRadius = new(6), Children = { new CoverView { Width = 40, Height = 60, Path = found.CoverUrl } } };
            row.Click += async (_, _) =>
            {
                if (await Do(() => model.Link(tracker, found))) EndSearch();
            };
            return row;
        }
    }

    /// <summary>What a tracker has of the manga.</summary>
    private sealed class RecordRows
    {
        /// <summary>Only once the number stops changing.</summary>
        private static readonly TimeSpan ChapterDelay = TimeSpan.FromMilliseconds(700);
        private const double MostChapters = 100_000;

        private readonly Tracker tracker;
        private readonly PreferenceRow titleRow = new(), chapterRow = new() { Title = Strings.Get("ChaptersRead") };
        private readonly ComboBox status = new() { MinWidth = 160 }, score = new() { MinWidth = 100 };
        private readonly NumberBox chapter = new() { Minimum = 0, SmallChange = 1, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline, MinWidth = 150 };
        private readonly Button site;
        private readonly DispatcherQueueTimer timer;
        private TrackRecord record;
        private bool isFilling;

        public RecordRows(PreferenceGroup group, Tracker tracker, TrackRecord first, TrackingModel model, Action<Func<Task>> change)
        {
            (this.tracker, record) = (tracker, first);
            site = Create("\uE774", "OpenOnSite", async () => { if (record.WebPage is { } page) await Launcher.LaunchUriAsync(page); });
            titleRow.Children.Add(site);
            titleRow.Children.Add(Create("\uE74D", "Unlink", () => change(() => model.Unlink(record))));
            foreach (var other in tracker.Statuses) status.Items.Add(NameOf(other.Name));
            foreach (var other in tracker.Scores) score.Items.Add(other);
            status.SelectionChanged += (_, _) =>
            {
                if (!isFilling && status.SelectedIndex >= 0) change(() => model.SetStatus(record, tracker.Statuses[status.SelectedIndex].Value));
            };
            score.SelectionChanged += (_, _) =>
            {
                if (!isFilling && score.SelectedIndex >= 0) change(() => model.SetScore(record, tracker.Scores[score.SelectedIndex]));
            };
            timer = chapter.DispatcherQueue.CreateTimer();
            (timer.Interval, timer.IsRepeating) = (ChapterDelay, false);
            timer.Tick += (_, _) => change(() => model.SetChapter(record, chapter.Value));
            chapter.ValueChanged += (_, _) =>
            {
                if (isFilling) return;
                timer.Stop();
                // Left empty, there is nothing to save.
                if (!double.IsNaN(chapter.Value)) timer.Start();
            };
            chapterRow.Children.Add(chapter);
            foreach (var row in (PreferenceRow[])[titleRow, new() { Title = Strings.Get("TrackStatus"), Children = { status } }, chapterRow, new() { Title = Strings.Get("Score"), Children = { score } }])
                group.Rows.Add(row);
        }

        public void Show(TrackRecord record)
        {
            this.record = record;
            isFilling = true;
            titleRow.Title = record.Title;
            site.Visibility = record.WebPage is null ? Visibility.Collapsed : Visibility.Visible;
            status.SelectedIndex = Array.FindIndex(tracker.Statuses, other => other.Value == record.Status);
            score.SelectedIndex = Array.IndexOf(tracker.Scores, record.DisplayScore);
            chapterRow.Subtitle = record.TotalChapters > 0 ? Strings.Format("OfTotal", record.TotalChapters) : "";
            chapter.Maximum = record.TotalChapters > 0 ? Math.Max(record.TotalChapters, record.LastChapterRead) : MostChapters;
            // One being written stays.
            if (!timer.IsRunning) chapter.Value = record.LastChapterRead;
            isFilling = false;
        }

        private static Button Create(string glyph, string help, Action act)
        {
            var button = new Button { Style = (Style)Application.Current.Resources["FlatIconButton"], Content = new FontIcon { Glyph = glyph, FontSize = 15 } };
            AutomationProperties.SetName(button, Strings.Get(help));
            ToolTipService.SetToolTip(button, Strings.Get(help));
            button.Click += (_, _) => act();
            return button;
        }

        /// <summary>The trackers name them in English.</summary>
        private static string NameOf(string status) => status.ToLowerInvariant() switch
        {
            "reading" => Strings.Get("TrackReading"),
            "completed" => Strings.Get("TrackCompleted"),
            "on hold" or "paused" => Strings.Get("TrackPaused"),
            "dropped" => Strings.Get("TrackDropped"),
            "plan to read" or "planning" or "want to read" => Strings.Get("TrackPlanned"),
            "rereading" or "repeating" => Strings.Get("TrackRereading"),
            _ => status,
        };
    }
}
