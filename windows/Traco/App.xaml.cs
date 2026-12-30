using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Windows.ApplicationModel.Activation;

namespace Traco;

public sealed partial class App : Application
{
    private MainWindow? window;

    public App() => InitializeComponent();

    protected override void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        window = new MainWindow();
        window.Activate();
        if (FileToOpen() is { } path) window.Open(path);
    }

    /// <summary>The file chosen in the File Explorer, or given in the command line.</summary>
    private static string? FileToOpen() =>
        AppInstance.GetCurrent().GetActivatedEventArgs() is { Kind: ExtendedActivationKind.File, Data: IFileActivatedEventArgs { Files: [var file, ..] } }
            ? file.Path
            : Environment.GetCommandLineArgs().Skip(1).FirstOrDefault(File.Exists);
}
