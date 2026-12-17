using System.Drawing;
using System.Drawing.Imaging;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Overlay;
using Xunit;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("SnapProbeWindows")]
public class CaptureBoundsPrecisionTests
{
    private static readonly Color Ink = Color.FromArgb(18, 23, 29);

    private const BindingFlags Instance = BindingFlags.NonPublic | BindingFlags.Instance;
    private static void Set(object target, string field, object value) =>
        target.GetType().GetField(field, Instance)!.SetValue(target, value);

    [Theory]
    [InlineData(PixelFormat.Format32bppRgb)]
    [InlineData(PixelFormat.Format32bppArgb)]
    public void LazyPaintAndDuplicateMonitorsReleaseEverySlice(PixelFormat format)
    {
        var desktop = new Rectangle(-64, 0, 128, 96);
        var left = new Rectangle(-64, 0, 64, 96);
        var right = new Rectangle(0, 0, 64, 96);
        using var selector = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        var type = selector.GetType();
        var cache = (Dictionary<Rectangle, Bitmap>)type.GetField("_dimmedCache", Instance)!.GetValue(selector)!;
        Set(selector, "_vs", desktop);
        var frame = new Bitmap(128, 96, format);
        Set(selector, "_frozen", frame);

        // Simulate Paint winning the key between preparing and publishing the batch.
        var batch = new Dictionary<Rectangle, Bitmap>();
        FastRegionSelectorDialog.PrepareSlices(frame, desktop, [left, left], batch);
        var loser = batch[left];
        var native = loser.Tag as SafeHandle;
        if (format == PixelFormat.Format32bppRgb) Assert.NotNull(native);
        var painted = (Bitmap)type.GetMethod("GetDimmedBackground", Instance)!.Invoke(selector, [left])!;
        Assert.Same(painted, FastRegionSelectorDialog.PublishSlice(cache, left, loser));
        Assert.Throws<ArgumentException>(() => loser.GetPixel(0, 0));
        if (native != null) Assert.True(native.IsClosed);

        FastRegionSelectorDialog.PrepareSlices(frame, desktop, [left, right, right], cache);
        Assert.Same(painted, cache[left]);
        var second = cache[right];
        var secondHandle = second.Tag as SafeHandle;
        Assert.Equal(painted.GetPixel(0, 0), second.GetPixel(0, 0));
        type.GetMethod("DisposeFrozen", Instance)!.Invoke(selector, null);
        Assert.Empty(cache);
        if (secondHandle != null) Assert.True(secondHandle.IsClosed);
        foreach (var image in new[] { frame, painted, second })
            Assert.Throws<ArgumentException>(() => image.GetPixel(0, 0));
    }

    [Fact]
    public void ClippedFramesAndReusedSelectorsHaveNoWindowHandle()
    {
        Func<Task<List<WindowInfo>>> windows = () => Task.FromResult(new List<WindowInfo>());
        using var area = new FastRegionSelectorDialog(windows, null);
        using var all = new FastAllInOneSelectorDialog(windows, null);
        foreach (var selector in new object[] { area, all })
        {
            IntPtr Selected() => selector == area ? area.SelectedWindow : all.SelectedWindow;
            var type = selector.GetType();
            var confirm = type.GetMethod("Confirm", Instance)!;
            var frame = new Rectangle(0, 0, 100, 80);
            Set(selector, "_vs", frame);
            confirm.Invoke(selector, [frame, new IntPtr(123)]);
            Assert.Equal(new IntPtr(123), Selected());
            type.GetMethod("ResetForUse", Instance)!.Invoke(selector, [windows, null]);
            Assert.Equal(IntPtr.Zero, Selected());
            Set(selector, "_vs", frame);
            confirm.Invoke(selector, [new Rectangle(-1, 0, 101, 80), new IntPtr(123)]);
            Assert.Equal(IntPtr.Zero, Selected());
        }
    }

    [Theory]
    [InlineData("snap", true)]
    [InlineData("child", false)]
    [InlineData("ctrl", true)]
    [InlineData("resize", false)]
    [InlineData("nudge", false)]
    [InlineData("drag", false)]
    [InlineData("combine", false)]
    [InlineData("display", false)]
    [InlineData("window", true)]
    public void OnlyConfirmedWindowSnapsCarryTheOriginalHandle(string gesture, bool window)
    {
        using var selector = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        var frame = new Rectangle(40, 50, 180, 120);
        var desktop = new Rectangle(-10, -20, 640, 480);
        var handle = new IntPtr(12345);
        Set(selector, "_vs", desktop);
        Set(selector, "_monitorBounds", desktop);
        Set(selector, "_paneHover", true);
        Set(selector, "_snapRects", new List<SnapRect> {
            new(handle, frame, gesture != "child"), new(new IntPtr(54321), frame, true),
            new(new IntPtr(456), new Rectangle(280, 50, 120, 100), true)
        });
        var at = new Point(90, 90);
        var keys = gesture switch
        {
            "ctrl" or "resize" or "nudge" => WF.Keys.Control,
            "combine" => WF.Keys.Shift,
            _ => WF.Keys.None
        };
        var left = new WF.MouseEventArgs(WF.MouseButtons.Left, 1, 0, 0, 0);
        var oldCursor = FastRegionSelectorDialog.CursorProvider;
        var oldKeys = FastRegionSelectorDialog.ModifiersProvider;
        try
        {
            FastRegionSelectorDialog.CursorProvider = () => at;
            FastRegionSelectorDialog.ModifiersProvider = () => keys;
            if (gesture is "window" or "display")
            {
                Set(selector, "_mode", FastRegionSelectorDialog.SelectorMode.Window);
                Set(selector, "_windows", new List<WindowInfo> { new(handle, "Target", frame) });
                Set(selector, "_displayKeyDown", gesture == "display");
            }
            if (gesture == "drag") at = frame.Location;
            selector.HandleMouseDown(left);
            if (gesture == "drag")
            {
                at = new Point(frame.Right, frame.Bottom);
                selector.HandleMouseMove();
            }
            selector.HandleMouseUp(left);
            if (gesture == "combine")
            {
                at = new Point(300, 90);
                selector.HandleMouseDown(left);
                selector.HandleMouseUp(left);
            }
            keys = WF.Keys.None;
            if (gesture == "resize")
            {
                at = frame.Location;
                selector.HandleMouseDown(left);
                at.Offset(20, 20);
                selector.HandleMouseMove();
                selector.HandleMouseUp(left);
            }
            if (gesture == "nudge") selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Right));
            if (selector.SelectedRegionPx is null)
            {
                Assert.Equal(IntPtr.Zero, selector.SelectedWindow);
                selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Enter));
            }
            var result = Assert.IsType<Rectangle>(selector.SelectedRegionPx);
            result.Offset(desktop.Location);
            if (gesture == "combine") Assert.Equal(new Rectangle(40, 50, 360, 120), result);
            else if (gesture is "resize" or "nudge") Assert.NotEqual(frame, result);
            else if (gesture != "display") Assert.Equal(frame, result);
            Assert.Equal(window ? handle : IntPtr.Zero, selector.SelectedWindow);
        }
        finally
        {
            FastRegionSelectorDialog.CursorProvider = oldCursor;
            FastRegionSelectorDialog.ModifiersProvider = oldKeys;
        }
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void AllInOneOnlyKeepsAWindowClick(bool drag, bool fullscreen)
    {
        using var selector = new FastAllInOneSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        var frame = new Rectangle(40, 50, 180, 120);
        var handle = new IntPtr(12345);
        Set(selector, "_vs", new Rectangle(0, 0, 640, 480));
        Set(selector, "_windows", new List<WindowInfo> { new(handle, "Target", frame) });
        selector.SetMode(1, AllInOneAction.Capture);
        var at = frame.Location;
        var previous = FastAllInOneSelectorDialog.CursorProvider;
        try
        {
            FastAllInOneSelectorDialog.CursorProvider = () => at;
            selector.HandleMouseMove();
            var left = new WF.MouseEventArgs(WF.MouseButtons.Left, 1, 0, 0, 0);
            if (fullscreen) selector.ConfirmFullscreen();
            else
            {
                selector.HandleMouseDown(left);
                if (drag)
                {
                    at = new Point(frame.Right, frame.Bottom);
                    selector.HandleMouseMove();
                }
                selector.HandleMouseUp(left);
            }
            Assert.Equal(fullscreen ? new Rectangle(0, 0, 640, 480) : frame, selector.SelectedRegionPx);
            Assert.Equal(drag || fullscreen ? IntPtr.Zero : handle, selector.SelectedWindow);
        }
        finally { FastAllInOneSelectorDialog.CursorProvider = previous; }
    }

    [Theory]
    [InlineData(0, 0, 96, 1, 1)]
    [InlineData(-73, -51, 144, 103, 79)]
    [InlineData(-1920, 0, 120, 41, 67)]
    [InlineData(0, -1080, 192, 91, 35)]
    public void ReverseDragAndFrozenCropUseExactPhysicalPixels(int left, int top, int dpi, int width, int height)
    {
        var desktop = new Rectangle(left, top, 141, 113);
        var expected = new Rectangle(13, 17, width, height);
        using var frozen = new Bitmap(desktop.Width, desktop.Height, PixelFormat.Format32bppRgb);
        frozen.SetResolution(dpi, dpi);
        using (var g = Graphics.FromImage(frozen))
        {
            g.Clear(Color.Magenta);
            using var brush = new SolidBrush(Ink);
            g.FillRectangle(brush, expected);
        }

        // Exercise the actual selector conversion and frozen crop, which uses
        // DrawImage instead of CaptureService.Crop's row-copy path.
        using var selector = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        const BindingFlags instance = BindingFlags.NonPublic | BindingFlags.Instance;
        var type = selector.GetType();
        type.GetField("_vs", instance)!.SetValue(selector, desktop);
        type.GetField("_frozen", instance)!.SetValue(selector, frozen);
        var start = new Point(left + expected.Right, top + expected.Bottom);
        var end = new Point(left + expected.Left, top + expected.Top);
        var screen = (Rectangle)type.GetMethod("Normalize", BindingFlags.NonPublic | BindingFlags.Static)!
            .Invoke(null, [start, end])!;
        var region = (Rectangle)type.GetMethod("VirtualFromScreen", instance)!.Invoke(selector, [screen])!;
        Assert.Equal(expected, region);
        using var selected = (Bitmap)type.GetMethod("CropFrozen", instance)!.Invoke(selector, [region])!;
        using var cropped = CaptureService.Crop(frozen, region);
        AssertPixels(selected, expected.Size, (_, _) => true);
        AssertPixels(cropped, expected.Size, (_, _) => true);
    }

    [Theory]
    [InlineData(PixelFormat.Format32bppArgb, true)]
    [InlineData(PixelFormat.Format32bppRgb, false)]
    public void UntitledCardUsesItsExactInsetRegionIncludingAnInteriorHole(PixelFormat format, bool trim)
    {
        using var dpi = new PhysicalPixels();
        using var card = new WF.Form
        {
            FormBorderStyle = WF.FormBorderStyle.None,
            StartPosition = WF.FormStartPosition.Manual,
            ShowInTaskbar = false,
            Bounds = new Rectangle(30, 20, 212, 151),
            BackColor = Ink,
            TopMost = true
        };
        card.Show();
        using var path = GdiPaths.RoundedRect(new Rectangle(7, 11, 192, 120), 16);
        using var shape = new Region(path);
        shape.Exclude(new Rectangle(31, 42, 5, 7));
        card.Region = shape.Clone(); // WinForms installs an actual SetWindowRgn mask.
        card.Refresh();
        WF.Application.DoEvents();
        var expected = new Rectangle(card.Left + 7, card.Top + 11, 192, 120);
        Assert.Equal(expected, WindowEnumerator.FrameBoundsOf(card.Handle));
        Assert.Contains(WindowEnumerator.GetTopLevelWindows(), w => w.Handle == card.Handle && w.Bounds == expected);
        Assert.Contains(WindowEnumerator.GetSnapRectangles(), r =>
            r.Handle == card.Handle && r.IsWindow && r.Bounds == expected);
        Assert.DoesNotContain(WindowEnumerator.GetSnapRectangles(), r =>
            r.Handle == card.Handle && !expected.Contains(r.Bounds));

        // The hidden desktop need not be composited. Build a deterministic
        // frozen image using the OS region as an independent pixel oracle.
        using var graphics = card.CreateGraphics();
        IntPtr oracle = shape.GetHrgn(graphics);
        try
        {
            bool Inside(int x, int y) => PtInRegion(oracle, x + 7, y + 11);
            Assert.False(Inside(191, 119));
            Assert.False(Inside(25, 32));
            using var input = DesktopCrop(expected.Size, format, Inside);
            using var result = CaptureService.MaskWindowCapture(input, card.Handle, expected, trim);
            AssertPixels(result, expected.Size, Inside);
        }
        finally { shape.ReleaseHrgn(oracle); }
    }

    [Fact]
    public void QuickAccessWindowRemovesWhiteSliverButFreeDragKeepsTheBackground()
    {
        using var dpi = new PhysicalPixels();
        using var preview = new Bitmap(320, 200);
        using var card = new FastQuickActionsWindow(preview, new SettingsService());
        _ = card.Handle;
        typeof(FastQuickActionsWindow).GetMethod("ApplyCardRegion", BindingFlags.NonPublic | BindingFlags.Instance)!
            .Invoke(card, null);
        var frame = WindowEnumerator.FrameBoundsOf(card.Handle)!.Value;
        using var graphics = card.CreateGraphics();
        IntPtr region = card.Region!.GetHrgn(graphics);
        try
        {
            bool Inside(int x, int y) =>
                PtInRegion(region, frame.Left - card.Left + x, frame.Top - card.Top + y);
            Assert.False(Inside(frame.Width - 1, frame.Height - 1));
            Assert.True(Inside(frame.Width / 2, frame.Height / 2));
            using var frozen = DesktopCrop(frame.Size, PixelFormat.Format32bppArgb, Inside);
            using var drag = CaptureService.MaskWindowCapture(frozen, IntPtr.Zero, frame, true);
            Assert.Equal(Color.White.ToArgb(), drag.GetPixel(frame.Width - 1, frame.Height - 1).ToArgb());
            using var window = CaptureService.MaskWindowCapture((Bitmap)drag.Clone(), card.Handle, frame, true);
            AssertPixels(window, frame.Size, Inside);
        }
        finally { card.Region.ReleaseHrgn(region); }
    }

    [Theory]
    [InlineData(4, 0, 0)]
    [InlineData(8, 0, 0)]
    [InlineData(12, 14, 0)]
    [InlineData(16, 3, 18)]
    public void DwmFrameExcludesResizeBorderAndRoundsOnlyOriginalCorners(int radius, int clipLeft, int clipTop)
    {
        var raw = new Rectangle(-987, -123, 215, 141);
        var dwm = Rectangle.FromLTRB(-980, -123, -779, 11);
        Assert.Equal(dwm, WindowEnumerator.VisibleBounds(raw, dwm, null));
        Assert.Equal(raw, WindowEnumerator.VisibleBounds(raw, null, null));
        Assert.Equal(raw, WindowEnumerator.VisibleBounds(raw, Rectangle.Inflate(raw, 1, 1), null));
        var size = new Size(dwm.Width - clipLeft, dwm.Height - clipTop);
        bool Inside(int x, int y)
        {
            double dx = Math.Max(0, radius - Math.Min(x + clipLeft + 0.5, size.Width - x - 0.5));
            double dy = Math.Max(0, radius - Math.Min(y + clipTop + 0.5, size.Height - y - 0.5));
            return dx * dx + dy * dy <= radius * radius;
        }
        using var crop = DesktopCrop(size, PixelFormat.Format32bppArgb, Inside);
        CaptureService.ClearOutsideCorners(crop, new Rectangle(-clipLeft, -clipTop, dwm.Width, dwm.Height), radius);
        AssertPixels(crop, size, Inside);
    }

    [Fact]
    public void NativeFrameMatchesExtendedBoundsAndHonorsCornerPreference()
    {
        using var dpi = new PhysicalPixels();
        using var form = new WF.Form
        {
            Text = "Capture bounds probe",
            ShowInTaskbar = false,
            StartPosition = WF.FormStartPosition.Manual,
            Bounds = new Rectangle(70, 70, 320, 180)
        };
        form.Show();
        WF.Application.DoEvents();
        var frame = WindowEnumerator.FrameBoundsOf(form.Handle)!.Value;
        if (DwmGetWindowAttribute(form.Handle, 9, out NativeRect bounds, 16) == 0 && bounds.Right > bounds.Left)
            Assert.Equal(Rectangle.FromLTRB(bounds.Left, bounds.Top, bounds.Right, bounds.Bottom), frame);
        else
            Assert.Equal(form.Bounds, frame);

        int preference = 2;
        if (DwmSetWindowAttribute(form.Handle, 33, ref preference, sizeof(int)) != 0)
        {
            Assert.Equal(0, WindowEnumerator.CornerRadius(form.Handle));
            return;
        }
        Assert.Equal((int)Math.Round(8 * form.DeviceDpi / 96d), WindowEnumerator.CornerRadius(form.Handle));
        using var crop = new Bitmap(frame.Width, frame.Height);
        using (var g = Graphics.FromImage(crop)) g.Clear(Ink);
        // Both frozen selectors must preserve the original corner until the
        // capture service has checked for an exact native region.
        using var area = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        using var all = new FastAllInOneSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
        foreach (var selector in new object[] { area, all })
        {
            Set(selector, "_vs", frame);
            Set(selector, "_frozen", crop.Clone());
            selector.GetType().GetMethod("Confirm", Instance)!.Invoke(selector,
                [new Rectangle(Point.Empty, frame.Size), form.Handle]);
            using var raw = selector == area ? area.TakeCapturedRegion() : all.TakeCapturedRegion();
            Assert.Equal(form.Handle, selector == area ? area.SelectedWindow : all.SelectedWindow);
            Assert.Equal(Ink.ToArgb(), raw!.GetPixel(0, 0).ToArgb());
        }
        using var result = CaptureService.MaskWindowCapture(crop, form.Handle, frame, true);
        Assert.Equal(0, result.GetPixel(0, 0).ToArgb());
        Assert.Equal(Ink.ToArgb(), result.GetPixel(frame.Width / 2, 0).ToArgb());
        preference = 1;
        Assert.Equal(0, DwmSetWindowAttribute(form.Handle, 33, ref preference, sizeof(int)));
        Assert.Equal(0, WindowEnumerator.CornerRadius(form.Handle));
    }

    private static Bitmap DesktopCrop(Size size, PixelFormat format, Func<int, int, bool> inside)
    {
        var result = new Bitmap(size.Width, size.Height, format);
        for (int y = 0; y < size.Height; y++)
            for (int x = 0; x < size.Width; x++)
                result.SetPixel(x, y, inside(x, y) ? Ink : Color.White);
        return result;
    }

    private static void AssertPixels(Bitmap bitmap, Size size, Func<int, int, bool> inside)
    {
        Assert.Equal(size, bitmap.Size);
        Assert.Equal(PixelFormat.Format32bppArgb, bitmap.PixelFormat);
        for (int y = 0; y < size.Height; y++)
            for (int x = 0; x < size.Width; x++)
            {
                int expected = inside(x, y) ? Ink.ToArgb() : 0;
                int actual = bitmap.GetPixel(x, y).ToArgb();
                if (actual != expected)
                    Assert.Fail($"Pixel ({x}, {y}) expected {expected:X8}, got {actual:X8}");
            }
    }

    private sealed class PhysicalPixels : IDisposable
    {
        private readonly IntPtr _previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
        public void Dispose() => SetThreadDpiAwarenessContext(_previous);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")]
    private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);

    [DllImport("gdi32.dll")]
    private static extern bool PtInRegion(IntPtr region, int x, int y);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr window, int attribute, out NativeRect value, int size);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);
}
