using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco;

internal sealed partial class SettingsPage : UserControl
{
    /// <summary>The system default, and names that are the same in every language.</summary>
    private static readonly string[] ThemeNames = ["Catppuccin", "Gruvbox", "Nord", "Tokyo Night", "Dracula"];

    /// <param name="isThemeChosen">The page was built again for a theme, and the keyboard goes back to where it was chosen.</param>
    public SettingsPage(Preferences preferences, bool isThemeChosen)
    {
        InitializeComponent();
        Fill(SchemeBox, [Strings.Get("SystemScheme"), Strings.Get("Light"), Strings.Get("Dark")], (int)preferences.Scheme, index => preferences.Scheme = (Scheme)index);
        Fill(ThemeBox, [Strings.Get("SystemDefault"), .. ThemeNames], (int)preferences.Theme, index => preferences.Theme = (ThemeName)index);
        VersionText.Text = typeof(App).Assembly.GetName().Version?.ToString(3) ?? "";
        Loaded += (_, _) => (isThemeChosen ? (Control)ThemeBox : BackButton).Focus(FocusState.Programmatic);
    }

    /// <summary>What moves the window when dragged.</summary>
    public UIElement TitleBar => TitleArea;
    public event Action? Changed;
    public event Action? Closed;

    /// <summary>In the order of the values of the enumeration.</summary>
    private void Fill(ComboBox box, string[] names, int chosen, Action<int> choose)
    {
        foreach (var name in names) box.Items.Add(name);
        box.SelectedIndex = chosen;
        box.SelectionChanged += (_, _) =>
        {
            choose(box.SelectedIndex);
            Changed?.Invoke();
        };
    }

    private void BackWasClicked(object sender, RoutedEventArgs e) => Closed?.Invoke();
}
