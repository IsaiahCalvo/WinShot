using WinShot.Overlay;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

public class QuickAccessOverlayMotionTests
{
    [Fact]
    public void QuickAccessArrivesInOneTenthOfASecond() =>
        Assert.Equal(100, QuickAccessOverlayMotion.EnterDurationMs);

    private const int Gutter = 12;

    [Theory]
    [InlineData("bottom-right", 0, Gutter)]
    [InlineData("bottom-left", 0, Gutter)]
    [InlineData("bottom", 0, Gutter)]
    [InlineData("top", 0, -Gutter)]
    [InlineData("left", -Gutter, 0)]
    [InlineData("right", Gutter, 0)]
    public void EveryAnchorStartsFullyGrabbableAndClearOfItsNeighbor(string position, int dx, int dy)
    {
        var area = new SD.Rectangle(-1920, -120, 1920, 1040);
        var size = new SD.Size(192, 120);
        for (int i = 0; i < 4; i++)
        {
            var slot = QuickAccessOverlayLayout.Place(area, size, position, i * (size.Height + Gutter), 96);
            var origin = QuickAccessOverlayMotion.EnterOrigin(area, new SD.Rectangle(slot, size), position, Gutter);
            Assert.Equal(new SD.Point(slot.X + dx, slot.Y + dy), origin);
            Assert.True(area.Contains(new SD.Rectangle(origin, size)));
        }
    }

    [Fact]
    public void TheEntranceOvershootsItsSlotAndThenSettlesExactlyOnIt()
    {
        var start = new SD.Point(1700, 1040);
        var end = new SD.Point(1700, 900);

        double peak = Enumerable.Range(1, 99)
            .Select(i => QuickAccessOverlayMotion.EaseOutBack(i / 100d))
            .Max();

        Assert.True(peak > 1d, "EaseOutBack must go past its target — that is the settle.");
        Assert.Equal(0d, QuickAccessOverlayMotion.EaseOutBack(0d), 6);
        Assert.Equal(1d, QuickAccessOverlayMotion.EaseOutBack(1d), 6);
        // Clamped interpolation would flatten the overshoot into a stop at the slot.
        Assert.True(QuickAccessOverlayMotion.InterpolateUnclamped(start, end, peak).Y < end.Y);
        Assert.Equal(end, QuickAccessOverlayMotion.InterpolateUnclamped(start, end, 1d));
        Assert.Equal(start, QuickAccessOverlayMotion.InterpolateUnclamped(start, end, 0d));
    }

    [Theory]
    [InlineData("bottom-right", true)]
    [InlineData("right", true)]
    [InlineData("bottom-left", false)]
    [InlineData("left", false)]
    public void ExitTargetMovesCompletelyPastTheNearestHorizontalEdge(string position, bool exitsRight)
    {
        var workingArea = new SD.Rectangle(-1920, -120, 1920, 1040);
        var bounds = new SD.Rectangle(-220, 780, 192, 120);

        SD.Point target = QuickAccessOverlayMotion.ExitTarget(workingArea, bounds, position);

        Assert.Equal(bounds.Top, target.Y);
        if (exitsRight)
            Assert.True(target.X > workingArea.Right);
        else
            Assert.True(target.X + bounds.Width < workingArea.Left);
    }

    [Fact]
    public void BottomRightExitStartsAndFinishesGentlyWhileFading()
    {
        var start = new SD.Point(1700, 900);
        var end = new SD.Point(1952, 900);
        double early = QuickAccessOverlayMotion.EaseInOutSine(0.25);
        double middle = QuickAccessOverlayMotion.EaseInOutSine(0.5);
        double late = QuickAccessOverlayMotion.EaseInOutSine(0.75);

        SD.Point earlyPoint = QuickAccessOverlayMotion.Interpolate(start, end, early);
        SD.Point latePoint = QuickAccessOverlayMotion.Interpolate(start, end, late);

        Assert.Equal(0.5, middle, 3);
        Assert.True(earlyPoint.X - start.X < latePoint.X - earlyPoint.X);
        Assert.InRange(Math.Abs((end.X - latePoint.X) - (earlyPoint.X - start.X)), 0, 1);
        Assert.Equal(0.75, QuickAccessOverlayMotion.ExitOpacity(0.25), 3);
        Assert.Equal(0.25, QuickAccessOverlayMotion.ExitOpacity(0.75), 3);
    }

    [Fact]
    public void RestackUsesAQuickEaseOutAndLandsExactlyOnTheOpenSlot()
    {
        var start = new SD.Point(1700, 636);
        var target = new SD.Point(1700, 768);

        SD.Point halfway = QuickAccessOverlayMotion.Interpolate(
            start,
            target,
            QuickAccessOverlayMotion.EaseOutCubic(0.5));
        SD.Point finished = QuickAccessOverlayMotion.Interpolate(
            start,
            target,
            QuickAccessOverlayMotion.EaseOutCubic(1));

        Assert.True(halfway.Y > start.Y + (target.Y - start.Y) / 2);
        Assert.Equal(target, finished);
        Assert.True(QuickAccessOverlayMotion.RestackDurationMs < QuickAccessOverlayMotion.ExitDurationMs);
        Assert.Equal(8, QuickAccessOverlayMotion.FrameIntervalMs);
    }

    [Fact]
    public void ArrivalStaysOnTheChosenMonitorAboveTheLaptop()
    {
        // The monitor above the laptop: its working area ENDS where the laptop's begins.
        var above = new SD.Rectangle(0, -1440, 2560, 1400);
        var size = new SD.Size(288, 180);

        SD.Point slot = QuickAccessOverlayLayout.Place(above, size, "bottom-right", 0, 144);
        SD.Point origin = QuickAccessOverlayMotion.EnterOrigin(
            above, new SD.Rectangle(slot, size), "bottom-right", QuickAccessOverlayLayout.StackGutter(144));

        Assert.True(above.Contains(new SD.Rectangle(origin, size)));
    }

    [Theory]
    [InlineData(-1, 0)]
    [InlineData(0, 0)]
    [InlineData(1, 1)]
    [InlineData(2, 1)]
    public void MotionProgressIsClamped(double input, double expected)
    {
        Assert.Equal(expected, QuickAccessOverlayMotion.EaseInOutSine(input), 3);
        Assert.Equal(expected, QuickAccessOverlayMotion.EaseOutCubic(input), 3);
        Assert.Equal(1 - expected, QuickAccessOverlayMotion.ExitOpacity(input), 3);
    }
}
