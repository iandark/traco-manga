using Traco.Server;

namespace Traco.Browsing;

/// <summary>What the sections show. It outlives the screens, which are built again when the colors change.</summary>
internal sealed class Sections(LibraryServer server, PreferencesFile file)
{
    public LibraryModel Library { get; } = new(() => server.Api);
    public UpdatesModel Updates { get; } = new(() => server.Api);
    public HistoryModel History { get; } = new(() => server.Api, server.Name, file);
    public DownloadsModel Downloads { get; } = new(() => server.Api);
    public SettingsModel Settings => field ??= new(() => server.Api);
    public TrackersModel Trackers => field ??= new(() => server.Api);
    public RestoreModel Restore => field ??= new(() => server.Api);
    public LibraryMarks Marks { get; } = new();
    public SourceFilter Filter => Sources.Filter;
    public SourcesModel Sources { get; } = new(() => server.Api, new(file));
    public ExtensionsModel Extensions => field ??= new(() => server.Api, Filter);

    public DetailsModel Manga(int id, string title) => new(id, title, () => server.State == ServerState.Ready ? server.Progress : null, Marks);
    public CategoriesModel Categories(int? manga = null) => new(() => server.Api, manga);
    public TrackingModel Tracking(int manga) => new(manga, () => server.Api);
    public SourceModel Source(Source source, string search) => new(() => server.Api, source, search);
    public SearchModel Search(string text, Source[] sources) => new(() => server.Api, text, sources, Filter.ShowsAdult);
}
