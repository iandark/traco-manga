using Traco.Server;

namespace Traco.Browsing;

/// <summary>The trackers that the server knows.</summary>
public sealed class TrackersModel(Func<Api?> server) : Loader
{
    public Tracker[] Trackers { get; private set; } = [];

    public async Task<Exception?> Load() => server() is { } api ? await Load(api.Trackers, found => Trackers = found) : null;

    public Task LogIn(int tracker, string user, string password) => Change(api => api.LogIn(tracker, user, password));
    public Task LogIn(int tracker, string answer) => Change(api => api.LogIn(tracker, answer));
    public Task LogOut(int tracker) => Change(api => api.LogOut(tracker));

    private async Task Change(Func<Api, Task> change)
    {
        await change(server() ?? throw new ServerException(ServerError.NotAnswering));
        await Load();
    }
}
