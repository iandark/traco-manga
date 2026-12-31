using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Traco.Server;

namespace Traco.Tests;

/// <summary>A Suwayomi stand-in, answering as the pinned one does: the one of linux/src/progress.rs.</summary>
internal sealed class FakeServer : IDisposable
{
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly Lock access = new();
    private readonly Dictionary<int, ReadingPosition> chapters = [];
    private readonly List<string> log = [];
    private (string Text, TaskCompletionSource Arrived, TaskCompletionSource Released)? held;

    public FakeServer()
    {
        listener.Start();
        Address = $"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}";
        Api = new(Address, "traco", "secret");
        // Out of the thread of the test, which may end before.
        _ = Task.Run(Accept);
    }

    public const int PageCount = 100;
    public string Address { get; }
    public Api Api { get; }
    /// <summary>Chapters whose changes the server refuses.</summary>
    public HashSet<int> Failing { get; } = [];
    /// <summary>When set, the whole response to anything, with its headers.</summary>
    public byte[]? Response { get; set; }
    /// <summary>When set, the body of the response to a query, from its text and its variables.</summary>
    public Func<string, JsonNode, string>? Answers { get; set; }
    /// <summary>What was received last, with its headers.</summary>
    public string Received { get; private set; } = "";
    /// <summary>One line per change, in order.</summary>
    public string[] Log { get { lock (access) return [.. log]; } }

    public static byte[] Ok(string body) => Http("200 OK", Encoding.UTF8.GetBytes(body), "Set-Cookie: greeted=1\r\n");
    public static byte[] Http(string status, byte[] body, string headers = "") =>
        [.. Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nContent-Length: {body.Length}\r\nConnection: close\r\n{headers}\r\n"), .. body];

    /// <summary>Holds the next change with this text before it is made, until it is released.</summary>
    public (Task Arrived, TaskCompletionSource Released) Hold(string text)
    {
        TaskCompletionSource arrived = new(TaskCreationOptions.RunContinuationsAsynchronously), released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (access) held = (text, arrived, released);
        return (arrived.Task, released);
    }

    public ReadingPosition Position(int chapter) { lock (access) return chapters.GetValueOrDefault(chapter, new(0, false)); }

    public void Dispose() => listener.Dispose();

    private async Task Accept()
    {
        try
        {
            while (true) _ = Answer(await listener.AcceptTcpClientAsync());
        }
        catch (Exception e) when (e is SocketException or ObjectDisposedException) { }
    }

    private async Task Answer(TcpClient client)
    {
        using (client)
        {
            var stream = client.GetStream();
            var received = new MemoryStream();
            var buffer = new byte[1 << 16];
            string text;
            int start;
            do
            {
                var count = await stream.ReadAsync(buffer);
                if (count == 0) return;
                received.Write(buffer, 0, count);
                text = Encoding.UTF8.GetString(received.ToArray());
                start = text.IndexOf("\r\n\r\n", StringComparison.Ordinal);
            }
            while (start < 0 || received.Length - start - 4 < Length(text[..start]));
            Received = text;
            await stream.WriteAsync(Response ?? Ok(await Reply(JsonNode.Parse(Question(text[(start + 4)..]))!)));
        }

        // One that comes with a file has it in its first part.
        static string Question(string body) => body.StartsWith("--", StringComparison.Ordinal) ? body.Split("\r\n\r\n", 3)[1].Split("\r\n")[0] : body;

        static int Length(string head) => head.Split("\r\n").FirstOrDefault(line => line.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase)) is { } line
            ? int.Parse(line.AsSpan(15)) : 0;
    }

    private async Task<string> Reply(JsonNode request)
    {
        if ((string)request["query"]! == "{ aboutServer { version } }" && Answers is not null) return """{"data":{"aboutServer":{"version":"v2"}}}""";
        if (Answers is { } answers) return answers((string)request["query"]!, request["variables"]!);
        return (await Change(request)).ToJsonString();
    }

    private async Task<JsonObject> Change(JsonNode request)
    {
        var query = (string)request["query"]!;
        var variables = request["variables"]!;
        if (held is { } hold && query.Contains(hold.Text))
        {
            held = null;
            hold.Arrived.SetResult();
            await hold.Released.Task;
        }
        lock (access)
        {
            int[] ids = variables["ids"] is JsonArray several ? [.. several.Select(id => (int)id!)] : [(int)variables["id"]!];
            if (query.Contains("fetchChapterPages"))
            {
                var position = chapters.GetValueOrDefault(ids[0], new(0, false));
                return Data("fetchChapterPages", new()
                {
                    ["pages"] = new JsonArray([.. Enumerable.Range(0, PageCount).Select(page => (JsonNode)$"/page/{page}")]),
                    ["chapter"] = new JsonObject { ["lastPageRead"] = position.Page, ["isRead"] = position.IsRead },
                });
            }
            var isRead = (bool)variables["read"]!;
            var page = (int?)variables["page"];
            var isRefused = ids.Any(Failing.Contains);
            log.Add((page is null ? $"read {string.Join(',', ids)} {isRead}" : $"progress {ids[0]}:{page}") + (isRefused ? " refused" : ""));
            if (isRefused) return new() { ["errors"] = new JsonArray(new JsonObject { ["message"] = "refused" }) };
            foreach (var id in ids) chapters[id] = new(Math.Clamp(page ?? 0, 0, PageCount), isRead);
            JsonNode[] saved = [.. ids.Select(id => new JsonObject { ["id"] = id, ["isRead"] = isRead, ["lastPageRead"] = chapters[id].Page, ["pageCount"] = PageCount })];
            return page is null ? Data("updateChapters", new() { ["chapters"] = new JsonArray(saved) }) : Data("updateChapter", new() { ["chapter"] = saved[0] });
        }

        static JsonObject Data(string name, JsonObject value) => new() { ["data"] = new JsonObject { [name] = value } };
    }
}
