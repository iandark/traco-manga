using System.ComponentModel;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.JobObjects;
using Windows.Win32.System.Threading;

namespace Traco.Server;

/// <summary>
/// Suwayomi-Server running in the Java that comes with the app: only for this computer, in a port and with a password that
/// change each time. It is in a job that ends it with the app, however the app ends.
/// </summary>
internal sealed class ServerProcess : IDisposable
{
    private const string User = "traco";
    private const string ArgumentsName = "arguments";
    /// <summary>Time for the server to close its database before it is ended.</summary>
    private static readonly TimeSpan Patience = TimeSpan.FromSeconds(10);
    /// <summary>The console of this process is one for all of it.</summary>
    private static readonly Lock ConsoleUse = new();
    private static readonly ManualResetEventSlim OrderPassed = new();

    private readonly ServerFiles files;
    private readonly int port;
    private readonly SafeFileHandle job;
    private readonly SafeFileHandle process;
    private readonly uint id;
    private readonly TaskCompletionSource<int> ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly RegisteredWaitHandle wait;

    /// <param name="java">java.exe.</param>
    public ServerProcess(ServerFiles files, string java)
    {
        this.files = files;
        port = FreePort();
        var password = RandomNumberGenerator.GetHexString(64, lowercase: true);
        Api = new($"http://127.0.0.1:{port}", User, password);
        Directory.CreateDirectory(files.Data);
        // In a file, because any program of the user sees the command line.
        File.WriteAllText(ArgumentsFile, Arguments(password), Encoding.ASCII);
        job = CreateJob();
        try { (process, id) = Start(java); }
        catch
        {
            job.Dispose();
            File.Delete(ArgumentsFile);
            throw;
        }
        var handle = new ManualResetEvent(false) { SafeWaitHandle = new(process.DangerousGetHandle(), ownsHandle: false) };
        wait = ThreadPool.RegisterWaitForSingleObject(handle, (_, _) => ended.TrySetResult(ExitCode()), null, Timeout.Infinite, executeOnlyOnce: true);
    }

    public Api Api { get; }
    /// <summary>The code with which it ended.</summary>
    public Task<int> Ended => ended.Task;
    private string ArgumentsFile => Path.Combine(files.Folder, ArgumentsName);

    /// <summary>
    /// The options of linux/src/server.rs, and the password. The folder of the data is written from the one where the server starts:
    /// Java reads this file in the old encoding of Windows, which does not have the letters of every name.
    /// </summary>
    private string Arguments(string password)
    {
        (string, object)[] settings =
        [
            ("ip", "127.0.0.1"), ("port", port), ("rootDir", "./" + Path.GetFileName(files.Data)), ("webUIEnabled", "false"),
            ("initialOpenInBrowserEnabled", "false"), ("systemTrayEnabled", "false"), ("kcefEnabled", "false"),
            ("authMode", "BASIC_AUTH"), ("authUsername", User), ("authPassword", password),
        ];
        return string.Join('\n',
        [
            .. settings.Select(setting => $"-Dsuwayomi.tachidesk.config.server.{setting.Item1}={setting.Item2}"),
            // Less memory: it only serves this app.
            "-XX:+UseSerialGC", "-Xmx384m", "-XX:TieredStopAtLevel=1", "-XX:ReservedCodeCacheSize=64m", "-Xss512k",
            "-jar", Path.GetFileName(files.Jar),
        ]);
    }

    /// <summary>A port that was free just now.</summary>
    private static int FreePort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        return ((IPEndPoint)listener.LocalEndpoint).Port;
    }

    /// <summary>Waits until it answers. If it does not, it is ended.</summary>
    /// <exception cref="StartupRaceException">It has to be started again.</exception>
    public async Task Ready(TimeSpan limit, CancellationToken cancellation)
    {
        try
        {
            var end = Environment.TickCount64 + (long)limit.TotalMilliseconds;
            // Without a try at the port, because Windows takes two seconds to refuse one.
            while (!IsListening() || !await Api.Ping(cancellation))
            {
                cancellation.ThrowIfCancellationRequested();
                if (Ended.IsCompleted) throw new ServerException(ServerError.Stopped, await Ended);
                if (HasStartupRace()) throw new StartupRaceException();
                if (Environment.TickCount64 > end) throw new ServerException(ServerError.NotAnswering);
                await Task.Delay(100, cancellation);
            }
        }
        catch
        {
            await Stop();
            throw;
        }
        finally { File.Delete(ArgumentsFile); }
    }

    private bool IsListening() => IPGlobalProperties.GetIPGlobalProperties().GetActiveTcpListeners().Any(point => point.Port == port);

    /// <summary>
    /// Suwayomi v2.4.2373 may use its settings, in one thread, before the other one has read them. It then goes on without
    /// ever answering.
    /// </summary>
    private bool HasStartupRace()
    {
        using var log = new StreamReader(new FileStream(files.Log, FileMode.Open, FileAccess.Read, FileShare.ReadWrite));
        return log.ReadToEnd().Contains("Could not initialize class suwayomi.", StringComparison.Ordinal);
    }

    /// <summary>Asks it to end, and ends it if it takes too long.</summary>
    public async Task Stop()
    {
        if (!Ended.IsCompleted) RequestStop();
        await Task.WhenAny(Ended, Task.Delay(Patience));
        PInvoke.TerminateJobObject((HANDLE)job.DangerousGetHandle(), 1);
        await Ended;
    }

    /// <summary>
    /// As Ctrl+C in its console, which is the way that Java has in Windows to be asked: it only reaches who is in the same
    /// console, so this process goes there for a moment.
    /// </summary>
    private unsafe void RequestStop()
    {
        lock (ConsoleUse)
        {
            PInvoke.FreeConsole();
            if (!PInvoke.AttachConsole(id)) return;
            // The order arrives here too, in another thread, and would end the app: leaving the console takes the handler away,
            // so only after that.
            OrderPassed.Reset();
            if (PInvoke.SetConsoleCtrlHandler(&IgnoreControl, true) && PInvoke.GenerateConsoleCtrlEvent(PInvoke.CTRL_C_EVENT, 0)) OrderPassed.Wait(Patience);
            PInvoke.FreeConsole();
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static BOOL IgnoreControl(uint type)
    {
        OrderPassed.Set();
        return true;
    }

    public void Dispose()
    {
        // The last handle of the job ends the process, if it is still there.
        job.Dispose();
        wait.Unregister(null);
        process.Dispose();
    }

    private unsafe int ExitCode()
    {
        uint code = 0;
        PInvoke.GetExitCodeProcess((HANDLE)process.DangerousGetHandle(), &code);
        return (int)code;
    }

    private static unsafe SafeFileHandle CreateJob()
    {
        var job = new SafeFileHandle(PInvoke.CreateJobObject(null, default(PCWSTR)), ownsHandle: true);
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = default;
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!job.IsInvalid && PInvoke.SetInformationJobObject((HANDLE)job.DangerousGetHandle(), JOBOBJECTINFOCLASS.JobObjectExtendedLimitInformation,
            &limits, (uint)sizeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION))) return job;
        var error = new Win32Exception();
        job.Dispose();
        throw error;
    }

    private unsafe (SafeFileHandle, uint) Start(string java)
    {
        using var log = File.OpenHandle(files.Log, FileMode.Create, FileAccess.Write, FileShare.ReadWrite | FileShare.Inheritable);
        using var attributes = new ProcessAttributes(2);
        // Only this one reaches the server, whatever other handles the app has open.
        var output = (HANDLE)log.DangerousGetHandle();
        attributes.Add(PInvoke.PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &output, (nuint)sizeof(HANDLE));
        // In the job from its first instruction.
        var jobs = (HANDLE)job.DangerousGetHandle();
        attributes.Add(PInvoke.PROC_THREAD_ATTRIBUTE_JOB_LIST, &jobs, (nuint)sizeof(HANDLE));

        STARTUPINFOEXW startup = default;
        startup.StartupInfo.cb = (uint)sizeof(STARTUPINFOEXW);
        startup.StartupInfo.dwFlags = STARTUPINFOW_FLAGS.STARTF_USESTDHANDLES;
        startup.StartupInfo.hStdOutput = output;
        startup.StartupInfo.hStdError = output;
        startup.lpAttributeList = attributes.List;
        // Who starts this app may have told it to ignore Ctrl+C, which the server would inherit.
        PInvoke.SetConsoleCtrlHandler(null, false);
        PROCESS_INFORMATION information;
        // Windows writes in the command line.
        var command = $"\"{java}\" @{ArgumentsName}\0".ToCharArray();
        fixed (char* path = java, line = command, folder = files.Folder)
        {
            // With a console, which no one sees, to be able to receive Ctrl+C.
            if (!PInvoke.CreateProcess(path, line, null, null, true, PROCESS_CREATION_FLAGS.EXTENDED_STARTUPINFO_PRESENT | PROCESS_CREATION_FLAGS.CREATE_NO_WINDOW,
                null, folder, &startup.StartupInfo, &information))
            {
                throw new Win32Exception();
            }
        }
        new SafeFileHandle(information.hThread, ownsHandle: true).Dispose();
        return (new(information.hProcess, ownsHandle: true), information.dwProcessId);
    }
}

/// <summary>See ServerProcess.HasStartupRace.</summary>
internal sealed class StartupRaceException : Exception;
