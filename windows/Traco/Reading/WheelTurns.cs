namespace Traco.Reading;

/// <summary>
/// When the wheel turns the page: at each step of a mouse, not too fast, and once for each gesture of a touchpad, which
/// sends many small steps and goes on by itself. A gesture that scrolled the page does not turn it by accident at the edge.
/// </summary>
public sealed class WheelTurns
{
    /// <summary>One step of the wheel of a mouse.</summary>
    private const int Notch = 120;
    private const int GestureDistance = 60;
    private static readonly TimeSpan Pause = TimeSpan.FromMilliseconds(150);
    private static readonly TimeSpan ShortestTurn = TimeSpan.FromMilliseconds(180);

    private TimeSpan lastEvent = TimeSpan.MinValue;
    private TimeSpan lastTurn = TimeSpan.MinValue;
    private int distance;
    private bool isSpent;

    /// <summary>The wheel moved, and the page has nothing to scroll in that direction.</summary>
    public bool Turns(int delta, TimeSpan now)
    {
        if (delta == 0) return false;
        Follow(now);
        if (delta % Notch == 0)
        {
            if (lastTurn != TimeSpan.MinValue && now - lastTurn < ShortestTurn) return false;
            lastTurn = now;
            return true;
        }
        distance += delta;
        if (isSpent || Math.Abs(distance) < GestureDistance) return false;
        return isSpent = true;
    }

    /// <summary>The wheel moved, and it scrolled the page.</summary>
    public void Scrolled(TimeSpan now)
    {
        Follow(now);
        isSpent = true;
    }

    private void Follow(TimeSpan now)
    {
        if (lastEvent == TimeSpan.MinValue || now - lastEvent > Pause) (distance, isSpent) = (0, false);
        lastEvent = now;
    }
}
