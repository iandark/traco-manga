using System.Text.RegularExpressions;

namespace Traco.Server;

/// <summary>Why the server did not do what was asked. Each one has a text in the resources, as Server and its name.</summary>
public enum ServerError
{
    /// <summary>The words of the server.</summary>
    Message,
    InvalidResponse,
    NotSaved,
    NoPages,
    ChapterGone,
    // The server itself
    Stopped,
    NotAnswering,
    DownloadFailed,
    WrongDownload,
    /// <summary>The user or the password.</summary>
    Unauthorized,
    AddressInvalid,
    AddressInsecure,
    LoginTimedOut,
    RestoreFailed,
    RestoreStalled,
    /// <summary>It started again since, and what ran in it stopped with it.</summary>
    RestoreGone,
    // The site of a source
    NoInternet,
    SiteNotFound,
    SiteSlow,
    SiteUnreachable,
    SiteCertificate,
    SiteCloudflare,
    SiteDenied,
    SitePageNotFound,
    SiteTooManyRequests,
    SiteFailing,
    SiteError,
}

public sealed partial class ServerException(ServerError error, object? detail = null) : Exception($"{error} {detail}")
{
    private const int LongestMessage = 160;

    public ServerError Error => error;
    /// <summary>What goes in the text of the error, if anything.</summary>
    public object? Detail => detail;

    /// <summary>
    /// The reason in an error of the server. The ones of a source arrive as the Kotlin exception with its stack trace, and
    /// the real reason is usually in an inner cause, not in the first line.
    /// </summary>
    public static ServerException From(string message)
    {
        if (Has("Network is unreachable", "No address associated with hostname")) return new(ServerError.NoInternet);
        if (Has("UnknownHostException", "Name or service not known", "Unable to resolve host", "No such host is known")) return new(ServerError.SiteNotFound);
        if (Has("SocketTimeoutException", "timed out", "timeout")) return new(ServerError.SiteSlow);
        if (Has("ConnectException", "Connection refused", "Failed to connect", "No route to host")) return new(ServerError.SiteUnreachable);
        if (Has("SSLHandshakeException", "SSLPeerUnverifiedException", "CertPathValidatorException")) return new(ServerError.SiteCertificate);
        if (Has("Cloudflare", "cloudflare")) return new(ServerError.SiteCloudflare);
        if (HttpError().Match(message) is { Success: true } match)
        {
            var code = int.Parse(match.Groups[1].ValueSpan);
            return code switch
            {
                403 => new(ServerError.SiteDenied),
                404 => new(ServerError.SitePageNotFound),
                429 => new(ServerError.SiteTooManyRequests),
                >= 500 => new(ServerError.SiteFailing, code),
                _ => new(ServerError.SiteError, code),
            };
        }
        return new(ServerError.Message, FirstLine(message));

        bool Has(params ReadOnlySpan<string> texts)
        {
            foreach (var text in texts)
                if (message.Contains(text, StringComparison.Ordinal)) return true;
            return false;
        }
    }

    /// <summary>Without the prefix of GraphQL or the class of the exception ("java.io.IOException: ").</summary>
    private static string FirstLine(string message)
    {
        var line = message.Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? message;
        if (line.IndexOf(") : ", StringComparison.Ordinal) is >= 0 and var prefix) line = line[(prefix + 4)..];
        if (line.IndexOf(": ", StringComparison.Ordinal) is > 0 and var colon && line[..colon].Contains('.') && !line[..colon].Contains(' ')) line = line[(colon + 2)..];
        return line.Length > LongestMessage ? line[..LongestMessage] + "…" : line;
    }

    [GeneratedRegex(@"HTTP error (\d{3})")]
    private static partial Regex HttpError();
}
