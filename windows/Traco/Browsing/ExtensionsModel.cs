using System.Collections.Immutable;
using System.Globalization;
using Traco.Server;

namespace Traco.Browsing;

public enum ExtensionGroup { Updates, Installed, Available }

/// <summary>The extensions, which bring the sources, and the repositories where they come from.</summary>
public sealed class ExtensionsModel : Loader
{
    private readonly Func<Api?> api;
    private readonly SourceFilter filter;
    private Extension[] extensions = [];
    private ImmutableHashSet<string> busy = [];

    public ExtensionsModel(Func<Api?> api, SourceFilter filter)
    {
        (this.api, this.filter) = (api, filter);
        filter.Changed += Notify;
    }

    public ExtensionStore[] Stores { get; private set; } = [];
    public string Search { get; private set; } = "";
    public IEnumerable<string> Languages => extensions.Select(extension => extension.Lang);
    public int UpdateCount => extensions.Count(extension => extension is { IsInstalled: true, HasUpdate: true });

    /// <summary>The installed ones are always there, also those of a language that is not shown.</summary>
    public ILookup<ExtensionGroup, Extension> Shown => extensions.Where(extension =>
            (extension.IsInstalled || filter.Has(extension.Lang, extension.IsNsfw)) && (Has(extension.Name) || Has(extension.PkgName)))
        .ToLookup(extension => !extension.IsInstalled ? ExtensionGroup.Available : extension.HasUpdate ? ExtensionGroup.Updates : ExtensionGroup.Installed);

    private bool Has(string text) =>
        CultureInfo.CurrentCulture.CompareInfo.IndexOf(text, Search.Trim(), CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0;

    /// <summary>Being installed, updated or removed.</summary>
    public bool IsBusy(Extension extension) => busy.Contains(extension.PkgName);

    public void Find(string text)
    {
        if (text == Search) return;
        Search = text;
        Notify();
    }

    /// <param name="isRefreshing">Reads the repositories again.</param>
    public async Task<Exception?> Load(bool isRefreshing = false) => api() is { } server ? await Load(async () =>
    {
        var stores = await server.Stores();
        var found = await server.Extensions(isRefreshing);
        // The server only knows them after it reads the repositories for the first time.
        if (found.Length == 0 && stores.Length > 0 && !isRefreshing) found = await server.Extensions(isRefreshing: true);
        return (stores, found);
    }, found => (Stores, extensions) = found) : null;

    public async Task Change(Extension extension, ExtensionAction action)
    {
        if (api() is not { } server || IsBusy(extension)) return;
        busy = busy.Add(extension.PkgName);
        Notify();
        try
        {
            await server.Change(extension.PkgName, action);
            await Load();
        }
        finally
        {
            busy = busy.Remove(extension.PkgName);
            Notify();
        }
    }

    public Task AddStore(string address) => ChangeStores(server => server.AddStore(address));
    public Task RemoveStore(string address) => ChangeStores(server => server.RemoveStore(address));

    private async Task ChangeStores(Func<Api, Task> change)
    {
        if (api() is not { } server) return;
        await change(server);
        if (await Load(isRefreshing: true) is { } failure) throw failure;
    }
}
