using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using WinShot.Capture;
using WinShot.Core;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

/// <summary>
/// Isaiah, 2026-11-03: a capture "clears my desktop" on the laptop screen, and a Start menu
/// that was open is gone from the frozen shot. Two causes, one per half of this file.
/// </summary>
[Collection("MotionRefcount")]
public class CaptureFreshnessTests
{
    // ---- the warm grabber must not serve an old frame ----------------------------------

    /// <summary>
    /// The warm duplication kept the last frame it had copied whenever AcquireNextFrame
    /// failed. That is right for a wait timeout (nothing changed) and wrong for everything
    /// else: after Windows takes a screen's duplication away it never delivers again, so the
    /// freeze showed that screen as it looked before the refresh-rate switch, sleep or lock.
    /// </summary>
    [Theory]
    [InlineData(0x887A0027u, true)]   // DXGI_ERROR_WAIT_TIMEOUT: the screen has not changed
    [InlineData(0x887A0026u, false)]  // DXGI_ERROR_ACCESS_LOST: mode switch, sleep, lock, full screen
    [InlineData(0x887A0005u, false)]  // DXGI_ERROR_DEVICE_REMOVED: driver reset
    [InlineData(0x887A0001u, false)]  // DXGI_ERROR_INVALID_CALL
    [InlineData(0x80070005u, false)]  // E_ACCESSDENIED: secure desktop
    public void OnlyAWaitTimeoutKeepsTheLastFrame(uint hresult, bool keeps)
        => Assert.Equal(keeps, DesktopDuplicationCapture.KeepsLastFrame(hresult));

    [Theory]
    [InlineData(0x887A0027u)]
    [InlineData(0u)] // acquired pointer-only update
    public void StaticScreenSeedsOnceThenAcceptsTheFirstPresent(uint code)
    {
        Assert.Equal(DesktopDuplicationCapture.FrameAction.Seed,
            DesktopDuplicationCapture.NextFrame("static", false, code, 0));
        Assert.Equal(DesktopDuplicationCapture.FrameAction.Keep,
            DesktopDuplicationCapture.NextFrame("static", true, code, 0));
        Assert.Equal(DesktopDuplicationCapture.FrameAction.Copy,
            DesktopDuplicationCapture.NextFrame("static", true, 0, 1));
        Assert.Throws<DesktopDuplicationCapture.DuplicationLostException>(() =>
            DesktopDuplicationCapture.NextFrame("static", true, 0x887A0026u, 0));
    }

    private static readonly SD.Rectangle Laptop = new(0, 0, 400, 250);
    private static readonly SD.Rectangle External = new(400, 0, 400, 250);
    private static readonly SD.Rectangle Both = new(0, 0, 800, 250);

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void OneReadPerReusedScreenMatchesIndividualRows(bool menuOpen)
    {
        SD.Rectangle bounds = new(-400, -125, 800, 250);
        SD.Rectangle left = new(-400, -125, 400, 250);
        SD.Rectangle right = new(0, -80, 300, 201);
        SD.Rectangle[] screens = [left, right];
        using var frame = Desktop(bounds, 1);
        using var live = (SD.Bitmap)frame.Clone();
        if (menuOpen)
        {
            using var graphics = SD.Graphics.FromImage(live);
            graphics.FillRectangle(SD.Brushes.White, 400, 130, 200, 115);
        }

        var expected = FreezeFrameCheck.FindStaleScreen(frame, bounds, screens, RowsOf(live, bounds));
        Assert.Equal(menuOpen, expected.HasValue);
        var bands = new List<SD.Rectangle>();
        var data = live.LockBits(new SD.Rectangle(SD.Point.Empty, bounds.Size),
            System.Drawing.Imaging.ImageLockMode.ReadOnly, live.PixelFormat);
        try
        {
            var actual = FreezeFrameCheck.FindStaleBands(frame, bounds, screens, band =>
            {
                bands.Add(band);
                return (data.Scan0 + (band.Top - bounds.Top) * data.Stride + (band.Left - bounds.Left) * 4,
                    data.Stride);
            });
            Assert.Equal(expected, actual);
            Assert.Equal(new SD.Rectangle(-400, -75, 400, 151), bands[0]);
            Assert.Equal(new SD.Rectangle(0, -40, 300, 121), bands[1]);
            Assert.Equal(2, bands.Count);
        }
        finally { live.UnlockBits(data); }
    }

    /// <summary>Paints a "desktop": a wallpaper with a few windows on it.</summary>
    private static SD.Bitmap Desktop(SD.Rectangle bounds, int seed)
    {
        var bmp = new SD.Bitmap(bounds.Width, bounds.Height, System.Drawing.Imaging.PixelFormat.Format32bppRgb);
        using var g = SD.Graphics.FromImage(bmp);
        g.Clear(SD.Color.FromArgb(30, 60 + seed * 40 % 160, 110));
        var rng = new Random(seed);
        for (int i = 0; i < 6; i++)
        {
            using var brush = new SD.SolidBrush(SD.Color.FromArgb(rng.Next(256), rng.Next(256), rng.Next(256)));
            g.FillRectangle(brush, rng.Next(bounds.Width - 60), rng.Next(bounds.Height - 40), 60 + rng.Next(200), 40 + rng.Next(150));
        }
        return bmp;
    }

    private static Func<SD.Rectangle, SD.Bitmap?> RowsOf(SD.Bitmap live, SD.Rectangle liveBounds) => row =>
        live.Clone(new SD.Rectangle(row.X - liveBounds.X, row.Y - liveBounds.Y, row.Width, row.Height),
            System.Drawing.Imaging.PixelFormat.Format32bppRgb);

    [Fact]
    public void AFrameThatMatchesTheScreenPasses()
    {
        using SD.Bitmap screen = Desktop(Both, 1);
        Assert.Null(FreezeFrameCheck.FindStaleScreen(screen, Both, new[] { Laptop, External }, RowsOf(screen, Both)));
    }

    /// <summary>The reported case: the external screens are right and the laptop panel's
    /// frame is an old picture.</summary>
    [Fact]
    public void AnOldPictureOfOneScreenIsCaught()
    {
        using SD.Bitmap now = Desktop(Both, 1);
        using SD.Bitmap frame = (SD.Bitmap)now.Clone();
        using (SD.Bitmap old = Desktop(Laptop, 7))
        using (var g = SD.Graphics.FromImage(frame))
            g.DrawImageUnscaled(old, 0, 0);

        var stale = FreezeFrameCheck.FindStaleScreen(frame, Both, new[] { Laptop, External }, RowsOf(now, Both));
        Assert.NotNull(stale);
        Assert.Equal(Laptop, stale!.Value.Screen);
    }

    /// <summary>A playing video or a ticking clock changes a little of the screen between the
    /// two reads. That must not throw away a good frame.</summary>
    [Fact]
    public void ASmallMovingPartOfTheScreenIsNotStale()
    {
        using SD.Bitmap now = Desktop(Both, 1);
        using SD.Bitmap frame = (SD.Bitmap)now.Clone();
        using (var g = SD.Graphics.FromImage(frame))
            g.FillRectangle(SD.Brushes.White, 20, 0, 40, 250); // a tenth of the laptop's width, every row

        Assert.Null(FreezeFrameCheck.FindStaleScreen(frame, Both, new[] { Laptop, External }, RowsOf(now, Both)));
    }

    [Fact]
    public void AScreenThatCannotBeReadIsSkippedNotCalledStale()
    {
        using SD.Bitmap frame = Desktop(Both, 1);
        Assert.Null(FreezeFrameCheck.FindStaleScreen(frame, Both, new[] { Laptop, External }, _ => null));
    }

    // ---- a deferred open must not take focus before its frame ---------------------------

    [Fact]
    public void OnlyADeferredOpenHoldsFocusBack()
    {
        Assert.True(SelectorFreeze.HoldsFocusUntilFrozen(SelectorEntry.TransparentUntilFrozen));
        Assert.False(SelectorFreeze.HoldsFocusUntilFrozen(SelectorEntry.FrozenReady));
        Assert.False(SelectorFreeze.HoldsFocusUntilFrozen(SelectorEntry.LiveTranslucent));
        // Long enough for a deferred grab (85-160 ms measured), short enough that keys
        // typed into a slow open still reach the selector soon.
        Assert.InRange(SelectorFreeze.HoldFocusMaxMs, 200, 500);
    }

    /// <summary>
    /// Taking focus closes the Start menu, a context menu or a tooltip. A deferred open used
    /// to take it the moment its alpha-0 surfaces went up, then grab the frame: the menu was
    /// closed by the time the picture was taken. Here a plain window stands in for the menu,
    /// the warm grab misses and the deferred grab is held open, and the selector must leave
    /// the active window alone until the frame is in hand.
    ///
    /// Check first opens as well as reuse. Activation is read per thread because the hidden
    /// test desktop cannot take the user's foreground.
    /// </summary>
    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public void ADeferredOpenLeavesTheActiveWindowAloneUntilItsFrameLands(bool allInOne, bool parked)
    {
        RunSta(() =>
        {
            Assert.Equal(0, Motion.Holders);
            Motion.TrackHolders = true;
            var release = new TaskCompletionSource();
            using var seams = new GrabSeams(release);
            using var menu = MenuStandIn();
            var (selector, open) = CreateSelector(allInOne, parked);
            try
            {
                if (parked)
                    Assert.Equal(SelectorFreeze.TransparentAlpha, SurfaceAlpha(selector));
                menu.Show();
                menu.Activate();
                Assert.True(Pump(() => GetActiveWindow() == menu.Handle, 1000), "the stand-in never became active");

                bool menuDeactivated = false;
                menu.Deactivate += (_, _) => menuDeactivated = true;
                Task<WF.DialogResult> session = open();
                Assert.False(menuDeactivated, "the menu lost focus during selector setup");
                Assert.Equal(SelectorFreeze.TransparentAlpha, SurfaceAlpha(selector));

                // Process the posted toolbar show while the screen grab is still held.
                Pump(() => menuDeactivated, 75);
                Assert.False(menuDeactivated, "the menu lost focus while the selector waited for the frame");
                Assert.True(GetActiveWindow() == menu.Handle,
                    $"the menu is no longer active before the frame was grabbed (active {Describe(GetActiveWindow(), menu, selector)})");

                release.TrySetResult();
                Assert.True(Pump(() => SurfaceAlpha(selector) == SelectorFreeze.FrozenAlpha, 3000),
                    "the selector never painted its frozen frame");
                Assert.True(GetActiveWindow() == selector.Handle,
                    $"the selector did not take focus once its frame landed (active {Describe(GetActiveWindow(), menu, selector)})");

                Complete(selector, WF.DialogResult.Cancel);
                Assert.True(Pump(() => session.IsCompleted, 2000));
            }
            finally
            {
                release.TrySetResult();
                selector.Dispose();
            }

            // Every ramp the session started gives the shared clock back with it. A ramp
            // still finishing gets its own few frames first: this thread is about to end, and
            // a tween left on it would never tick again.
            Pump(() => Motion.Holders == 0, 1500);
            Assert.True(Motion.Holders == 0,
                $"{Motion.Holders} motion holder(s) left behind, created at:\n{Motion.DescribeLiveHolders()}");
        });
    }

    [Fact]
    public void DisposingAllInOneDuringADeferredGrabReleasesItsFollowClock()
    {
        RunSta(() =>
        {
            Assert.Equal(0, Motion.Holders);
            var release = new TaskCompletionSource();
            using var seams = new GrabSeams(release);
            using var selector = new FastAllInOneSelectorDialog(
                () => Task.FromResult(new List<WindowInfo>()), settings: null);
            try
            {
                _ = selector.ShowAsync();
                Assert.True(Motion.Holders > 0);
                selector.Dispose();
                Assert.Equal(0, Motion.Holders);
            }
            finally
            {
                release.TrySetResult();
            }
        });
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void AReadyFrameFadesInFromTransparent(bool allInOne, bool windowMode)
    {
        RunSta(() =>
        {
            Func<SD.Bitmap?> previousGrab = SelectorFreeze.WarmGrab;
            Func<bool> previousAnimations = Motion.AnimationsEnabled;
            SD.Rectangle bounds = CaptureService.VirtualScreen;
            SelectorFreeze.WarmGrab = () => new SD.Bitmap(bounds.Width, bounds.Height);
            Motion.AnimationsEnabled = () => true;
            var (selector, open) = CreateSelector(allInOne, parked: true, windowMode);
            try
            {
                Task<WF.DialogResult> session = open();
                Assert.Equal(SelectorFreeze.TransparentAlpha, SurfaceAlpha(selector));
                if (windowMode)
                    Thread.Sleep(SelectorFreeze.FadeDurationMs + 25);
                // DoEvents can drain the entire 90 ms ramp in one call while the
                // window highlight repaints. Observe the native alpha independently.
                var handle = selector.Handle;
                using var started = new ManualResetEventSlim();
                var observed = Task.Run(() =>
                {
                    started.Set();
                    return SpinWait.SpinUntil(() =>
                        GetLayeredWindowAttributes(handle, out _, out byte a, out _) && a is > 0 and < 255, 1500);
                });
                Assert.True(started.Wait(1500));
                Assert.True(Pump(() => SurfaceAlpha(selector) == SelectorFreeze.FrozenAlpha, 2000),
                    "the selector did not finish the fade");
                Assert.True(observed.GetAwaiter().GetResult(), "the selector skipped the fade");
                Complete(selector, WF.DialogResult.Cancel);
                Assert.True(Pump(() => session.IsCompleted, 2000));
                Assert.Equal(SelectorFreeze.TransparentAlpha, SurfaceAlpha(selector));
            }
            finally
            {
                selector.Dispose();
                SelectorFreeze.WarmGrab = previousGrab;
                Motion.AnimationsEnabled = previousAnimations;
            }
        });
    }

    /// <summary>
    /// The hold is bounded: a grab that stalls (remote-control software can hold the capture
    /// path for seconds) must not leave the keyboard going to another window.
    /// </summary>
    [Fact]
    public void AStalledGrabStillMakesTheSelectorActiveSoon()
    {
        RunSta(() =>
        {
            Assert.Equal(0, Motion.Holders);
            Motion.TrackHolders = true;
            var release = new TaskCompletionSource();
            using var seams = new GrabSeams(release);
            using var menu = MenuStandIn();
            var (selector, open) = CreateSelector(allInOne: false, parked: true);
            try
            {
                menu.Show();
                menu.Activate();
                Pump(() => GetActiveWindow() == menu.Handle, 1000);

                var clock = Stopwatch.StartNew();
                Task<WF.DialogResult> session = open();
                Assert.True(Pump(() => GetActiveWindow() == selector.Handle, 3000),
                    $"a stalled grab kept the selector from becoming active (active {Describe(GetActiveWindow(), menu, selector)})");
                Assert.True(clock.ElapsedMilliseconds < SelectorFreeze.HoldFocusMaxMs + 1500,
                    $"the selector became active after {clock.ElapsedMilliseconds} ms");

                Complete(selector, WF.DialogResult.Cancel);
                release.TrySetResult();
                Pump(() => session.IsCompleted, 2000);
            }
            finally
            {
                release.TrySetResult();
                selector.Dispose();
            }

            // Every ramp the session started gives the shared clock back with it. A ramp
            // still finishing gets its own few frames first: this thread is about to end, and
            // a tween left on it would never tick again.
            Pump(() => Motion.Holders == 0, 1500);
            Assert.True(Motion.Holders == 0,
                $"{Motion.Holders} motion holder(s) left behind, created at:\n{Motion.DescribeLiveHolders()}");
        });
    }

    /// <summary>Points both grabs at a cold device and a deferred grab held on an event.</summary>
    private sealed class GrabSeams : IDisposable
    {
        private readonly Func<SD.Bitmap?> _warm = SelectorFreeze.WarmGrab;
        private readonly Func<SD.Bitmap> _deferred = SelectorFreeze.DeferredGrab;
        private readonly Func<bool> _animations = Motion.AnimationsEnabled;

        public GrabSeams(TaskCompletionSource release)
        {
            // These tests are about focus, not ramps: with animations off every ramp lands
            // inline, so none is left running on a test thread that is about to end.
            Motion.AnimationsEnabled = () => false;
            SD.Rectangle vs = CaptureService.VirtualScreen;
            SelectorFreeze.WarmGrab = () => null;
            SelectorFreeze.DeferredGrab = () =>
            {
                release.Task.Wait(TimeSpan.FromSeconds(10));
                var frame = new SD.Bitmap(vs.Width, vs.Height);
                using (var g = SD.Graphics.FromImage(frame))
                    g.Clear(SD.Color.FromArgb(120, 140, 160));
                return frame;
            };
        }

        public void Dispose()
        {
            Motion.TrackHolders = false;
            Motion.AnimationsEnabled = _animations;
            SelectorFreeze.WarmGrab = _warm;
            SelectorFreeze.DeferredGrab = _deferred;
        }
    }

    private static WF.Form MenuStandIn()
    {
        SD.Rectangle vs = CaptureService.VirtualScreen;
        return new WF.Form
        {
            Text = "menu stand-in",
            StartPosition = WF.FormStartPosition.Manual,
            Bounds = new SD.Rectangle(vs.X + 40, vs.Y + 40, 240, 160),
            ShowInTaskbar = false,
        };
    }

    private static (WF.Form Selector, Func<Task<WF.DialogResult>> Open) CreateSelector(
        bool allInOne, bool parked, bool windowMode = false)
    {
        static Task<List<WindowInfo>> Windows() => Task.FromResult(new List<WindowInfo>());
        if (allInOne)
        {
            var selector = new FastAllInOneSelectorDialog(Windows, settings: null);
            if (parked)
            {
                FastAllInOneSelectorDialog.Return(selector);
                Assert.Same(selector, FastAllInOneSelectorDialog.Rent(Windows, settings: null));
            }
            return (selector, selector.ShowAsync);
        }

        var region = new FastRegionSelectorDialog(Windows, settings: null);
        if (parked)
        {
            region.Prewarm();
            FastRegionSelectorDialog.Return(region);
            Assert.Same(region, FastRegionSelectorDialog.Rent(Windows, settings: null));
        }
        var mode = windowMode ? FastRegionSelectorDialog.SelectorMode.Window : FastRegionSelectorDialog.SelectorMode.Area;
        return (region, () => region.ShowAsync(mode));
    }

    private static string Describe(IntPtr hwnd, WF.Form menu, WF.Form selector) =>
        hwnd == menu.Handle ? "menu stand-in"
        : hwnd == selector.Handle ? "selector"
        : hwnd == IntPtr.Zero ? "none"
        : $"0x{hwnd.ToInt64():X}";

    private static byte SurfaceAlpha(WF.Form selector)
    {
        Assert.True(GetLayeredWindowAttributes(selector.Handle, out _, out byte alpha, out uint flags));
        Assert.Equal(2u, flags & 2u); // LWA_ALPHA
        return alpha;
    }

    private static void Complete(WF.Form selector, WF.DialogResult result) =>
        selector.GetType()
            .GetMethod("Complete", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!
            .Invoke(selector, new object[] { result });

    private static bool Pump(Func<bool> done, int timeoutMs)
    {
        var clock = Stopwatch.StartNew();
        while (clock.ElapsedMilliseconds < timeoutMs)
        {
            WF.Application.DoEvents();
            if (done())
                return true;
            Thread.Sleep(10);
        }
        WF.Application.DoEvents();
        return done();
    }

    private static void RunSta(Action action)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception ex) { failure = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (failure is not null)
            throw new Xunit.Sdk.XunitException(failure.ToString());
    }

    [DllImport("user32.dll")] private static extern IntPtr GetActiveWindow();
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetLayeredWindowAttributes(IntPtr hwnd, out uint colorKey, out byte alpha, out uint flags);
}
