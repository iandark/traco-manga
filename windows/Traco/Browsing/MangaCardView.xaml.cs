using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Traco.Browsing;

/// <summary>A manga in a grid: its cover, with the title over it.</summary>
public sealed partial class MangaCardView : UserControl
{
    public MangaCardView() => InitializeComponent();

    /// <summary>To the library.</summary>
    public event Action<MangaCard>? AddAsked;

    public MangaCard? Card
    {
        get;
        set
        {
            if (value == field || value is null) return;
            field = value;
            (Cover.Path, TitleText.Text, CaptionText.Text) = (value.Cover, value.Title, value.Caption);
            (UnreadText.Text, DownloadText.Text) = (value.Unread.ToString(), value.Downloads.ToString());
            (CaptionText.Visibility, UnreadBadge.Visibility, DownloadBadge.Visibility) =
                (VisibleIf(value.HasCaption), VisibleIf(value.HasUnread), VisibleIf(value.HasDownloads));
            LibraryBadge.Visibility = VisibleIf(value.InLibrary == true);
            Cover.Opacity = value.InLibrary == true ? 0.55 : 1;
            // Most of the cards never need it.
            if (value.InLibrary == false) FindName(nameof(AddButton));
            if (AddButton is not null) (AddButton.Visibility, AddButton.IsEnabled) = (VisibleIf(value.InLibrary == false), true);
        }
    }

    private void PointerHasCome(object sender, PointerRoutedEventArgs e) => Ring.Opacity = 1;
    private void PointerHasGone(object sender, PointerRoutedEventArgs e) => Ring.Opacity = 0;

    private void AddWasClicked(object sender, RoutedEventArgs e)
    {
        AddButton.IsEnabled = false;
        AddAsked?.Invoke(Card!);
    }

    private static Visibility VisibleIf(bool value) => value ? Visibility.Visible : Visibility.Collapsed;

    /// <summary>What a grid tells of a card.</summary>
    internal static void Prepare(ContainerContentChangingEventArgs e)
    {
        if (e.InRecycleQueue || e.Item is not MangaCard card) return;
        AutomationProperties.SetName(e.ItemContainer, card.Description);
        ToolTipService.SetToolTip(e.ItemContainer, card.Tip);
    }
}
