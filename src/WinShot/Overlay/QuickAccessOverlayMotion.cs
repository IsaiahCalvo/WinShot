using SD = System.Drawing;

namespace WinShot.Overlay;

internal static class QuickAccessOverlayMotion
{
    public const int FrameIntervalMs = WinShot.Core.Motion.FrameIntervalMs;
    public const int ExitDurationMs = WinShot.Core.Motion.ExitDurationMs;
    public const int RestackDurationMs = WinShot.Core.Motion.RestackDurationMs;
    public const int EnterDurationMs = 100;

    public static SD.Point ExitTarget(SD.Rectangle workingArea, SD.Rectangle windowBounds, string? position)
    {
        string normalized = QuickAccessOverlayLayout.NormalizePosition(position);
        bool exitRight = normalized is "right" or "bottom-right";
        bool exitLeft = normalized is "left" or "bottom-left";
        if (!exitRight && !exitLeft)
        {
            int windowCenter = windowBounds.Left + windowBounds.Width / 2;
            int areaCenter = workingArea.Left + workingArea.Width / 2;
            exitRight = windowCenter >= areaCenter;
        }

        int overshoot = Math.Max(16, windowBounds.Width / 6);
        int x = exitRight
            ? workingArea.Right + overshoot
            : workingArea.Left - windowBounds.Width - overshoot;
        return new SD.Point(x, windowBounds.Top);
    }

    // Start inside the work area so the whole thumbnail accepts a press at
    // frame zero. One gutter of travel also keeps adjacent cards uncovered.
    public static SD.Point EnterOrigin(
        SD.Rectangle workingArea, SD.Rectangle windowBounds, string? position, int stackGutter)
    {
        int travel = Math.Max(0, stackGutter);
        var start = windowBounds.Location;
        switch (QuickAccessOverlayLayout.NormalizePosition(position))
        {
            case "left": start.X = Math.Max(workingArea.Left, start.X - travel); break;
            case "right": start.X = Math.Min(workingArea.Right - windowBounds.Width, start.X + travel); break;
            case "top": start.Y = Math.Max(workingArea.Top, start.Y - travel); break;
            default: start.Y = Math.Min(workingArea.Bottom - windowBounds.Height, start.Y + travel); break;
        }
        return start;
    }

    public static double EaseOutBack(double progress) => WinShot.Core.Motion.EaseOutBack(progress);

    public static double EaseInOutSine(double progress) => WinShot.Core.Motion.EaseInOutSine(progress);

    public static double EaseOutCubic(double progress) => WinShot.Core.Motion.EaseOutCubic(progress);

    public static SD.Point Interpolate(SD.Point start, SD.Point end, double progress)
    {
        double value = Math.Clamp(progress, 0d, 1d);
        return new SD.Point(
            (int)Math.Round(start.X + (end.X - start.X) * value),
            (int)Math.Round(start.Y + (end.Y - start.Y) * value));
    }

    /// <summary>
    /// <see cref="Interpolate"/> without the clamp. An entrance eased with
    /// <see cref="EaseOutBack"/> goes past 1 on purpose — clamping would flatten exactly
    /// the overshoot that makes the card read as landing instead of sliding to a halt.
    /// </summary>
    public static SD.Point InterpolateUnclamped(SD.Point start, SD.Point end, double progress)
        => new(
            (int)Math.Round(start.X + (end.X - start.X) * progress),
            (int)Math.Round(start.Y + (end.Y - start.Y) * progress));

    public static double ExitOpacity(double progress)
        => 1d - Math.Clamp(progress, 0d, 1d);
}
