using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Traco.Server;

namespace Traco.Look;

/// <summary>A dialog with rows, which shows what is being done and why it failed.</summary>
public abstract partial class Sheet : ContentDialog
{
    private const double Margins = 80;

    private readonly ProgressBar progress = new() { Opacity = 0 };
    private readonly TextBlock failure = new() { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Visibility = Visibility.Collapsed, Style = (Style)Application.Current.Resources["FailureText"] };
    private bool isBusy;

    protected Sheet(string title, double width)
    {
        Style = (Style)Application.Current.Resources["DefaultContentDialogStyle"];
        (Title, CloseButtonText) = (title, Strings.Get("Close"));
        AutomationProperties.SetLiveSetting(failure, AutomationLiveSetting.Assertive);
        var all = new StackPanel { Children = { progress, Body, failure } };
        Content = new ScrollViewer { Content = all, Padding = new(0, 0, 14, 0), Margin = new(0, 0, -14, 0) };
        Loading += (_, _) => all.Width = Math.Min(width, XamlRoot.Size.Width - Margins);
    }

    protected StackPanel Body { get; } = new() { Spacing = 18, Margin = new(0, 9, 0, 9) };

    /// <summary>One at a time: what is asked meanwhile is left out. Returns whether it was done.</summary>
    protected async Task<bool> Do(Func<Task> work)
    {
        if (isBusy) return false;
        SetBusy(true);
        failure.Visibility = Visibility.Collapsed;
        try
        {
            await work();
            return true;
        }
        catch (ServerException e)
        {
            Fail(Strings.Format("ErrorWith", Strings.Reason(e)));
            return false;
        }
        finally { SetBusy(false); }
    }

    protected void Fail(string reason)
    {
        (failure.Text, failure.Visibility) = (reason, Visibility.Visible);
        FrameworkElementAutomationPeer.CreatePeerForElement(failure).RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    /// <summary>The main button does this, and the dialog only closes once it is done.</summary>
    protected void SetMain(string text, Func<Task<bool>> work)
    {
        (PrimaryButtonText, DefaultButton) = (text, ContentDialogButton.Primary);
        PrimaryButtonClick += async (_, e) =>
        {
            e.Cancel = true;
            if (await work()) Hide();
        };
    }

    private void SetBusy(bool isBusy)
    {
        this.isBusy = isBusy;
        // Its place is always there, so that nothing jumps.
        (progress.IsIndeterminate, progress.Opacity) = (isBusy, isBusy ? 1 : 0);
    }

    protected static TextBlock Text(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap };
    protected static TextBlock Help(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap, FontSize = 12, Opacity = 0.55 };
}

/// <summary>A question with a text and two answers.</summary>
public sealed partial class Question : Sheet
{
    public Question(string title, string text, string answer) : base(title, 400)
    {
        (PrimaryButtonText, CloseButtonText, DefaultButton) = (answer, Strings.Get("Cancel"), ContentDialogButton.Primary);
        Body.Children.Add(Text(text));
    }
}
