using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Traco.Browsing;

/// <summary>A chapter of any manga. The cover opens the manga; the rest is of the list where it is.</summary>
public sealed partial class ListedChapterView : UserControl
{
    public ListedChapterView() => InitializeComponent();

    public event Action<ListedRow>? MangaAsked;
    public event Action<ListedRow>? ActionAsked;

    public ListedRow? Row
    {
        get;
        set
        {
            if (value == field || value is null) return;
            field = value;
            Root.Ends = value.Ends;
            (Cover.Path, TitleText.Text, SubtitleText.Text, Texts.Opacity) = (value.Cover, value.Title, value.Subtitle, value.Opacity);
            AutomationProperties.SetName(CoverButton, value.OpenManga);
            ToolTipService.SetToolTip(CoverButton, value.OpenManga);
            (ActionIcon.Glyph, StateIcon.Glyph) = (value.Glyph, value.Glyph);
            (ActionButton.Visibility, StateIcon.Visibility) = value.HasAction ? (Visibility.Visible, Visibility.Collapsed) : (Visibility.Collapsed, Visibility.Visible);
            AutomationProperties.SetName(ActionButton, value.Action ?? "");
            ToolTipService.SetToolTip(ActionButton, value.Action);
        }
    }

    private void CoverWasClicked(object sender, RoutedEventArgs e) => MangaAsked?.Invoke(Row!);
    private void ActionWasClicked(object sender, RoutedEventArgs e) => ActionAsked?.Invoke(Row!);
}
