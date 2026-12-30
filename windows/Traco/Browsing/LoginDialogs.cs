using System.Net;
using Microsoft.UI.Xaml.Controls;
using Traco.Look;
using Traco.Server;
using Windows.System;

namespace Traco.Browsing;

/// <summary>The login in a tracker with a user and a password. The app does not keep them: the server has the login.</summary>
internal sealed partial class PasswordLoginDialog : Sheet
{
    public PasswordLoginDialog(TrackersModel trackers, Tracker tracker) : base(Strings.Format("LogInTo", tracker.Name), 360)
    {
        var user = new TextBox { Header = Strings.Get("UserOrEmail"), IsSpellCheckEnabled = false };
        var password = new PasswordBox { Header = Strings.Get("Password") };
        Body.Children.Add(user);
        Body.Children.Add(password);
        CloseButtonText = Strings.Get("Cancel");
        SetMain(Strings.Get("LogIn"), async () => IsDone = user.Text.Length > 0 && password.Password.Length > 0 && await Do(() => trackers.LogIn(tracker.Id, user.Text.Trim(), password.Password)));
    }

    public bool IsDone { get; private set; }
}

/// <summary>Waits for the login in the page of a tracker, in the browser.</summary>
internal sealed partial class BrowserLoginDialog : Sheet
{
    private readonly CancellationTokenSource cancellation = new();

    public BrowserLoginDialog(TrackersModel trackers, Tracker tracker) : base(Strings.Format("LogInTo", tracker.Name), 380)
    {
        Body.Children.Add(Text(Strings.Get("AuthorizeHelp")));
        CloseButtonText = Strings.Get("Cancel");
        Closed += (_, _) => cancellation.Cancel();
        Opened += async (_, _) =>
        {
            try { IsDone = await Do(() => LogIn(trackers, tracker)); }
            catch (OperationCanceledException) { return; }
            if (IsDone) Hide();
        };
    }

    public bool IsDone { get; private set; }

    private async Task LogIn(TrackersModel trackers, Tracker tracker)
    {
        using var login = new TrackerLogin($"""
            <!doctype html><meta charset="utf-8"><title>Traçô</title>
            <body style="font-family:sans-serif;background:#16181d;color:#e8eaf0;display:grid;place-items:center;height:100vh;margin:0">
            <div style="text-align:center"><h2>{WebUtility.HtmlEncode(Strings.Get("AnswerReceived"))}</h2><p>{WebUtility.HtmlEncode(Strings.Get("AnswerReceivedHelp"))}</p></div>
            """);
        if (!await Launcher.LaunchUriAsync(login.Page(tracker.AuthUrl!))) throw new ServerException(ServerError.Message, Strings.Get("CouldNotOpenBrowser"));
        // Once sent, the login counts, even if the dialog is closed meanwhile.
        await trackers.LogIn(tracker.Id, await login.Wait(cancellation.Token));
    }
}
