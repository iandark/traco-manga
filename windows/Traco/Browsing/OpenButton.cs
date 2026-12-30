using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Traco.Browsing;

/// <summary>Opens a book of the computer and, in its menu, a folder or one of the last ones.</summary>
internal sealed partial class OpenButton : StackPanel
{
    public OpenButton(IShell shell)
    {
        Orientation = Orientation.Horizontal;
        VerticalAlignment = VerticalAlignment.Center;
        var open = Create("\uE838", 34, Strings.Get("OpenFile"));
        open.Click += (_, _) => shell.OpenFile();
        var more = Create("\uE70D", 26, Strings.Get("OpenMore"));
        ((FontIcon)more.Content).FontSize = 11;
        var menu = new MenuFlyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight };
        menu.Opening += (_, _) => Fill(menu, shell);
        more.Flyout = menu;
        Children.Add(open);
        Children.Add(new Border { Width = 1, Height = 22, Style = (Style)Application.Current.Resources["Line"] });
        Children.Add(more);
    }

    private static Button Create(string glyph, double width, string help)
    {
        var button = new Button { Style = (Style)Application.Current.Resources["FlatIconButton"], Width = width, Content = new FontIcon { Glyph = glyph, FontSize = 16 } };
        AutomationProperties.SetName(button, help);
        ToolTipService.SetToolTip(button, help);
        return button;
    }

    private static void Fill(MenuFlyout menu, IShell shell)
    {
        menu.Items.Clear();
        Add(Strings.Get("OpenFolder"), shell.OpenFolder);
        if (shell.Recent.Count == 0) return;
        menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var path in shell.Recent.ToArray()) ToolTipService.SetToolTip(Add(Path.GetFileName(path), () => shell.Open(path)), path);
        menu.Items.Add(new MenuFlyoutSeparator());
        Add(Strings.Get("ClearRecent"), shell.ClearRecent);

        MenuFlyoutItem Add(string text, Action act)
        {
            var item = new MenuFlyoutItem { Text = text, MaxWidth = 420 };
            item.Click += (_, _) => act();
            menu.Items.Add(item);
            return item;
        }
    }
}
