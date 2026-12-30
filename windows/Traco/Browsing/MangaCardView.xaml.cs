using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Traco.Browsing;

/// <summary>A manga in a grid: its cover, with the title over it.</summary>
public sealed partial class MangaCardView : UserControl
{
    public MangaCardView() => InitializeComponent();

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
        }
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
