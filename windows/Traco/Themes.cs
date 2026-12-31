using System.Diagnostics;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;
using WinRT;

namespace Traco;

/// <summary>
/// The color themes, which are those of linux/src/theme.rs. Their brushes stand before those of the controls of Windows, which are
/// never changed: Windows does not let a brush change after its first use. High contrast is left as Windows has it.
/// </summary>
internal static class Themes
{
    private sealed record Palette(uint Window, uint Side, uint Card, uint Popover, uint Text, uint Accent, uint OnAccent, uint AccentText, uint Red)
    {
        /// <summary>Between the rows of a card: in the dark ones, what is behind it.</summary>
        public uint Divider => (Window >> 8 & 0xff) < 0x80 ? Window : Mix(Text, Card, 0.1);
        public uint CardHover => Mix(Text, Card, 0.05);

        private static uint Mix(uint over, uint under, double opacity)
        {
            uint mixed = 0;
            for (var shift = 0; shift < 24; shift += 8)
                mixed |= (uint)Math.Round((over >> shift & 0xff) * opacity + (under >> shift & 0xff) * (1 - opacity)) << shift;
            return mixed;
        }
    }

    private static readonly Dictionary<ThemeName, (Palette Light, Palette Dark)> Palettes = new()
    {
        // The colors of libadwaita, which are those of the app in Linux until another theme is chosen.
        [ThemeName.System] = (new(0xfafafb, 0xebebed, 0xffffff, 0xffffff, 0x323237, 0x3584e4, 0xffffff, 0x0461be, 0xc30000),
                              new(0x222226, 0x2e2e32, 0x343437, 0x36363a, 0xffffff, 0x3584e4, 0xffffff, 0x81d0ff, 0xff938c)),
        [ThemeName.Catppuccin] = (new(0xeff1f5, 0xe6e9ef, 0xf8f9fb, 0xf8f9fb, 0x4c4f69, 0x8839ef, 0xeff1f5, 0x8839ef, 0xd20f39),
                                  new(0x1e1e2e, 0x181825, 0x313244, 0x313244, 0xcdd6f4, 0xcba6f7, 0x11111b, 0xcba6f7, 0xf38ba8)),
        [ThemeName.Gruvbox] = (new(0xfbf1c7, 0xebdbb2, 0xf9f5d7, 0xf9f5d7, 0x3c3836, 0xd65d0e, 0xfbf1c7, 0xaf3a03, 0x9d0006),
                               new(0x282828, 0x1d2021, 0x3c3836, 0x3c3836, 0xebdbb2, 0xd65d0e, 0xfbf1c7, 0xfe8019, 0xfb4934)),
        [ThemeName.Nord] = (new(0xeceff4, 0xe5e9f0, 0xf8f9fb, 0xf8f9fb, 0x2e3440, 0x5e81ac, 0xeceff4, 0x5e81ac, 0xbf616a),
                            new(0x2e3440, 0x3b4252, 0x3b4252, 0x434c5e, 0xeceff4, 0x5e81ac, 0xeceff4, 0x88c0d0, 0xbf616a)),
        [ThemeName.TokyoNight] = (new(0xe1e2e7, 0xd0d5e3, 0xeeeef1, 0xeeeef1, 0x3760bf, 0x2e7de9, 0xffffff, 0x2e7de9, 0xf52a65),
                                  new(0x1a1b26, 0x16161e, 0x24283b, 0x24283b, 0xc0caf5, 0x7aa2f7, 0x1a1b26, 0x7aa2f7, 0xf7768e)),
        [ThemeName.Dracula] = (new(0xfffbeb, 0xf5f0dc, 0xfffdf5, 0xfffdf5, 0x1f1f1f, 0x644ac9, 0xfffbeb, 0x644ac9, 0xcb3a2a),
                               new(0x282a36, 0x21222c, 0x343746, 0x44475a, 0xf8f8f2, 0xbd93f9, 0x282a36, 0xbd93f9, 0xff5555)),
    };

    private static readonly (string Key, Func<Palette, uint> Color, double Opacity)[] Painted =
    [
        ("SolidBackgroundFillColorBaseBrush", palette => palette.Window, 1),
        ("ApplicationPageBackgroundThemeBrush", palette => palette.Window, 1),
        ("SolidBackgroundFillColorSecondaryBrush", palette => palette.Side, 1),
        ("LayerFillColorDefaultBrush", palette => palette.Window, 1),
        // Of the dialogs: white in the light variant of Windows, as the cards in them.
        ("LayerFillColorAltBrush", palette => palette.Text, 0.05),
        ("CardBackgroundFillColorDefaultBrush", palette => palette.Card, 1),
        ("CardStrokeColorDefaultBrush", palette => palette.Text, 0.12),
        ("DividerStrokeColorDefaultBrush", palette => palette.Text, 0.12),
        ("TextFillColorPrimaryBrush", palette => palette.Text, 1),
        ("TextFillColorSecondaryBrush", palette => palette.Text, 0.6),
        ("TextFillColorTertiaryBrush", palette => palette.Text, 0.5),
        ("ControlFillColorDefaultBrush", palette => palette.Text, 0.1),
        ("ControlFillColorSecondaryBrush", palette => palette.Text, 0.15),
        ("ControlFillColorTertiaryBrush", palette => palette.Text, 0.2),
        ("SubtleFillColorSecondaryBrush", palette => palette.Text, 0.09),
        ("SubtleFillColorTertiaryBrush", palette => palette.Text, 0.05),
        ("AccentFillColorDefaultBrush", palette => palette.Accent, 1),
        ("AccentFillColorSecondaryBrush", palette => palette.Accent, 0.9),
        ("AccentFillColorTertiaryBrush", palette => palette.Accent, 0.8),
        ("AccentTextFillColorPrimaryBrush", palette => palette.AccentText, 1),
        // Windows would take these from its own accent color.
        ("AccentFillColorSelectedTextBackgroundBrush", palette => palette.Accent, 1),
        ("TextControlBorderBrushFocused", palette => palette.Accent, 1),
        ("TextOnAccentFillColorPrimaryBrush", palette => palette.OnAccent, 1),
        ("TextOnAccentFillColorSecondaryBrush", palette => palette.OnAccent, 0.8),
        ("SystemFillColorCriticalBrush", palette => palette.Red, 1),
        // Instead of the translucent material, which would mix them with what is behind.
        ("AcrylicInAppFillColorDefaultBrush", palette => palette.Popover, 1),
        ("DesktopAcrylicTransparentBrush", palette => palette.Popover, 1),
    ];

    /// <summary>Those of Colors.xaml.</summary>
    private static readonly (string Key, Func<Palette, uint> Color, double Opacity)[] Own =
    [
        ("AccentSoftBrush", palette => palette.Accent, 0.24),
        ("CardHoverBrush", palette => palette.CardHover, 1),
        ("CardDividerBrush", palette => palette.Divider, 1),
        ("InfoBackgroundBrush", palette => palette.Text, 0.025),
    ];

    private static ThemeName? applied;
    private static ResourceDictionary? current;
    /// <summary>The names of each brush, as the controls use most of them by others, such as ComboBoxForeground.</summary>
    private static ILookup<string, string>? names;

    /// <summary>What is already on the screen keeps the old colors, and has to be built again. Says whether anything changed.</summary>
    public static bool Apply(ThemeName name)
    {
        if (name == applied) return false;
        var resources = Application.Current.Resources.MergedDictionaries;
        if (current is not null) resources.Remove(current);
        var (light, dark) = Palettes[name];
        current = new();
        current.ThemeDictionaries["Light"] = Brushes(light);
        current.ThemeDictionaries["Dark"] = Brushes(dark);
        // Without it, high contrast would take the dark ones.
        current.ThemeDictionaries["HighContrast"] = new ResourceDictionary();
        resources.Add(current);
        applied = name;
        return true;
    }

    private static ResourceDictionary Brushes(Palette palette)
    {
        names ??= ReadNames();
        var brushes = new ResourceDictionary();
        foreach (var (key, color, opacity) in Painted)
        {
            var brush = new SolidColorBrush(Rgb(color(palette), opacity));
            brushes[key] = brush;
            foreach (var name in names[key]) brushes[name] = brush;
        }
        foreach (var (key, color, opacity) in Own) brushes[key] = new SolidColorBrush(Rgb(color(palette), opacity));
        return brushes;
    }

    /// <summary>From a list made in advance: to look for them takes 18 ms at each start.</summary>
    private static ILookup<string, string> ReadNames()
    {
        using var list = typeof(Themes).Assembly.GetManifestResourceStream("BrushNames.txt")!;
        var read = new StreamReader(list).ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries)
            .Select(line => line.TrimEnd().Split(": "))
            .SelectMany(line => line[1].Split(' '), (line, name) => (Key: line[0], Name: name))
            .ToLookup(entry => entry.Key, entry => entry.Name);
        CheckNames(read);
        return read;
    }

    /// <summary>Another version of WinUI may have others. In development only, as it is slow.</summary>
    [Conditional("DEBUG")]
    private static void CheckNames(ILookup<string, string> read)
    {
        var found = string.Concat(FindNames().OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => $"{group.Key}: {string.Join(' ', group.Order(StringComparer.Ordinal))}\n"));
        var known = string.Concat(read.Select(group => $"{group.Key}: {string.Join(' ', group)}\n"));
        if (found == known) return;
        var file = Path.Combine(Path.GetTempPath(), "BrushNames.txt");
        File.WriteAllText(file, found);
        throw new InvalidOperationException($"Look/BrushNames.txt is of another version of WinUI. The new one is in {file}.");
    }

    private static ILookup<string, string> FindNames()
    {
        // Not the ones in use: reading all of them gives both variants the colors of the current one.
        var variants = new XamlControlsResources().ThemeDictionaries;
        var dark = variants["Default"].As<ResourceDictionary>();
        // For the same reason, the other names lead to the brushes of the current variant, whatever it is.
        var keys = new Dictionary<object, string>();
        foreach (var variant in (ResourceDictionary[])[dark, variants["Light"].As<ResourceDictionary>()])
        {
            foreach (var (key, _, _) in Painted) keys[variant[key]] = key;
        }
        return dark.Where(entry => entry.Value is not null && keys.ContainsKey(entry.Value))
            .ToLookup(entry => keys[entry.Value], entry => (string)entry.Key);
    }

    private static Color Rgb(uint value, double opacity = 1) =>
        ColorHelper.FromArgb((byte)Math.Round(opacity * 255), (byte)(value >> 16), (byte)(value >> 8), (byte)value);
}
