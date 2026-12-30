using System.Globalization;
using Microsoft.Windows.ApplicationModel.Resources;
using Traco.Decoding;

namespace Traco;

/// <summary>The texts of the app, in the language of Windows: Strings\*\Resources.resw.</summary>
public static class Strings
{
    private static readonly ResourceLoader Loader = new();

    public static string Get(string key) => Loader.GetString(key);

    public static string Format(string key, params object[] values) => string.Format(CultureInfo.CurrentCulture, Get(key), values);

    public static string Name(ReadingMode mode) => Get($"Mode{mode}");
    public static string Name(PageFit fit) => Get($"Fit{fit}");

    /// <summary>Why a file or a page did not open.</summary>
    public static string Reason(Exception error) => Get(error switch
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
