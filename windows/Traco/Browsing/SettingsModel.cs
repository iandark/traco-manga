using System.Text.Json;
using System.Text.Json.Nodes;
using Traco.Server;

namespace Traco.Browsing;

/// <summary>
/// The settings of the server. Changes are sent one at a time, in order, and of those of the same setting only the last one that
/// waits. A load meanwhile could answer with the values from before them, so it waits until everything was sent.
/// </summary>
public sealed class SettingsModel(Func<Api?> server) : Loader
{
    /// <summary>Between automatic updates, in hours. The server takes none shorter than the second.</summary>
    public static readonly double[] Intervals = [0, 6, 12, 24, 48, 168];

    private readonly List<(string Name, JsonNode Value)> unsent = [];
    private bool isSending;
    private Task sending = Task.CompletedTask;
    /// <summary>What is shown may not be what the server has, until it loads again.</summary>
    private bool isOutdated;

    public ServerSettings? Values { get; private set; }
    public string Version { get; private set; } = "";

    /// <summary>The place in the list of the nearest interval: the file of the server may have another one.</summary>
    public int Interval => Values is null ? 0 : Array.IndexOf(Intervals, Intervals.MinBy(hours => Math.Abs(hours - Values.GlobalUpdateInterval)));

    public event Action<ServerException>? SaveFailed;

    public async Task<Exception?> Load()
    {
        if (isSending)
        {
            isOutdated = true;
            return null;
        }
        if (server() is not { } api) return null;
        return await Load(api.Settings, found =>
        {
            (Values, Version) = found;
            isOutdated = false;
        });
    }

    /// <param name="name">As in ServerSettings, in camel case.</param>
    public async Task<Exception?> Change(string name, JsonNode value)
    {
        if (Values is null) return null;
        // The answer to a load made before would put the old value back.
        Drop();
        var values = JsonSerializer.SerializeToNode(Values, ServerFormat.Default.ServerSettings)!;
        values[name] = value.DeepClone();
        Values = values.Deserialize(ServerFormat.Default.ServerSettings);
        if (unsent.FindIndex(change => change.Name == name) is >= 0 and var index) unsent[index] = (name, value); else unsent.Add((name, value));
        if (isSending) return null;
        isSending = true;
        await (sending = Send());
        isSending = false;
        return isOutdated ? await Load() : null;
    }

    /// <summary>Waits until everything was sent, before the server ends.</summary>
    public Task Flush(TimeSpan limit) => Task.WhenAny(sending, Task.Delay(limit));

    private async Task Send()
    {
        while (unsent.Count > 0)
        {
            var (next, wanted) = unsent[0];
            unsent.RemoveAt(0);
            try { await (server() ?? throw new ServerException(ServerError.NotAnswering)).SetSetting(next, wanted); }
            catch (ServerException e)
            {
                isOutdated = true;
                SaveFailed?.Invoke(e);
            }
        }
    }
}
