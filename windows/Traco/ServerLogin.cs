using System.Net;
using System.Runtime.InteropServices;
using Windows.Security.Credentials;

namespace Traco;

/// <summary>The user and the password of a remote server, which only Windows keeps. Each address has its own.</summary>
internal static class ServerLogin
{
    private const int NotFound = unchecked((int)0x80070490);

    /// <summary>Empty if there is none.</summary>
    public static NetworkCredential Read(string address)
    {
        if (Find(address) is not { } saved) return new("", "");
        saved.RetrievePassword();
        return new(saved.UserName, saved.Password);
    }

    /// <summary>In the place of the one that there was. With an empty user, only that one goes.</summary>
    public static void Save(string address, string user, string password)
    {
        var vault = new PasswordVault();
        if (Find(address) is { } old) vault.Remove(old);
        if (user.Length > 0) vault.Add(new(Name(address), user, password));
    }

    private static string Name(string address) => $"Traçô {address}";

    private static PasswordCredential? Find(string address)
    {
        // Windows fails when there is none.
        try { return new PasswordVault().FindAllByResource(Name(address)).FirstOrDefault(); }
        catch (COMException e) when (e.HResult == NotFound) { return null; }
    }
}
