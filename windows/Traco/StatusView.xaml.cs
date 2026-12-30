using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Traco;

/// <summary>In the place of what is not there: it is being loaded, it failed or there is nothing.</summary>
internal sealed partial class StatusView : UserControl
{
    /// <summary>What takes less than this does not make the ring blink.</summary>
    private static readonly TimeSpan BusyDelay = TimeSpan.FromMilliseconds(300);

    private readonly DispatcherQueueTimer busyTimer;
    private Action? retry;

    public StatusView()
    {
        InitializeComponent();
        busyTimer = DispatcherQueue.CreateTimer();
        (busyTimer.Interval, busyTimer.IsRepeating) = (BusyDelay, false);
        busyTimer.Tick += (_, _) => Body.Opacity = 1;
    }

    /// <param name="fraction">How much is done, if it is known.</param>
    public void ShowBusy(string title = "", string detail = "", double? fraction = null)
    {
        var wasBusy = Visibility == Visibility.Visible && RetryButton.Visibility == Visibility.Collapsed && Icon.Visibility == Visibility.Collapsed;
        Show(title, detail, null, null);
        Ring.IsActive = fraction is null;
        Ring.Visibility = VisibleIf(fraction is null);
        Progress.Visibility = VisibleIf(fraction is not null);
        Progress.Value = fraction ?? 0;
        if (wasBusy) return;
        Body.Opacity = 0;
        busyTimer.Start();
    }

    /// <param name="retry">What the button to try again does; without it there is no button.</param>
    public void ShowMessage(string glyph, string title, string detail, Action? retry = null)
    {
        Show(title, detail, glyph, retry);
        Ring.IsActive = false;
        (Ring.Visibility, Progress.Visibility) = (Visibility.Collapsed, Visibility.Collapsed);
        busyTimer.Stop();
        Body.Opacity = 1;
    }

    public void ShowFailure(string title, string reason, Action retry) => ShowMessage("\uE7BA", title, reason, retry);

    public void Hide()
    {
        busyTimer.Stop();
        Ring.IsActive = false;
        Visibility = Visibility.Collapsed;
    }

    private void Show(string title, string detail, string? glyph, Action? retry)
    {
        this.retry = retry;
        var isNew = TitleText.Text != title;
        (TitleText.Text, DetailText.Text, Icon.Glyph) = (title, detail, glyph ?? "");
        TitleText.Visibility = VisibleIf(title.Length > 0);
        DetailText.Visibility = VisibleIf(detail.Length > 0);
        Icon.Visibility = VisibleIf(glyph is not null);
        RetryButton.Visibility = VisibleIf(retry is not null);
        Visibility = Visibility.Visible;
        if (isNew) FrameworkElementAutomationPeer.FromElement(TitleText)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    private static Visibility VisibleIf(bool value) => value ? Visibility.Visible : Visibility.Collapsed;

    private void RetryWasClicked(object sender, RoutedEventArgs e) => retry?.Invoke();
}
