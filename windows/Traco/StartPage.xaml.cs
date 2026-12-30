using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco;

/// <summary>Where a book is chosen. It also tells that one is being opened, or why it did not open.</summary>
internal sealed partial class StartPage : UserControl
{
    private Action? retry;

    public StartPage(IReadOnlyList<string> recent)
    {
        InitializeComponent();
        foreach (var path in recent) RecentList.Children.Add(CreateRecent(path));
        RecentTitle.Visibility = recent.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        Loaded += (_, _) => (Status.Visibility == Visibility.Visible ? BackButton : OpenButton).Focus(FocusState.Programmatic);
    }

    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;
    public event Action? FileAsked;
    public event Action? FolderAsked;
    public event Action? SettingsAsked;
    public event Action? Canceled;
    public event Action? Cleared;
    public event Action<string>? Chosen;

    public void ShowOpening(string name)
    {
        ShowStatus("", name, "");
        Ring.IsActive = true;
        (StatusTitle.Visibility, Warning.Visibility, RetryButton.Visibility) = (Visibility.Collapsed, Visibility.Collapsed, Visibility.Collapsed);
    }

    public void ShowFailure(string name, string reason, Action retry)
    {
        this.retry = retry;
        ShowStatus(Strings.Get("CouldNotOpen"), name, reason);
        Ring.Visibility = Visibility.Collapsed;
    }

    public void Notice(string text) => (NoticeBar.Message, NoticeBar.IsOpen) = (text, true);

    private void ShowStatus(string title, string name, string reason)
    {
        (StatusTitle.Text, StatusName.Text, StatusReason.Text) = (title, name, reason);
        (Status.Visibility, Choices.Visibility) = (Visibility.Visible, Visibility.Collapsed);
    }

    private Button CreateRecent(string path)
    {
        var name = new TextBlock { Text = Path.GetFileName(path), TextTrimming = TextTrimming.CharacterEllipsis };
        var folder = new TextBlock
        {
            Text = Path.GetDirectoryName(path), TextTrimming = TextTrimming.CharacterEllipsis, Opacity = 0.7,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
        };
        var button = new Button
        {
            Content = new StackPanel { Children = { name, folder } }, Padding = new(12, 8, 12, 8),
            HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
        };
        button.Click += (_, _) => Chosen?.Invoke(path);
        return button;
    }

    private void FileWasClicked(object sender, RoutedEventArgs e) => FileAsked?.Invoke();
    private void FolderWasClicked(object sender, RoutedEventArgs e) => FolderAsked?.Invoke();
    private void SettingsWasClicked(object sender, RoutedEventArgs e) => SettingsAsked?.Invoke();
    private void BackWasClicked(object sender, RoutedEventArgs e) => Canceled?.Invoke();
    private void RetryWasClicked(object sender, RoutedEventArgs e) => retry?.Invoke();

    private void ClearWasClicked(object sender, RoutedEventArgs e)
    {
        Cleared?.Invoke();
        RecentList.Children.Clear();
        RecentTitle.Visibility = Visibility.Collapsed;
    }
}
