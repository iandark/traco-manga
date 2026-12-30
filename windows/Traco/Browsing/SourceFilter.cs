using System.Globalization;

namespace Traco.Browsing;

/// <summary>The languages of the sources and extensions that are shown, and whether those for adults are.</summary>
public sealed class SourceFilter(PreferencesFile file)
{
    /// <summary>Those that are not one language: always shown.</summary>
    private static readonly string[] Others = ["all", "other", "localsourcelang"];

    public event Action? Changed;

    public bool ShowsAdult
    {
        get => file.Values.ShowsAdult;
        set
        {
            if (value == file.Values.ShowsAdult) return;
            file.Values.ShowsAdult = value;
            Save();
        }
    }

    public IReadOnlyCollection<string> Languages => (IReadOnlyCollection<string>?)file.Values.Languages ?? Usual(CultureInfo.CurrentUICulture);

    public void Show(string language, bool isShown)
    {
        List<string> languages = [.. Languages.Where(other => other != language)];
        if (isShown) languages.Add(language);
        file.Values.Languages = languages;
        Save();
    }

    public bool Has(string language, bool isAdult) => (ShowsAdult || !isAdult) && (Others.Contains(language) || Languages.Contains(language));

    /// <summary>What there is to choose from: those that are shown first, and then by name.</summary>
    public string[] Choices(IEnumerable<string> known) =>
        [.. known.Concat(Languages).Except(Others).OrderBy(language => !Languages.Contains(language)).ThenBy(Name, StringComparer.CurrentCultureIgnoreCase)];

    /// <summary>Those of the user, and English.</summary>
    internal static string[] Usual(CultureInfo culture) => culture.TwoLetterISOLanguageName switch
    {
        "pt" => ["pt-BR", "pt", "en"],
        "es" => ["es", "es-419", "en"],
        var language => [.. ((string[])[language, "en"]).Distinct()],
    };

    /// <summary>In the language of Windows. Null for the ones that are not a language.</summary>
    public static string? Name(string language)
    {
        if (Others.Contains(language)) return null;
        try
        {
            var name = CultureInfo.GetCultureInfo(language, predefinedOnly: true).DisplayName;
            return char.ToUpper(name[0], CultureInfo.CurrentUICulture) + name[1..];
        }
        catch (CultureNotFoundException) { return language; }
    }

    private void Save()
    {
        file.Save();
        Changed?.Invoke();
    }
}
