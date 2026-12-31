using System.Diagnostics;
using System.Drawing;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Recording;
using Xunit;
using Xunit.Abstractions;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("Capture benchmarks")]
public class SelectorCrosshairAndMultiRegionTests(ITestOutputHelper output)
{
    private static readonly Rectangle Primary = new(0, 0, 1280, 800);
    private static readonly Rectangle Secondary = new(-900, -150, 900, 700);
    private static readonly Rectangle A = new(50, 75, 120, 90);
    private static readonly Rectangle B = new(450, 200, 140, 75);
    private static readonly Rectangle C = new(820, 490, 200, 130);

    private sealed class Session : IDisposable
    {
        private readonly Func<Point>? _cursor = FastRegionSelectorDialog.CursorProvider;
        private readonly Func<WF.Keys>? _keys = FastRegionSelectorDialog.ModifiersProvider;
        private readonly Func<Rectangle, double>? _dpi = RecordingMonitorDpi.ScaleSource;
        internal readonly FastRegionSelectorDialog Selector;
        internal Point Point = new(80, 95);
        internal WF.Keys Keys;

        internal Session(string mode = "command")
        {
            FastRegionSelectorDialog.CursorProvider = () => Point;
            FastRegionSelectorDialog.ModifiersProvider = () => Keys;
            RecordingMonitorDpi.ScaleSource = r => r == Secondary ? 1.5 : 1;
            var settings = new SettingsService();
            settings.Current.ShowCrosshair = true;
            settings.Current.CrosshairMode = mode;
            settings.Current.ShowMagnifier = false;
            settings.Current.SelectorHintSessions = SelectorHint.SessionsShown;
            Selector = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), settings)
            {
                MonitorsForRender = [Primary, Secondary],
                InvalidationLog = [],
            };
            Set("_vs", Primary);
            Set("_paneHover", true);
            Set("_elementGranularity", true);
            Set("_snapRects", new List<SnapRect>
            {
                new(1, A, false), new(2, B, false), new(3, C, false), new(4, Primary, true),
            });
        }

        internal void Set(string field, object value) =>
            typeof(FastRegionSelectorDialog).GetField(field, BindingFlags.NonPublic | BindingFlags.Instance)!
                .SetValue(Selector, value);

        internal void Move(Point point)
        {
            Point = point;
            Selector.HandleMouseMove();
        }

        internal void Click(Rectangle target, bool shift = true)
        {
            Keys = shift ? WF.Keys.Shift : WF.Keys.None;
            Move(new Point(target.Left + 5, target.Top + 5));
            var click = new WF.MouseEventArgs(WF.MouseButtons.Left, 1, 0, 0, 0);
            Selector.HandleMouseDown(click);
            Selector.HandleMouseUp(click);
        }

        public void Dispose()
        {
            Selector.Dispose();
            FastRegionSelectorDialog.CursorProvider = _cursor;
            FastRegionSelectorDialog.ModifiersProvider = _keys;
            RecordingMonitorDpi.ScaleSource = _dpi;
        }
    }

    [Theory]
    [InlineData(140, false)]
    [InlineData(700, true)]
    public void ScrollingClickUsesThePaneResolvedDuringThePress(int x, bool main)
    {
        using var session = new Session();
        session.Set("_elementGranularity", false);
        session.Set("_windows", new List<WindowInfo> { new(4, "Chat", Primary) });
        var sidebar = new Rectangle(0, 50, 320, 700);
        var chat = new Rectangle(320, 50, 960, 700);
        var panes = (Dictionary<nint, Rectangle[]>)typeof(FastRegionSelectorDialog)
            .GetField("_scrollPanes", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(session.Selector)!;
        panes[4] = [];
        session.Move(new Point(x, 380));
        var click = new WF.MouseEventArgs(WF.MouseButtons.Left, 1, 0, 0, 0);
        session.Selector.HandleMouseDown(click);
        panes[4] = [sidebar, chat, Primary];
        session.Selector.HandleMouseUp(click);
        Assert.Equal(main ? chat : sidebar, session.Selector.SelectedRegionPx);
        Assert.Equal(new Point(x, 380), session.Selector.PanePress);
    }

    [Fact]
    public void FrozenDesktopTracksCtrlAndAlwaysGuides()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        using var process = Process.GetCurrentProcess();
        void ExerciseModes()
        {
            CheckFrozenSession("command", heldAtOpen: false, allowCapture: true);
            CheckFrozenSession("command", heldAtOpen: true, allowCapture: false);
            CheckFrozenSession("always", heldAtOpen: false, allowCapture: true);
            // Let delayed accessibility and framework work settle before comparing
            // process-wide handle counts. The individual HWNDs are checked at close.
            var clock = Stopwatch.StartNew();
            PumpUntil(() => clock.ElapsedMilliseconds >= 1000);
            GC.Collect();
            GC.WaitForPendingFinalizers();
            GC.Collect();
            clock.Restart();
            PumpUntil(() => clock.ElapsedMilliseconds >= 1000);
        }

        var originalGrab = SelectorFreeze.WarmGrab;
        var originalObserver = SelectorCrosshairOverlay.FramePresented;
        try
        {
            // Warm WinForms, GDI+ and the animation clock before counting process handles.
            ExerciseModes();
            uint gdi = GetGuiResources(process.Handle, 0), user = GetGuiResources(process.Handle, 1);
            ExerciseModes();
            output.WriteLine($"GDI {gdi} -> {GetGuiResources(process.Handle, 0)}, USER {user} -> {GetGuiResources(process.Handle, 1)}");
            Assert.True(GetGuiResources(process.Handle, 0) <= gdi);
            Assert.True(GetGuiResources(process.Handle, 1) <= user);
        }
        finally
        {
            SelectorFreeze.WarmGrab = originalGrab;
            SelectorCrosshairOverlay.FramePresented = originalObserver;
        }
    }

    private void CheckFrozenSession(string mode, bool heldAtOpen, bool allowCapture)
    {
        var third = new Rectangle(Primary.Right, 0, 800, 600);
        Rectangle desktop = Rectangle.Union(Rectangle.Union(Primary, Secondary), third);
        bool always = mode == "always";
        SelectorFreeze.WarmGrab = () =>
        {
            var frame = new Bitmap(desktop.Width, desktop.Height, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
            using var g = Graphics.FromImage(frame);
            g.Clear(always ? Color.White : Color.FromArgb(40, 60, 80));
            return frame;
        };
        // Inspect the exact premultiplied DIB after a successful UpdateLayeredWindow.
        // No re-render of the guides or simulated composition.
        var uploads = new Dictionary<nint, (Color Core, Color Halo, Color Edge)>();
        SelectorCrosshairOverlay.FramePresented = (window, frame) =>
        {
            var bitmap = (Bitmap)typeof(AlphaOverlayWindow.ReusableFrame)
                .GetField("_bitmap", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(frame)!;
            bool vertical = bitmap.Height > bitmap.Width;
            Color Pixel(int offset) => bitmap.GetPixel(bitmap.Width / 2 + (vertical ? offset : 0),
                bitmap.Height / 2 + (vertical ? 0 : offset));
            uploads[window] = (Pixel(0), Pixel(1), Pixel(2));
        };

        Point a = new(170, 150), b = new(550, 420);
        using var session = new Session(mode) { Point = a, Keys = heldAtOpen ? WF.Keys.Control : WF.Keys.None };
        var selector = session.Selector;
        selector.MonitorsForRender = [Primary, Secondary, third];
        var completion = selector.ShowAsync();
        var guides = Assert.IsType<SelectorCrosshairOverlay>(selector.Crosshairs);
        nint v = guides.Vertical, h = guides.Horizontal;
        Assert.True(guides.Hooked);
        Assert.Equal(!always, guides.KeyboardHooked);
        Assert.Equal(always || heldAtOpen, guides.Visible);
        var panes = selector.SurfaceHandlesForRender().Take(3).ToArray();
        Assert.Equal(3, panes.Length);
        foreach (var window in panes.Append(v).Append(h))
        {
            Assert.True(GetWindowDisplayAffinity(window, out uint affinity));
            Assert.Equal(0x11u, affinity);
            if (!allowCapture) continue;
            Assert.True(SetWindowDisplayAffinity(window, 0));
            Assert.True(GetWindowDisplayAffinity(window, out affinity));
            Assert.Equal(0u, affinity);
        }

        PumpUntil(() => GetLayeredWindowAttributes(selector.Handle, out _, out byte alpha, out _) && alpha == 255);
        Assert.True(IsWindowVisible(selector.Handle));
        // A window DC is readable on an inactive desktop. Check the actual opaque
        // selector independently of the separate desktop-composition check below.
        var dc = GetDC(selector.Handle);
        try { Assert.Equal(always ? 0x008C8C8Cu : 0x002C2116u, GetPixel(dc, 30, 30)); }
        finally { ReleaseDC(selector.Handle, dc); }

        bool readScreen = allowCapture, probed = false;
        void CheckPixels(Point? visible)
        {
            if (!readScreen) return;
            // Inactive desktops can reject screen DC reads even with affinity cleared.
            // Only tolerate that exact failure on the initial probe. A readable screen
            // must pass every pixel assertion, including clearance at the old position.
            _ = DwmFlush();
            Bitmap shot;
            try { shot = CaptureService.CaptureSingleBitBlt(Primary, includeLayeredWindows: true); }
            catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode == 5 && !probed &&
                Environment.GetEnvironmentVariable("WINSHOT_REQUIRE_SCREEN_PIXELS") != "1")
            {
                readScreen = false;
                output.WriteLine("Screen BitBlt denied (5). Checking uploaded strips and native stacking only.");
                return;
            }
            probed = true;
            using (shot)
            {
                var background = shot.GetPixel(30, 30);
                Assert.Equal(always ? 140 : 22, background.R);
                foreach (var p in new[] { a, b })
                {
                    foreach (var sample in new[] { new Point(p.X, 40), new Point(p.X, 730),
                        new Point(40, p.Y), new Point(1120, p.Y) })
                    {
                        var pixel = shot.GetPixel(sample.X, sample.Y);
                        if (p == visible)
                        {
                            Assert.Equal(Color.White.ToArgb(), pixel.ToArgb());
                            var halo = shot.GetPixel(sample.X + (sample.X == p.X ? 1 : 0),
                                sample.Y + (sample.Y == p.Y ? 1 : 0));
                            Assert.True(halo.R < background.R);
                        }
                        else Assert.Equal(background.ToArgb(), pixel.ToArgb());
                    }
                }
            }
        }

        void CheckGuides(Point point, Rectangle monitor)
        {
            Assert.True(IsWindowVisible(v) && IsWindowVisible(h));
            var surfaces = selector.SurfaceHandlesForRender();
            Assert.False(SelectorForeground.IsCovered(v, surfaces));
            Assert.False(SelectorForeground.IsCovered(h, surfaces));
            foreach (var pane in panes)
            {
                var above = new HashSet<nint>();
                for (nint w = GetWindow(pane, 3); w != 0 && above.Add(w); w = GetWindow(w, 3)) { } // GW_HWNDPREV
                Assert.Contains(v, above);
                Assert.Contains(h, above);
            }
            foreach (var strip in new[] { v, h })
            {
                var pixels = uploads[strip];
                Assert.Equal(Color.White.ToArgb(), pixels.Core.ToArgb());
                Assert.Equal(Color.FromArgb(155, Color.Black).ToArgb(), pixels.Halo.ToArgb());
                Assert.Equal(0, pixels.Edge.A);
            }
            Assert.True(GetWindowRect(v, out var vertical) && vertical.Bounds.Height == monitor.Height);
            Assert.True(GetWindowRect(h, out var horizontal) && horizontal.Bounds.Width == monitor.Width);
            Assert.Equal(new Point(point.X, monitor.Top), new Point(vertical.Left + vertical.Bounds.Width / 2, vertical.Top));
            Assert.Equal(new Point(monitor.Left, point.Y), new Point(horizontal.Left, horizontal.Top + horizontal.Bounds.Height / 2));
        }

        if (!guides.Visible)
        {
            Assert.False(IsWindowVisible(v) || IsWindowVisible(h));
            CheckPixels(null);
            // Reproduce a focus restore that put an opaque selector over both hidden strips.
            Assert.True(SetWindowPos(selector.Handle, -1, 0, 0, 0, 0, 0x13));
            session.Keys = WF.Keys.Control;
            long start = Stopwatch.GetTimestamp();
            selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.ControlKey | WF.Keys.Control));
            output.WriteLine($"Ctrl down to native show {Stopwatch.GetElapsedTime(start).TotalMilliseconds:F3} ms");
        }
        CheckGuides(a, Primary);
        CheckPixels(a);
        SelectorForeground.Restore(selector);
        Assert.True(SetWindowPos(panes[1], -1, 0, 0, 0, 0, 0x13));
        SelectorForeground.KeepOnTop(selector.SurfaceHandlesForRender(), a, guides);
        CheckGuides(a, Primary);

        long moved = Stopwatch.GetTimestamp();
        session.Move(b);
        Assert.True(SpinWait.SpinUntil(() => GetWindowRect(v, out var vr) && GetWindowRect(h, out var hr)
            && vr.Left + vr.Bounds.Width / 2 == b.X && hr.Top + hr.Bounds.Height / 2 == b.Y, 500));
        output.WriteLine($"Move to both native positions {Stopwatch.GetElapsedTime(moved).TotalMilliseconds:F3} ms");
        CheckGuides(b, Primary);
        CheckPixels(b);
        foreach (var monitor in new[] { Secondary, third, Primary })
        {
            var point = monitor == Primary ? b : new Point(monitor.Left + 200, monitor.Top + 200);
            session.Move(point);
            CheckGuides(point, monitor);
        }
        session.Keys = WF.Keys.None;
        long released = Stopwatch.GetTimestamp();
        selector.HandleKeyUp(new WF.KeyEventArgs(WF.Keys.ControlKey));
        output.WriteLine($"Ctrl up to native update {Stopwatch.GetElapsedTime(released).TotalMilliseconds:F3} ms");
        Assert.Equal(always, IsWindowVisible(v));
        Assert.Equal(always, IsWindowVisible(h));
        CheckPixels(always ? b : null);
        if (!always)
        {
            // The focus-independent follow tick must also catch stationary changes.
            session.Keys = WF.Keys.Control;
            PumpUntil(() => guides.Visible);
            CheckGuides(b, Primary);
            session.Keys = WF.Keys.None;
            PumpUntil(() => !guides.Visible);
        }
        selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Escape));
        PumpUntil(() => completion.IsCompleted);
        Assert.True(completion.IsCompletedSuccessfully);
        Assert.False(IsWindow(v) || IsWindow(h) || guides.Hooked || guides.KeyboardHooked);
    }

    private static void PumpUntil(Func<bool> ready)
    {
        var timer = Stopwatch.StartNew();
        while (!ready() && timer.ElapsedMilliseconds < 3000)
        {
            WF.Application.DoEvents();
            Thread.Sleep(1);
        }
        Assert.True(ready());
    }

    [DllImport("user32.dll")] private static extern nint GetDC(nint window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(nint window, nint dc);
    [DllImport("gdi32.dll")] private static extern uint GetPixel(nint dc, int x, int y);
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    [DllImport("user32.dll")] private static extern bool GetLayeredWindowAttributes(nint window, out uint key, out byte alpha, out uint flags);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint w, nint after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern bool SetWindowDisplayAffinity(nint window, uint affinity);
    [DllImport("user32.dll")] private static extern bool GetWindowDisplayAffinity(nint window, out uint affinity);
    [DllImport("user32.dll")] private static extern nint GetWindow(nint window, uint direction);

    [Fact]
    public void CtrlTracksBothStripWindowsAcrossDisplaysWithoutInvalidatingTheSurface()
    {
        using var session = new Session();
        var selector = session.Selector;
        _ = selector.Handle;
        session.Keys = WF.Keys.Control;
        selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.ControlKey | WF.Keys.Control));
        var guides = Assert.IsType<SelectorCrosshairOverlay>(selector.Crosshairs);
        Assert.True(guides.Hooked);
        Assert.True(IsWindowVisible(guides.Vertical));
        Assert.True(IsWindowVisible(guides.Horizontal));
        selector.InvalidationLog!.Clear();
        var samples = new List<double>();
        var completed = new List<double>();
        foreach (var monitor in new[] { Primary, Secondary, Primary })
        {
            session.Move(new Point(monitor.Left + 5, monitor.Top + 5));
            for (int i = 0; i < 50; i++)
            {
                var point = new Point(monitor.Left + 20 + 10 * i, monitor.Top + 20 + 8 * i);
                long start = Stopwatch.GetTimestamp();
                session.Move(point);
                samples.Add(Stopwatch.GetElapsedTime(start).TotalMilliseconds);
                int radius = monitor == Primary ? 2 : 3;
                var expectedV = new Rectangle(point.X - radius, monitor.Top, 2 * radius + 1, monitor.Height);
                var expectedH = new Rectangle(monitor.Left, point.Y - radius, monitor.Width, 2 * radius + 1);
                Rect v, h;
                do
                {
                    Assert.True(GetWindowRect(guides.Vertical, out v));
                    Assert.True(GetWindowRect(guides.Horizontal, out h));
                    if (v.Bounds == expectedV && h.Bounds == expectedH) break;
                    Thread.Yield();
                } while (Stopwatch.GetElapsedTime(start).TotalMilliseconds < 250);
                completed.Add(Stopwatch.GetElapsedTime(start).TotalMilliseconds);
                Assert.Equal(expectedV, v.Bounds);
                Assert.Equal(expectedH, h.Bounds);
            }
        }
        samples.Sort();
        completed.Sort();
        output.WriteLine($"Position observed: median {completed[75]:F4} ms, p95 {completed[142]:F4} ms, max {completed[^1]:F4} ms");
        output.WriteLine($"Selector move submission (150 samples): median {samples[75]:F4} ms, p95 {samples[142]:F4} ms, max {samples[^1]:F4} ms");
        Assert.True(samples[142] < 1, $"p95 {samples[142]:F4} ms");
        Assert.Empty(selector.InvalidationLog);
        session.Keys = WF.Keys.None;
        selector.HandleKeyUp(new WF.KeyEventArgs(WF.Keys.ControlKey));
        Assert.False(IsWindowVisible(guides.Vertical));
        Assert.False(IsWindowVisible(guides.Horizontal));
        selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Escape));
        Assert.False(guides.Hooked);
        Assert.Null(selector.Crosshairs);
    }

    [Fact]
    public void AlwaysOnGuidesHideForDragAndPendingSelection()
    {
        using var session = new Session("always");
        var selector = session.Selector;
        _ = selector.Handle;
        session.Move(new Point(100, 90));
        var guides = Assert.IsType<SelectorCrosshairOverlay>(selector.Crosshairs);
        Assert.True(guides.Visible);
        var left = new WF.MouseEventArgs(WF.MouseButtons.Left, 1, 0, 0, 0);
        selector.HandleMouseDown(left);
        Assert.False(guides.Visible);
        session.Move(new Point(104, 95));
        selector.HandleMouseUp(left);
        Assert.NotNull(selector.PendingRegion);
        Assert.False(guides.Visible);
        selector.Park();
        Assert.False(guides.Hooked);
        Assert.Null(selector.Crosshairs);
    }

    [Fact]
    public void DisposalReleasesNativeWindowsHookAndDrawingHandles()
    {
        using var process = Process.GetCurrentProcess();
        static void Cycle()
        {
            using var guides = new SelectorCrosshairOverlay(p => p.X < 0 ? Secondary : Primary, new Point(100, 90));
            guides.ShowAt(new Point(100, 90));
            guides.ShowAt(new Point(-300, 110));
            Assert.True(guides.Visible);
            nint v = guides.Vertical, h = guides.Horizontal;
            guides.Dispose();
            Assert.False(IsWindow(v));
            Assert.False(IsWindow(h));
            Assert.False(guides.Hooked);
        }
        Cycle();
        uint gdi = GetGuiResources(process.Handle, 0), user = GetGuiResources(process.Handle, 1);
        for (int i = 0; i < 12; i++) Cycle();
        Assert.True(GetGuiResources(process.Handle, 0) <= gdi);
        Assert.True(GetGuiResources(process.Handle, 1) <= user);
    }

    [Theory]
    [InlineData(2, true)]
    [InlineData(2, false)]
    [InlineData(3, true)]
    [InlineData(3, false)]
    public void EnterOrFinalClickCapturesExactUnion(int count, bool enter)
    {
        using var session = new Session();
        var picks = new[] { A, B, C }.Take(count).ToArray();
        foreach (var pick in picks.Take(enter ? count : count - 1))
        {
            session.Click(pick);
            Assert.Equal(WF.DialogResult.None, session.Selector.DialogResult);
        }
        if (enter) session.Selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Enter));
        else session.Click(picks[^1], false);
        Assert.Equal(WF.DialogResult.OK, session.Selector.DialogResult);
        Assert.Equal(picks.Aggregate(Rectangle.Union), session.Selector.SelectedRegionPx);
        Assert.False(session.Selector.BareBackgroundRequested);
        Assert.False(session.Selector.SelectedByPaneClick);
    }

    [Theory]
    [InlineData(WF.Keys.Back)]
    [InlineData(WF.Keys.Control | WF.Keys.Z)]
    [InlineData(WF.Keys.None)]
    public void UndoOrToggleRemovesLastPick(WF.Keys key)
    {
        using var session = new Session();
        session.Click(A);
        session.Click(B);
        session.Click(C);
        if (key == WF.Keys.None) session.Click(C);
        else session.Selector.HandleKeyDown(new WF.KeyEventArgs(key));
        session.Selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Enter));
        Assert.Equal(Rectangle.Union(A, B), session.Selector.SelectedRegionPx);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ButtonOrClickInGapCapturesOnlyThePickedBounds(bool button)
    {
        using var session = new Session();
        session.Click(A);
        session.Click(B);
        session.Click(button ? session.Selector.CombinedBar().Button : new Rectangle(250, 120, 15, 15), false);
        Assert.Equal(Rectangle.Union(A, B), session.Selector.SelectedRegionPx);
    }

    [Fact]
    public void ShiftPreviewBrightensTheGapButEnterKeepsOnlyPickedPixels()
    {
        using var session = new Session();
        var frame = new Bitmap(Primary.Width, Primary.Height, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
        session.Set("_frozen", frame);
        using (var canvas = Graphics.FromImage(frame)) canvas.Clear(Color.CornflowerBlue);
        session.Click(A);
        session.Click(B);
        session.Move(new Point(C.Left + 10, C.Top + 10));
        using var render = new Bitmap(Primary.Width, Primary.Height);
        using var graphics = Graphics.FromImage(render);
        session.Selector.PaintSurface(graphics, Primary);
        Assert.Equal(Color.CornflowerBlue.ToArgb(), render.GetPixel(700, 180).ToArgb());
        session.Keys = WF.Keys.None;
        session.Selector.HandleKeyUp(new WF.KeyEventArgs(WF.Keys.ShiftKey));
        session.Selector.PaintSurface(graphics, Primary);
        Assert.NotEqual(Color.CornflowerBlue.ToArgb(), render.GetPixel(700, 180).ToArgb());
        Assert.Equal(Color.CornflowerBlue.ToArgb(), render.GetPixel(250, 120).ToArgb());
        session.Selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Enter));
        using var captured = session.Selector.TakeCapturedRegion();
        Assert.NotNull(captured);
        Assert.Equal(Rectangle.Union(A, B).Size, captured.Size);
        Assert.Equal(Color.CornflowerBlue.ToArgb(), captured.GetPixel(200, 45).ToArgb());
    }

    [Fact]
    public void WheelChoiceSurvivesShiftClick()
    {
        using var session = new Session();
        session.Move(new Point(A.Left + 5, A.Top + 5));
        session.Selector.HandleMouseWheel(new WF.MouseEventArgs(WF.MouseButtons.None, 0, 0, 0, 120));
        session.Click(A);
        session.Selector.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Enter));
        Assert.Equal(Primary, session.Selector.SelectedRegionPx);
    }

    [Fact]
    public void RemovingOnlyPickRestoresSingleClick()
    {
        using var session = new Session();
        session.Click(A);
        session.Click(A);
        session.Click(B, false);
        Assert.Equal(B, session.Selector.SelectedRegionPx);
        Assert.True(session.Selector.SelectedByPaneClick);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(3)]
    public void RightClickAlwaysCancels(int count)
    {
        using var session = new Session();
        foreach (var pick in new[] { A, B, C }.Take(count)) session.Click(pick);
        session.Selector.HandleMouseDown(new WF.MouseEventArgs(WF.MouseButtons.Right, 1, 0, 0, 0));
        Assert.Equal(WF.DialogResult.Cancel, session.Selector.DialogResult);
        Assert.Null(session.Selector.SelectedRegionPx);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect
    {
        public int Left, Top, Right, Bottom;
        public readonly Rectangle Bounds => Rectangle.FromLTRB(Left, Top, Right, Bottom);
    }
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out Rect rect);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(nint window);
    [DllImport("user32.dll")] private static extern bool IsWindow(nint window);
    [DllImport("user32.dll")] private static extern uint GetGuiResources(nint process, uint flags);
}
