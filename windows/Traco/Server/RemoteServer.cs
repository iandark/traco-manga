using System.Net;

namespace Traco.Server;

/// <summary>A server that this app does not start.</summary>
/// <param name="Address">One that Check gave.</param>
/// <param name="Login">Only asked for when the server is needed. With an empty user, there is none.</param>
public sealed record RemoteServer(string Address, Func<NetworkCredential> Login)
{
    /// <summary>
    /// The address in the form in which it is kept. HTTP is only for this computer: in the network, it would show the logins of
    /// the trackers and the backups. TRACO_ALLOW_HTTP=1 is for who accepts that in a network that they trust.
    /// </summary>
    public static string Check(string text, bool allowsHttp)
    {
        // The user and the password have their own place, which is not the file of the preferences.
        if (!Uri.TryCreate(text.Trim(), UriKind.Absolute, out var address) || address.Scheme is not ("http" or "https") || address.Host.Length == 0
            || address.UserInfo.Length > 0 || address.Query.Length > 0 || address.Fragment.Length > 0) throw new ServerException(ServerError.AddressInvalid);
        var isHere = address.Host == "localhost" || IPAddress.TryParse(address.DnsSafeHost, out var ip) && IPAddress.IsLoopback(ip);
        if (address.Scheme == "http" && !isHere && !allowsHttp) throw new ServerException(ServerError.AddressInsecure);
        return address.AbsoluteUri.TrimEnd('/');
    }

    public static bool AllowsHttp => Environment.GetEnvironmentVariable("TRACO_ALLOW_HTTP") == "1";
}
