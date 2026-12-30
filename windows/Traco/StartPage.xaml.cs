using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco;

/// <summary>Where a book of the computer is chosen.</summary>
internal sealed partial class StartPage : UserControl
{
    public StartPage(IReadOnlyList<string> recent)
    {
        InitializeComponent();
        foreach (var path in recent) RecentList.Children.Add(CreateRecent(path));
        RecentTitle.Visibility = recent.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    public event Action? FileAsked;
    public event Action? FolderAsked;
    public event Action? Cleared;
    public event Action<string>? Chosen;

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

    private void ClearWasClicked(object sender, RoutedEventArgs e)
    {
        Cleared?.Invoke();
        RecentList.Children.Clear();
        RecentTitle.Visibility = Visibility.Collapsed;
    }
}
