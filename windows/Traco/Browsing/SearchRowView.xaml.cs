using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Traco.Server;
using Windows.System;

namespace Traco.Browsing;

/// <summary>What a source found, side by side.</summary>
public sealed partial class SearchRowView : UserControl
{
    private readonly ObservableCollection<MangaCard> cards = [];

    public SearchRowView()
    {
        InitializeComponent();
        Cards.ItemsSource = cards;
    }

    public event Action<MangaCard>? MangaAsked;
    public event Action<Source>? SourceAsked;
    public event Action<MangaCard>? AddAsked;

    public SearchRow? Row
    {
        get;
        set
        {
            if (value == field || value is null) return;
            field = value;
            (Icon.Path, NameText.Text, SubtitleText.Text) = (value.Source.IconUrl ?? "", value.Name, value.Subtitle);
            AutomationProperties.SetName(Cards, value.Name);
            cards.Update(value.Cards);
        }
    }

    /// <summary>The wheel is for the list of the sources: this one would take it to go sideways, which is for Shift, or for the wheels that do it.</summary>
    private void WheelIsTurning(object sender, PointerRoutedEventArgs e) =>
        GoSideways(e.KeyModifiers.HasFlag(VirtualKeyModifiers.Shift) || e.GetCurrentPoint(null).Properties.IsHorizontalMouseWheel);

    private void PointerIsPressed(object sender, PointerRoutedEventArgs e) => GoSideways(true);

    private void GoSideways(bool can) => ScrollViewer.SetHorizontalScrollMode(Cards, can ? ScrollMode.Auto : ScrollMode.Disabled);

    private void SourceWasClicked(object sender, RoutedEventArgs e) => SourceAsked?.Invoke(Row!.Source);

    private void AddWasAsked(MangaCard card) => AddAsked?.Invoke(card);

    private void CardWasClicked(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is MangaCard card) MangaAsked?.Invoke(card);
    }

    private void CardIsShown(ListViewBase sender, ContainerContentChangingEventArgs e) => MangaCardView.Prepare(e);
}
