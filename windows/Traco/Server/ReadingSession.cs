namespace Traco.Server;

/// <summary>Where a chapter opens.</summary>
public enum ReadingStart
{
    /// <summary>Where the reading stopped, or the first page of a chapter already read.</summary>
    Resume,
    /// <summary>Going back from the next chapter.</summary>
    LastPage,
}

/// <summary>
/// What was sent of a chapter that is open: opening it writes nothing, what the reader does is saved. The rules, and their
/// reasons, are those of Session in linux/src/reader.rs.
/// </summary>
/// <param name="opened">The position that the server has, or was just sent.</param>
/// <param name="marks">The manual marks then.</param>
public sealed class ReadingSession(ReadingStart start, ReadingPosition opened, int pageCount, int marks)
{
    private readonly bool wasRead = opened.IsRead;
    private bool hasMoved;
    /// <summary>The position the server has, or was sent last.</summary>
    private ReadingPosition sent = opened;

    /// <summary>The page shown first.</summary>
    public int FirstPage { get; } = start == ReadingStart.LastPage ? pageCount - 1 : opened.IsRead ? 0 : Math.Clamp(opened.Page, 0, pageCount - 1);

    /// <summary>
    /// The marks that a position sent now depends on: a chapter finished without moving is decided by the position it opened
    /// at, which a mark saved since replaces.
    /// </summary>
    public int? Marks => hasMoved ? null : marks;

    /// <summary>The page is on the screen: returns the position to send, if any. Never one that the server has.</summary>
    public ReadingPosition? Shows(ReadingPosition position)
    {
        if (position.Page != FirstPage) hasMoved = true;
        var isFinished = position.IsRead && !wasRead && start != ReadingStart.LastPage;
        if (position == sent || !hasMoved && !isFinished) return null;
        return sent = position;
    }
}
