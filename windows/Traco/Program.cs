using System.Globalization;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Windows.ApplicationModel.Activation;
using Windows.Win32;
using Windows.Win32.Foundation;

namespace Traco;

/// <summary>One window: opening a file when the app is already running shows it there.</summary>
internal static class Program
{
    /// <summary>Where the preferences are. TRACO_DATA gives another folder, so that tests do not touch those of who uses the app.</summary>
    public static string DataFolder { get; } = Environment.GetEnvironmentVariable("TRACO_DATA")
        // The one of the package is where it seems to be also for Java, and leaves with the app.
        ?? (IsPackaged ? Windows.Storage.ApplicationData.Current.LocalFolder.Path
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Traco"));

    /// <summary>Whether it was installed, and not only copied.</summary>
    private static unsafe bool IsPackaged
    {
        get
        {
            uint length = 0;
            return PInvoke.GetCurrentPackageFullName(&length, null) != WIN32_ERROR.APPMODEL_ERROR_NO_PACKAGE;
        }
    }

    private static readonly TimeSpan RedirectionLimit = TimeSpan.FromSeconds(2);

    [STAThread]
    private static void Main()
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        // The app has three languages. In the others, the texts are in English: so are the names that .NET gives.
        if (CultureInfo.CurrentUICulture.TwoLetterISOLanguageName is not ("en" or "pt" or "es"))
            CultureInfo.CurrentUICulture = CultureInfo.DefaultThreadCurrentUICulture = new("en-US");
        if (FindOwnInstance() is not { } instance) return;
        App? app = null;
        instance.Activated += (_, activation) => app?.ActivateFromOutside(PathIn(activation));
        Application.Start(_ =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            app = new App(PathIn(instance.GetActivatedEventArgs()));
        });
    }

    /// <summary>This one, if no other is running; otherwise, that one opens what was asked.</summary>
    private static AppInstance? FindOwnInstance()
    {
        for (var attempt = 0; attempt < 3; attempt++)
        {
            var instance = AppInstance.FindOrRegisterForKey(DataFolder.ToLowerInvariant());
            if (instance.IsCurrent) return instance;
            // Only who the person is using may let another program come to the front.
            PInvoke.AllowSetForegroundWindow(instance.ProcessId);
            // Not in this thread, which would wait for itself. One that is ending never answers.
            var redirection = Task.Run(async () => await instance.RedirectActivationToAsync(AppInstance.GetCurrent().GetActivatedEventArgs()));
            if (redirection.Wait(RedirectionLimit)) return null;
        }
        return null;
    }

    /// <summary>The file or folder chosen in the File Explorer, or given in the command line.</summary>
    private static string? PathIn(AppActivationArguments? activation) => activation?.Data switch
    {
        IFileActivatedEventArgs { Files: [var file, ..] } => file.Path,
        ILaunchActivatedEventArgs launch => Arguments(launch.Arguments).LastOrDefault(argument => File.Exists(argument) || Directory.Exists(argument)),
        _ => null,
    };

    private static unsafe string[] Arguments(string commandLine)
    {
        // Windows takes an empty one for the path of this program.
        if (string.IsNullOrWhiteSpace(commandLine)) return [];
        int count;
        PWSTR* found;
        fixed (char* text = commandLine) found = PInvoke.CommandLineToArgv(text, &count);
        if (found == null) return [];
        try
        {
            var arguments = new string[count];
            for (var index = 0; index < count; index++) arguments[index] = found[index].ToString();
            // The program comes first in some ways of starting it.
            return [.. arguments.Where(argument => !argument.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))];
        }
        finally { Marshal.FreeHGlobal((nint)found); }
    }
}
