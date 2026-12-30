using Microsoft.UI.Xaml;

namespace Traco;

public sealed partial class App : Application
{
    private readonly string? path;
    private MainWindow? window;

    /// <param name="path">What to open.</param>
    public App(string? path)
    {
        this.path = path;
        // Before the rest, which may fail too.
        UnhandledException += (_, e) => Record(e.Exception, e.Message);
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        window = new(new(Path.Combine(Program.DataFolder, "preferences.json")));
        window.Start(path);
    }

    /// <summary>The app ends after this: Windows only keeps where in its own code it happened.</summary>
    private static void Record(Exception error, string message)
    {
        try
        {
            Directory.CreateDirectory(Program.DataFolder);
            File.WriteAllText(Path.Combine(Program.DataFolder, "last-crash.txt"), $"{DateTime.Now:O} {message}\n{error}\n");
        }
        // Nothing else can be done about it here.
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    /// <summary>The app was opened again. It comes from any thread.</summary>
    public void ActivateFromOutside(string? path) => window?.DispatcherQueue.TryEnqueue(() => window.ComeToFront(path));
}
