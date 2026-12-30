using Traco.Server;

namespace Traco.Browsing;

/// <summary>A manga in the trackers where there is a login.</summary>
public sealed class TrackingModel(int manga, Func<Api?> server) : Loader
{
    /// <summary>With what each one has of it, if it is linked.</summary>
    public (Tracker Tracker, TrackRecord? Record)[] Links { get; private set; } = [];

    private Api Server => server() ?? throw new ServerException(ServerError.NotAnswering);

    public Task<Exception?> Load() => Load(async () =>
    {
        var (trackers, records) = (Server.Trackers(), Server.TrackRecords(manga));
        await Task.WhenAll(trackers, records);
        return (Trackers: trackers.Result, Records: records.Result);
    }, found => Links = [.. found.Trackers.Where(tracker => tracker.IsLoggedIn).Select(tracker => (tracker, found.Records.FirstOrDefault(record => record.TrackerId == tracker.Id)))]);

    public Task<FoundTrack[]> Search(Tracker tracker, string text) => Server.SearchTracker(tracker.Id, text);
    public Task Link(Tracker tracker, FoundTrack found) => Change(api => api.Link(manga, tracker.Id, found.RemoteId));
    public Task Unlink(TrackRecord record) => Change(api => api.Unlink(record.Id));
    public Task SetStatus(TrackRecord record, int status) => Change(api => api.ChangeRecord(record.Id, status: status));
    public Task SetScore(TrackRecord record, string score) => Change(api => api.ChangeRecord(record.Id, score: score));
    public Task SetChapter(TrackRecord record, double chapter) => Change(api => api.ChangeRecord(record.Id, lastChapter: chapter));

    /// <summary>The tracker may change more than what was asked, such as the status with the last chapter.</summary>
    private async Task Change(Func<Api, Task> change)
    {
        await change(Server);
        if (await Load() is ServerException failure) throw failure;
    }
}
