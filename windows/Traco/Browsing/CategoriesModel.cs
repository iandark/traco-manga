using Traco.Server;

namespace Traco.Browsing;

/// <summary>The categories of the library and, if there is one, those of a manga.</summary>
public sealed class CategoriesModel(Func<Api?> server, int? manga = null) : Loader
{
    private int[] saved = [];

    public Category[] Categories { get; private set; } = [];
    /// <summary>Those chosen for the manga, saved or not.</summary>
    public HashSet<int> Chosen { get; private set; } = [];

    private Api Server => server() ?? throw new ServerException(ServerError.NotAnswering);

    public Task<Exception?> Load() => Load(async () => (await Server.Categories(), manga is { } id ? await Server.CategoriesOf(id) : []), found =>
    {
        int[] current;
        // What was chosen and not saved yet stays.
        var (added, removed) = Changes;
        (Categories, current) = found;
        Chosen = [.. current.Except(removed).Union(added).Where(id => Categories.Any(category => category.Id == id))];
        saved = current;
    });

    private (int[] Added, int[] Removed) Changes => ([.. Chosen.Except(saved)], [.. saved.Except(Chosen)]);

    public Task Create(string name) => Change(api => api.CreateCategory(name));
    public Task Rename(Category category, string name) => Change(api => api.RenameCategory(category.Id, name));
    public Task Delete(Category category) => Change(api => api.DeleteCategory(category.Id));

    /// <param name="step">-1 or 1.</param>
    public Task Move(Category category, int step) => Change(api => api.MoveCategory(category.Id, Array.IndexOf(Categories, category) + 1 + step));

    /// <summary>Returns whether there was something to change.</summary>
    public async Task<bool> SaveChosen()
    {
        var (added, removed) = Changes;
        if (manga is not { } id || added.Length + removed.Length == 0) return false;
        await Server.ChangeCategories(id, added, removed);
        saved = [.. Chosen];
        return true;
    }

    private async Task Change(Func<Api, Task> change)
    {
        await change(Server);
        if (await Load() is ServerException failure) throw failure;
    }
}
