using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco;

/// <summary>A book is being opened, or why it did not open.</summary>
internal sealed partial class OpeningPage : UserControl
{
    public OpeningPage(string name)
    {
        InitializeComponent();
        Status.ShowBusy(detail: name);
        Loaded += (_, _) => BackButton.Focus(FocusState.Programmatic);
    }

    /// <param name="retry">Opens it again.</param>
    public OpeningPage(string title, string name, string reason, Action retry) : this(name) => Status.ShowFailure(title, $"{name}\n{reason}", retry);

    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;
    public event Action? Canceled;

    private void BackWasClicked(object sender, RoutedEventArgs e) => Canceled?.Invoke();
}
