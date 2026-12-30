using System.Net;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;

namespace Traco;

/// <summary>Where the library is: in this computer, or in another server, which has to answer before it is chosen.</summary>
internal sealed partial class ServerDialog : Sheet
{
    private readonly RadioButton here = Create("ThisComputer", "ThisComputerHelp"), other = Create("OtherServer", "OtherServerHelp");
    private readonly TextBox address = new() { Header = Strings.Get("Address"), PlaceholderText = "https://", IsSpellCheckEnabled = false };
    private readonly TextBox user = new() { Header = Strings.Get("User"), IsSpellCheckEnabled = false };
    private readonly PasswordBox password = new() { Header = Strings.Get("Password") };
    private readonly string? current;

    /// <param name="current">The address of the one in use; null: the one of this computer.</param>
    public ServerDialog(string? current) : base(Strings.Get("Server"), 420)
    {
        this.current = current;
        var remote = new StackPanel { Spacing = 12, Margin = new(28, 0, 0, 0), Children = { address, user, password, Help(Strings.Get("PasswordHelp")) } };
        Body.Children.Add(here);
        Body.Children.Add(other);
        Body.Children.Add(remote);
        (address.Text, here.IsChecked, other.IsChecked) = (current ?? "", current is null, current is not null);
        if (current is not null)
        {
            var login = ServerLogin.Read(current);
            (user.Text, password.Password) = (login.UserName, login.Password);
        }
        other.Checked += (_, _) => Update();
        here.Checked += (_, _) => Update();
        Update();
        CloseButtonText = Strings.Get("Cancel");
        SetMain(Strings.Get("Connect"), async () => IsAccepted = await Do(Connect));

        void Update() => remote.Visibility = other.IsChecked == true ? Microsoft.UI.Xaml.Visibility.Visible : Microsoft.UI.Xaml.Visibility.Collapsed;
    }

    public bool IsAccepted { get; private set; }
    /// <summary>What was chosen, if it was accepted.</summary>
    public string? Chosen { get; private set; }

    private async Task Connect()
    {
        if (here.IsChecked == true)
        {
            Chosen = null;
            if (current is not null) ServerLogin.Save(current, "", "");
            return;
        }
        var wanted = RemoteServer.Check(address.Text, RemoteServer.AllowsHttp);
        var login = new NetworkCredential(user.Text.Trim(), password.Password);
        if (login.UserName.Length > 0 && login.Password.Length == 0) throw new ServerException(ServerError.Unauthorized);
        await new Api(wanted, login.UserName, login.Password).Greet();
        if (current is not null && current != wanted) ServerLogin.Save(current, "", "");
        ServerLogin.Save(wanted, login.UserName, login.Password);
        Chosen = wanted;
    }

    private static RadioButton Create(string name, string help)
    {
        var choice = new RadioButton { GroupName = "server", Content = new StackPanel { Children = { Text(Strings.Get(name)), Help(Strings.Get(help)) } } };
        AutomationProperties.SetName(choice, Strings.Get(name));
        AutomationProperties.SetHelpText(choice, Strings.Get(help));
        return choice;
    }
}
