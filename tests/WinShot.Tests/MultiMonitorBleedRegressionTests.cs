using System.Drawing;
using System.Drawing.Imaging;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Recording;
using Xunit;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("MotionRefcount")]
public class MultiMonitorBleedRegressionTests
{
    private static readonly Rectangle Laptop = new(0, 0, 1920, 1200);
    private static readonly Rectangle Left = new(-200, -1080, 1920, 1080);
    private static readonly Rectangle Right = new(1720, -1080, 1920, 1080);
    private static readonly Rectangle[] Screens = [Laptop, Left, Right];

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public void MaximizedAndBorderlessWindowsKeepAllFourEdges(bool laptop, bool maximized)
    {
        Rectangle screen = laptop ? Laptop : Left;
        Rectangle raw = laptop ? Rectangle.FromLTRB(-8, -8, 1928, 1208)
            : Rectangle.FromLTRB(-208, -1088, 1728, 8);
        Rectangle frame = WindowEnumerator.ClampFrameToMonitor(raw, screen, maximized, "Chrome_WidgetWin_1");
        Assert.Equal(screen, frame);
        CheckPanes(frame);
    }

    [Theory]
    [InlineData("Shell_TrayWnd")]
    [InlineData("Shell_SecondaryTrayWnd")]
    public void TaskbarStaysOnTheUpperLeftDisplay(string className)
    {
        Rectangle raw = Rectangle.FromLTRB(-200, -48, 1728, 8);
        Rectangle frame = WindowEnumerator.ClampFrameToMonitor(raw, Left, false, className);
        Assert.Equal(Rectangle.FromLTRB(-200, -48, 1720, 0), frame);
        CheckPanes(frame);
    }

    [Fact]
    public void DragEndingAtTheSeamLeavesTheRightDisplayUntouched() =>
        CheckPanes(Rectangle.FromLTRB(820, -900, Left.Right, -150), drag: true);

    [Fact]
    public void OnePixelDragsKeepTheirOnlyRowOrColumn()
    {
        CheckPanes(new Rectangle(Left.Right - 1, -900, 1, 250), drag: true);
        CheckPanes(new Rectangle(120, -1, 250, 1), drag: true);
    }

    [Fact]
    public void HoverMovingToLaptopClearsBothUpperScreensDuringGlide() =>
        CheckPanes(Laptop, glideFrom: Left);

    [Fact]
    public void SpanningWindowHasOneContinuousHighlightWithoutAnInternalBorder()
    {
        var raw = Rectangle.FromLTRB(1220, -900, 2220, -100);
        foreach (var screen in new[] { Left, Right })
            Assert.Equal(raw, WindowEnumerator.ClampFrameToMonitor(raw, screen, false, "App"));
        CheckPanes(raw);
    }

    [Fact]
    public void ThinOverhangRequiresBothCoverageAndDistanceUnlessMaximized()
    {
        var limit = new Rectangle(-16, 40, 320, 200);
        var tooSmall = new Rectangle(-16, 40, 319, 200);
        var tooFar = new Rectangle(-17, 40, 800, 200);
        Assert.Equal(Rectangle.Intersect(limit, Laptop),
            WindowEnumerator.ClampFrameToMonitor(limit, Laptop, false, "App"));
        Assert.Equal(tooSmall, WindowEnumerator.ClampFrameToMonitor(tooSmall, Laptop, false, "App"));
        Assert.Equal(tooFar, WindowEnumerator.ClampFrameToMonitor(tooFar, Laptop, false, "App"));
        Assert.Equal(Rectangle.Intersect(tooFar, Laptop),
            WindowEnumerator.ClampFrameToMonitor(tooFar, Laptop, true, "App"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AllInOneKeepsWindowEdgesInsideAndAdjacentPanesClear(bool spanning)
    {
        Rectangle frame = spanning ? Rectangle.FromLTRB(1220, -900, 2220, -100) : Left;
        Rectangle desktop = Screens.Aggregate(Rectangle.Union);
        using var selector = new FastAllInOneSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        void Set(string name, object value) => selector.GetType()
            .GetField(name, BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(selector, value);
        using var frozen = new Bitmap(desktop.Width, desktop.Height);
        using (var g = Graphics.FromImage(frozen)) g.Clear(Color.Gray);
        Set("_vs", desktop);
        Set("_monitorBounds", Left);
        Set("_frozen", frozen);
        Set("_currentScreen", new Point(desktop.Right, desktop.Bottom));
        Set("_hoverWindow", new WindowInfo(IntPtr.Zero, "", frame));
        foreach (var screen in Screens)
        {
            using var pane = new Bitmap(screen.Width, screen.Height);
            using (var g = Graphics.FromImage(pane)) selector.PaintSurface(g, screen);
            // All-in-One brightens the interior without Region's blue hover wash.
            CheckPixels(pane, screen, frame, drag: true);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AllInOneGlideClipsOnlySingleMonitorTargets(bool spanning)
    {
        using var selector = new FastAllInOneSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var type = selector.GetType();
        Rectangle desktop = Screens.Aggregate(Rectangle.Union);
        type.GetField("_vs", flags)!.SetValue(selector, desktop);
        type.GetField("_monitorBounds", flags)!.SetValue(selector, Left);
        // Left starts at the virtual desktop origin. Right is one monitor width away.
        var from = new Rectangle(Left.Width, 0, Right.Width, Right.Height);
        var target = new Rectangle(0, 0, Left.Width + (spanning ? 200 : 0), Left.Height);
        type.GetField("_pendingPx", flags)!.SetValue(selector, target);
        var tween = (RectangleTween)type.GetField("_pendingGlide", flags)!.GetValue(selector)!;
        tween.Retarget(from, target, animate: true);
        tween.Update(0.5f);
        var expected = Rectangle.FromLTRB(Left.Left + Left.Width / 2, Left.Top,
            spanning ? Left.Right + Left.Width / 2 + 100 : Left.Right, Left.Bottom);
        Assert.Equal(expected, Assert.IsType<Rectangle>(type.GetProperty("DisplayScreen", flags)!.GetValue(selector)));
    }

    private static void CheckPanes(Rectangle frame, bool drag = false, Rectangle? glideFrom = null)
    {
        var oldScale = RecordingMonitorDpi.ScaleSource;
        var oldKeys = FastRegionSelectorDialog.ModifiersProvider;
        try
        {
            RecordingMonitorDpi.ScaleSource = screen => screen == Laptop ? 1.5 : 1;
            FastRegionSelectorDialog.ModifiersProvider = () => WF.Keys.None;
            using var selector = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null)
                { MonitorsForRender = Screens };
            void Set(string name, object value) => selector.GetType()
                .GetField(name, BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(selector, value);

            Rectangle desktop = Screens.Aggregate(Rectangle.Union);
            using var frozen = new Bitmap(desktop.Width, desktop.Height);
            using (var g = Graphics.FromImage(frozen)) g.Clear(Color.Gray);
            Set("_vs", desktop);
            Set("_monitorBounds", Laptop);
            Set("_frozen", frozen);
            if (drag)
            {
                Set("_mode", FastRegionSelectorDialog.SelectorMode.Area);
                Set("_options", SelectorOptions.ForRegion(null) with { ShowCrosshair = false });
                Set("_magnifierOn", false);
                Set("_dragging", true);
                Set("_dragMoved", true);
                Set("_dragStartScreen", frame.Location);
                Set("_currentScreen", new Point(frame.Right, frame.Bottom));
            }
            else
            {
                Set("_mode", FastRegionSelectorDialog.SelectorMode.Window);
                Set("_currentScreen", frame.Location);
                Set("_hoverWindow", new WindowInfo(IntPtr.Zero, "", frame));
                Set("_hoverWash", 1d);
            }
            if (glideFrom is Rectangle from)
            {
                var tween = (RectangleTween)selector.GetType()
                    .GetField("_hoverTween", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(selector)!;
                tween.Retarget(from, frame, animate: true);
                tween.Update(0.5f);
                Assert.Equal(Rectangle.FromLTRB(-100, -540, 1820, 600), tween.Current);
                frame = Rectangle.FromLTRB(0, 0, 1820, 600);
            }
            foreach (var screen in Screens)
            {
                using var pane = new Bitmap(screen.Width, screen.Height);
                int dpi = screen == Laptop ? 144 : 96;
                pane.SetResolution(dpi, dpi);
                using (var g = Graphics.FromImage(pane)) selector.PaintSurface(g, screen);
                CheckPixels(pane, screen, frame, drag);
            }
        }
        finally
        {
            RecordingMonitorDpi.ScaleSource = oldScale;
            FastRegionSelectorDialog.ModifiersProvider = oldKeys;
        }
    }

    // Check every physical pixel, including the last column and row. Determine
    // edges against the original frame so a seam inside a span is never a border.
    private static void CheckPixels(Bitmap pane, Rectangle screen, Rectangle frame, bool drag)
    {
        int accent = ThemePalette.Accent.ToArgb();
        int[] row = new int[screen.Width];
        var bits = pane.LockBits(new Rectangle(Point.Empty, screen.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            for (int y = screen.Top; y < screen.Bottom; y++)
            {
                Marshal.Copy(bits.Scan0 + (y - screen.Top) * bits.Stride, row, 0, row.Length);
                for (int x = screen.Left; x < screen.Right; x++)
                {
                    int pixel = row[x - screen.Left];
                    bool inside = frame.Contains(x, y);
                    bool edge = inside && (x == frame.Left || x == frame.Right - 1 ||
                                          y == frame.Top || y == frame.Bottom - 1);
                    bool blue = (pixel & 255) > ((pixel >> 16) & 255);
                    if ((pixel == accent) != edge || blue != (edge || (inside && !drag)))
                        Assert.Fail($"Unexpected pixel {pixel:X8} at ({x}, {y}) on {screen}, frame {frame}, edge {edge}");
                }
            }
        }
        finally { pane.UnlockBits(bits); }
    }
}
