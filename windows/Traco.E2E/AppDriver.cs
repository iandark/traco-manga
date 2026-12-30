using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Windows.Automation;
using System.Windows.Forms;
using System.Xml.Linq;

namespace Traco.E2E;

/// <summary>Operates the app through UI Automation, as a screen reader does: what it cannot find, neither can who uses one.</summary>
internal sealed partial class AppDriver : IDisposable
{
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(12);
    private static readonly Dictionary<string, string> Texts = ReadTexts();

    private readonly string data;
    private readonly Process process;
    private readonly AutomationElement window;

    public AppDriver(string data, string? file = null)
    {
        this.data = data;
        var start = new ProcessStartInfo(Sample.Program) { Environment = { ["TRACO_DATA"] = data } };
        if (file is not null) start.ArgumentList.Add(file);
        process = Process.Start(start)!;
        Until("the window", () =>
        {
            process.Refresh();
            return process.HasExited ? throw new InvalidOperationException($"It ended: {process.ExitCode}") : process.MainWindowHandle != 0;
        });
        window = AutomationElement.FromHandle(process.MainWindowHandle);
    }

    /// <summary>A text of the app, in the language that it shows.</summary>
    public static string Text(string key, params object[] values) => string.Format(CultureInfo.CurrentCulture, Texts[key], values);

    private static Dictionary<string, string> ReadTexts()
    {
        var language = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName switch { "pt" => "pt-BR", "es" => "es-ES", _ => "en-US" };
        var file = Path.Combine(AppContext.BaseDirectory, "../../../../../Traco/Strings", language, "Resources.resw");
        return XDocument.Load(file).Descendants("data").ToDictionary(text => text.Attribute("name")!.Value, text => text.Element("value")!.Value);
    }

    // What is on the screen

    public static void Until(string what, Func<bool> isSo, TimeSpan? limit = null)
    {
        var watch = Stopwatch.StartNew();
        while (!isSo())
        {
            if (watch.Elapsed > (limit ?? Limit)) throw new TimeoutException($"Not in time: {what}");
            Thread.Sleep(50);
        }
    }

    private IEnumerable<AutomationElement> All(ControlType type) => process.HasExited
        ? throw new InvalidOperationException($"The app ended: {process.ExitCode} {WhyItEnded}")
        : window.FindAll(TreeScope.Descendants, new AndCondition(new PropertyCondition(AutomationElement.ControlTypeProperty, type),
            new PropertyCondition(AutomationElement.IsOffscreenProperty, false))).Cast<AutomationElement>();

    /// <param name="name">Or its beginning, with a star after it.</param>
    private static bool IsNamed(AutomationElement element, string name)
    {
        try { return name.EndsWith('*') ? element.Current.Name.StartsWith(name[..^1], StringComparison.Ordinal) : element.Current.Name == name; }
        catch (ElementNotAvailableException) { return false; }
    }

    public bool Has(ControlType type, string name) => All(type).Any(element => IsNamed(element, name));

    public AutomationElement Find(ControlType type, string name, bool isLast = false)
    {
        AutomationElement? found = null;
        Until($"{type.ProgrammaticName} “{name}”", () =>
        {
            var all = All(type).Where(element => IsNamed(element, name) && element.Current.IsEnabled);
            return (found = isLast ? all.LastOrDefault() : all.FirstOrDefault()) is not null;
        });
        return found!;
    }

    public void Sees(string text) => Until($"text “{text}”", () => Has(ControlType.Text, text));

    /// <summary>The page, as a screen reader says it.</summary>
    public void SeesPage(int number, int? count = null)
    {
        var name = Text("OneDescription", number, count?.ToString(CultureInfo.InvariantCulture) ?? "*");
        Until(name, () => Has(ControlType.Pane, name));
    }

    public System.Windows.Rect Place => window.Current.BoundingRectangle;

    public void SeesNo(ControlType type, string name) => Until($"no “{name}”", () => !Has(type, name));

    // What a person does

    public void Press(string name, bool isLast = false) => Pattern<InvokePattern>(Find(ControlType.Button, name, isLast)).Invoke();
    public void Open(string item) => Pattern<InvokePattern>(Find(ControlType.ListItem, item)).Invoke();
    public void Choose(string name) => Pattern<SelectionItemPattern>(Find(ControlType.RadioButton, name)).Select();
    public void Section(string key) => Choose(Text(key));
    public void Write(string box, string text) => Pattern<ValuePattern>(Find(ControlType.Edit, box)).SetValue(text);

    /// <summary>A row of the settings, which may be out of the screen. The ones of the server are disabled until it answers.</summary>
    public AutomationElement Setting(string name, ControlType type)
    {
        AutomationElement? found = null;
        Until($"setting “{name}”", () => (found = window.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, type))
            .Cast<AutomationElement>().FirstOrDefault(element => IsNamed(element, name) && element.Current.IsEnabled)) is not null);
        if (found!.TryGetCurrentPattern(ScrollItemPattern.Pattern, out var scroll)) ((ScrollItemPattern)scroll).ScrollIntoView();
        return found;
    }

    public static T Pattern<T>(AutomationElement element) where T : BasePattern =>
        (T)element.GetCurrentPattern((AutomationPattern)typeof(T).GetField("Pattern")!.GetValue(null)!);

    /// <param name="keys">As SendKeys takes them.</param>
    public void Type(string keys) => Type(process.MainWindowHandle, keys);

    private static void Type(nint target, string keys)
    {
        // They go to whatever is in front: never to another program.
        Until("the app in front", () =>
        {
            if (GetForegroundWindow() == target) return true;
            // Windows only lets the program that got the last key change it. This one means nothing.
            keybd_event(0xE8, 0, 0, 0);
            keybd_event(0xE8, 0, 2, 0);
            SetForegroundWindow(target);
            return false;
        });
        SendKeys.SendWait(keys);
    }

    /// <summary>In the dialog of Windows that asks for a file.</summary>
    public void ChooseFile(string path)
    {
        AutomationElement? dialog = null;
        Until("the dialog of files", () => (dialog = window.FindFirst(TreeScope.Children, new PropertyCondition(AutomationElement.ClassNameProperty, "#32770"))) is not null);
        var handle = dialog!.Current.NativeWindowHandle;
        // Its box takes the keys only some time after it shows up.
        Until("the box of the name", () => AutomationElement.FocusedElement is { Current: { ControlType: var type, ProcessId: var id } } && type == ControlType.Edit && id == process.Id);
        Type(handle, "^a");
        // Without what SendKeys takes for commands.
        Type(handle, string.Concat(path.Select(letter => "+^%~(){}[]".Contains(letter) ? $"{{{letter}}}" : letter.ToString())));
        Type(handle, "{ENTER}");
    }

    public string[] Children() => [.. Process.GetProcesses().Where(other => IsChild(other)).Select(other => other.ProcessName)];

    private bool IsChild(Process other)
    {
        try { return other.Id != process.Id && other.ProcessName is "java" or "TracoDecoder" && other.MainModule?.FileName.StartsWith(Path.GetDirectoryName(Sample.Program)!, StringComparison.OrdinalIgnoreCase) == true; }
        // It ended meanwhile, or is of the system.
        catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception) { return false; }
    }

    /// <summary>As with the button of the window. Everything that it started must end too.</summary>
    public void Close()
    {
        process.CloseMainWindow();
        Assert.IsTrue(process.WaitForExit(TimeSpan.FromSeconds(20)), "it did not close");
        Assert.AreEqual(0, process.ExitCode, WhyItEnded);
        Until("no process left", () => Children().Length == 0, TimeSpan.FromSeconds(3));
    }

    /// <summary>What the app wrote before it crashed.</summary>
    private string WhyItEnded => Path.Combine(data, "last-crash.txt") is var file && File.Exists(file) ? File.ReadAllText(file) : "";

    public void Photograph(string file)
    {
        if (process.HasExited) return;
        var place = window.Current.BoundingRectangle;
        using var image = new Bitmap((int)place.Width, (int)place.Height);
        using (var graphics = Graphics.FromImage(image)) graphics.CopyFromScreen((int)place.X, (int)place.Y, 0, 0, image.Size);
        image.Save(file);
    }

    public void Dispose()
    {
        if (!process.HasExited)
        {
            process.Kill(entireProcessTree: true);
            process.WaitForExit();
        }
        process.Dispose();
    }

    [LibraryImport("user32.dll")]
    private static partial void keybd_event(byte key, byte scan, uint flags, nuint extra);

    [LibraryImport("user32.dll")]
    private static partial nint GetForegroundWindow();

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(nint window);
}
