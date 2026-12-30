using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace Traco.Server;

/// <summary>
/// The login in the page of a tracker. The page that the server registered in the trackers sends the browser back to this
/// computer, to a port open only meanwhile, and the server completes the login with the address that arrives.
/// </summary>
public sealed class TrackerLogin : IDisposable
{
    private static readonly TimeSpan UsualLimit = TimeSpan.FromMinutes(5), RequestLimit = TimeSpan.FromSeconds(10);
    private const int LongestRequest = 8192;

    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly CancellationTokenSource ending = new();
    private readonly TaskCompletionSource<string> answer = new(TaskCreationOptions.RunContinuationsAsynchronously);
    /// <summary>Of this login only: neither another program nor the page of an earlier one knows it.</summary>
    private readonly string path = $"/callback/{RandomNumberGenerator.GetHexString(32, lowercase: true)}";
    private readonly byte[] page;

    /// <param name="page">What the browser shows at the end, in HTML.</param>
    public TrackerLogin(string page)
    {
        this.page = Encoding.UTF8.GetBytes(page);
        listener.Start();
        // Browsers open connections that they do not use: none of them waits for another.
        _ = Task.Run(Accept);
    }

    /// <summary>Where the browser comes back to.</summary>
    public string Address => $"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}{path}";

    /// <summary>What to open in the browser. The address comes from the server.</summary>
    public Uri Page(string tracker)
    {
        var state = new JsonObject { ["redirectUrl"] = Address, ["clientName"] = "Traçô" }.ToJsonString();
        return Uri.TryCreate($"{tracker}&state={Uri.EscapeDataString(state)}", UriKind.Absolute, out var address) && address.Scheme is "https" or "http" ? address
            : throw new ServerException(ServerError.InvalidResponse, "authUrl");
    }

    public async Task<string> Wait(CancellationToken cancellation, TimeSpan? limit = null)
    {
        try { return await answer.Task.WaitAsync(limit ?? UsualLimit, cancellation); }
        catch (TimeoutException) { throw new ServerException(ServerError.LoginTimedOut); }
    }

    private async Task Accept()
    {
        try
        {
            while (true) _ = Answer(await listener.AcceptSocketAsync(ending.Token));
        }
        catch (Exception e) when (e is OperationCanceledException or SocketException or ObjectDisposedException) { }
    }

    private async Task Answer(Socket client)
    {
        using var time = CancellationTokenSource.CreateLinkedTokenSource(ending.Token);
        time.CancelAfter(RequestLimit);
        try
        {
            using (client)
            {
                var target = await Target(client, time.Token);
                // Browsers also ask for an icon.
                var isAnswer = target is not null && IsAnswer(target);
                var body = isAnswer ? page : [];
                var head = $"HTTP/1.1 {(isAnswer ? "200 OK" : "404 Not Found")}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {body.Length}\r\nConnection: close\r\n\r\n";
                await client.SendAsync((byte[])[.. Encoding.ASCII.GetBytes(head), .. body], time.Token);
                client.Shutdown(SocketShutdown.Both);
                if (isAnswer) answer.TrySetResult(Address[..^path.Length] + target);
            }
        }
        // It was not the answer, or it did not arrive whole: the browser may be sent here again.
        catch (Exception e) when (e is OperationCanceledException or SocketException or ObjectDisposedException) { }
    }

    /// <summary>What the first line asks for. The rest does not matter.</summary>
    private static async Task<string?> Target(Socket client, CancellationToken cancellation)
    {
        var buffer = new byte[LongestRequest];
        for (var size = 0; size < buffer.Length;)
        {
            var count = await client.ReceiveAsync(buffer.AsMemory(size), cancellation);
            if (count == 0) return null;
            size += count;
            if (buffer.AsSpan(0, size).IndexOf((byte)'\n') is >= 0 and var end)
                return Encoding.ASCII.GetString(buffer, 0, end).Split(' ', StringSplitOptions.RemoveEmptyEntries).ElementAtOrDefault(1);
        }
        return null;
    }

    private bool IsAnswer(string target) => target.StartsWith(path, StringComparison.Ordinal) && (target.Length == path.Length || target[path.Length] is '?' or '/' or '#');

    public void Dispose()
    {
        ending.Cancel();
        listener.Dispose();
        ending.Dispose();
    }
}
