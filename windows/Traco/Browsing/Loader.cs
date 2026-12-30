using Traco.Server;

namespace Traco.Browsing;

/// <summary>Loads a list, and only the newest request counts. What was loaded stays while it loads again, and if that fails.</summary>
public abstract class Loader
{
    private int number;

    public bool IsLoaded { get; private set; }
    /// <summary>Why the first load failed.</summary>
    public Exception? Failure { get; private set; }

    /// <summary>The content, or whether it is loaded.</summary>
    public event Action? Changed;

    /// <summary>Returns why it failed, if it was the newest one.</summary>
    protected async Task<Exception?> Load<T>(Func<Task<T>> request, Action<T> use)
    {
        var mine = ++number;
        if (Failure is not null)
        {
            Failure = null;
            Notify();
        }
        try
        {
            // Large lists are read and sorted away from the window.
            var result = await Task.Run(request);
            if (mine != number) return null;
            use(result);
            IsLoaded = true;
            Notify();
            return null;
        }
        catch (ServerException e)
        {
            if (mine != number) return null;
            if (!IsLoaded) Failure = e;
            Notify();
            return e;
        }
    }

    /// <summary>What is being loaded no longer counts.</summary>
    protected void Drop() => number++;

    /// <summary>As if nothing had been loaded.</summary>
    protected void Reset()
    {
        number++;
        (IsLoaded, Failure) = (false, null);
        Notify();
    }

    protected void Notify() => Changed?.Invoke();
}
