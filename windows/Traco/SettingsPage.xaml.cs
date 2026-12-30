using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Traco;

internal sealed partial class SettingsPage : UserControl
{
    /// <summary>The system default, and names that are the same in every language.</summary>
    private static readonly string[] ThemeNames = ["Catppuccin", "Gruvbox", "Nord", "Tokyo Night", "Dracula"];

    public SettingsPage(Preferences preferences)
    {
        InitializeComponent();
        Fill(SchemeBox, [Strings.Get("SystemScheme"), Strings.Get("Light"), Strings.Get("Dark")], (int)preferences.Scheme, index => preferences.Scheme = (Scheme)index);
        Fill(ThemeBox, [Strings.Get("SystemDefault"), .. ThemeNames], (int)preferences.Theme, index => preferences.Theme = (ThemeName)index);
        VersionText.Text = typeof(App).Assembly.GetName().Version?.ToString(3) ?? "";
    }

    public event Action? Changed;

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
}
