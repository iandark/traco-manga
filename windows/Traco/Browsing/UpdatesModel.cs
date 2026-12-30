using Traco.Server;

namespace Traco.Browsing;

/// <summary>The new chapters of the library, and the update that looks for them.</summary>
public sealed class UpdatesModel : Loader
{
    private const int Limit = 200;
    private static readonly TimeSpan CheckDelay = TimeSpan.FromMilliseconds(1500);

    private readonly Func<Api?> api;
    private readonly LibraryUpdate update;
    private bool isAsking, isFollowing;

    public UpdatesModel(Func<Api?> api)
    {
        this.api = api;
        update = new(() => (api() ?? throw new ServerException(ServerError.NotAnswering)).LibraryUpdate(), () => Task.Delay(CheckDelay));
    }

    /// <summary>The newest first.</summary>
    public ListedChapter[] Chapters { get; private set; } = [];
    public bool IsUpdating => isAsking || Jobs is not null;
    /// <summary>How the update goes, once it is known.</summary>
    public UpdateJobs? Jobs { get; private set; }

    /// <summary>An update of the library ended, or could not be followed.</summary>
    public event Action<UpdateResult>? Ended;

    public async Task<Exception?> Load() => api() is { } server ? await Load(() => server.Updates(Limit), found => Chapters = found) : null;

    public async Task Update()
    {
        if (IsUpdating || api() is not { } server) return;
        isAsking = true;
        Notify();
        try { update.WasAsked(await server.UpdateLibrary()); }
        finally
        {
            isAsking = false;
            Notify();
        }
        Follow();
    }

    /// <summary>One may be running already: the server also starts them by itself.</summary>
    public async void Follow()
    {
        // The one that is followed takes the new one over.
        if (isFollowing) return;
        isFollowing = true;
        var result = await update.Follow(jobs =>
        {
            Jobs = jobs;
            Notify();
        });
        (isFollowing, Jobs) = (false, null);
        Notify();
        if (result.End != UpdateEnd.None) Ended?.Invoke(result);
    }
}
