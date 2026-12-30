using Traco.Server;

namespace Traco.Browsing;

/// <summary>The sources of the languages that are shown.</summary>
public sealed class SourcesModel : Loader
{
    private readonly Func<Api?> api;
    private Source[] sources = [];

    public SourcesModel(Func<Api?> api, SourceFilter filter)
    {
        (this.api, Filter) = (api, filter);
        filter.Changed += Notify;
    }

    public SourceFilter Filter { get; }
    public Source[] Shown => [.. sources.Where(source => Filter.Has(source.Lang, source.IsNsfw))];
    public IEnumerable<string> Languages => sources.Select(source => source.Lang);

    public async Task<Exception?> Load() => api() is { } server ? await Load(server.Sources, found => sources = found) : null;
}
