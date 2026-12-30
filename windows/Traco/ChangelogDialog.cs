using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Traco.Look;
using Windows.System;

namespace Traco;

/// <summary>What is new in this version.</summary>
internal sealed partial class ChangelogDialog : Sheet
{
    private static readonly Uri Website = new("https://traco-manga.pages.dev");

    public ChangelogDialog(string version) : base($"Traçô {version}", 460)
    {
        var changelog = Changelog.Read();
        // Of one that is not a release yet, first what no version has.
        Add(Strings.Get("InDevelopment"), Changelog.Section(changelog, "Unreleased"));
        Add(Strings.Format("VersionNumber", version), Changelog.Section(changelog, version));
        if (Body.Children.Count == 0) Body.Children.Add(Text(Strings.Get("NoNotes")));
        PrimaryButtonText = Strings.Get("OpenWebsite");
        PrimaryButtonClick += async (_, _) => await Launcher.LaunchUriAsync(Website);
    }

    private void Add(string title, string[] lines)
    {
        if (lines.Length == 0) return;
        var section = new StackPanel { Spacing = 8 };
        var heading = new TextBlock { Text = title, FontSize = 15, FontWeight = FontWeights.Bold };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        section.Children.Add(heading);
        foreach (var line in lines)
        {
            if (line.StartsWith("### ", StringComparison.Ordinal))
                section.Children.Add(new TextBlock { Text = line[4..].ToUpperInvariant(), FontSize = 11, FontWeight = FontWeights.Bold, Opacity = 0.55, Margin = new(0, 8, 0, 0) });
            else if (line.StartsWith("- ", StringComparison.Ordinal))
            {
                // The lines of an item are aligned with its text, and not with its mark.
                var item = new Grid { ColumnSpacing = 10, ColumnDefinitions = { new() { Width = GridLength.Auto }, new() { Width = new(1, GridUnitType.Star) } } };
                var text = Marked(line[2..]);
                Grid.SetColumn(text, 1);
                item.Children.Add(new TextBlock { Text = "•", Opacity = 0.55 });
                item.Children.Add(text);
                section.Children.Add(item);
            }
            else section.Children.Add(Marked(line));
        }
        Body.Children.Add(section);
    }

    /// <summary>With what is between ` in the letters of code.</summary>
    private static TextBlock Marked(string text)
    {
        var block = Text("");
        foreach (var (index, part) in text.Split('`').Index())
        {
            var run = new Run { Text = part };
            if (index % 2 == 1) run.FontFamily = new FontFamily("Consolas");
            block.Inlines.Add(run);
        }
        return block;
    }
}
