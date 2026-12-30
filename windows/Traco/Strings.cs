using System.Globalization;
using Microsoft.Windows.ApplicationModel.Resources;
using Traco.Browsing;
using Traco.Decoding;
using Traco.Server;

namespace Traco;

/// <summary>The texts of the app, in the language of Windows: Strings\*\Resources.resw.</summary>
public static class Strings
{
    private static readonly ResourceLoader Loader = new();

    public static string Get(string key) => Loader.GetString(key);

    public static string Format(string key, params object[] values) => string.Format(CultureInfo.CurrentCulture, Get(key), values);

    /// <summary>With the text for one, or for the other numbers.</summary>
    public static string Count(string key, int count) => Format(count == 1 ? $"One{key.TrimEnd('s')}" : key, count);

    /// <summary>Within the last week, how long ago; before that, the date.</summary>
    public static string Day(DateTimeOffset time)
    {
        var date = time.LocalDateTime.Date;
        return (DateTime.Today - date).Days switch
        {
            0 => Get("Today"),
            1 => Get("Yesterday"),
            > 1 and < 7 and var days => Format("DaysAgo", days),
            _ => date.ToString("d", CultureInfo.CurrentCulture),
        };
    }

    /// <summary>Of a source or an extension.</summary>
    public static string Language(string code) => SourceFilter.Name(code) ?? Get($"Language_{code}");

    public static string Name(Source source) => source.IsLocal ? Get("LocalSource") : source.DisplayName;
    public static string Name(ReadingMode mode) => Get($"Mode{mode}");
    public static string Name(PageFit fit) => Get($"Fit{fit}");

    /// <summary>Why a file or a page did not open.</summary>
    public static string Reason(Exception error) => error is ServerException { Error: var kind, Detail: var detail }
        ? Format($"Server{kind}", detail ?? "") : Get(error switch
    {
        DecoderException { Error: DecoderError.Stopped } => "ErrorTooLarge",
        DecoderException { Error: DecoderError.Unprotected } => "ErrorService",
        DecoderException { Error: var known } => $"Error{known}",
        FileNotFoundException or DirectoryNotFoundException or DriveNotFoundException => "ErrorNotFound",
        IOException or UnauthorizedAccessException => "ErrorRead",
        System.ComponentModel.Win32Exception => "ErrorService",
        _ => "ErrorShow",
    });
}
