using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using Xunit;
using Xunit.Abstractions;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

// These tests time real monitor surfaces and temporarily replace the selector's
// frame and pointer providers. Run without concurrent UI fixtures in this host.
[CollectionDefinition("Capture benchmarks", DisableParallelization = true)]
public sealed class CaptureBenchmarkCollection { }

[Collection("Capture benchmarks")]
public class CaptureSpeedTests(ITestOutputHelper output)
{
    [Fact]
    public void DimMatchesTheOldBrushAcrossAllChannelsAndAnOddWidth()
    {
        using var frame = new Bitmap(270, 4, PixelFormat.Format32bppRgb);
        for (int x = 0; x < frame.Width; x++)
            frame.SetPixel(x, 2, Color.FromArgb(x & 255, 255 - (x & 255), x * 37 & 255));

        var source = new Rectangle(3, 1, 259, 3);
        using var expected = BrushDim(frame, source);
        using var actual = SelectorFreeze.DimSlice(frame, source);
        using var surface = new Bitmap(source.Width, source.Height, PixelFormat.Format32bppRgb);
        using (var g = Graphics.FromImage(surface))
            Assert.True(FastRegionSelectorDialog.TryPaintOpaque(g, actual));

        for (int y = 0; y < source.Height; y++)
            for (int x = 0; x < source.Width; x++)
            {
                int rgb = expected.GetPixel(x, y).ToArgb();
                Assert.Equal(rgb, actual.GetPixel(x, y).ToArgb());
                Assert.Equal(rgb, surface.GetPixel(x, y).ToArgb());
            }
    }

    [Fact]
    public Task FourKDimMedianBeatsBrushUnderLoad() =>
        IsolatedWpfTest.RunAsync<CaptureSpeedTests>(() =>
        {
            CheckFourKDimMedian();
            return Task.CompletedTask;
        });

    private void CheckFourKDimMedian()
    {
        var bounds = new Rectangle(0, 0, 3840, 2160);
        using var frame = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
        using (var g = Graphics.FromImage(frame))
            g.Clear(Color.CornflowerBlue);

        double before = Median(() => BrushDim(frame, bounds));
        double after = Median(() => SelectorFreeze.DimSlice(frame, bounds));
        output.WriteLine($"4K dim median: brush {before:F2} ms, parallel {after:F2} ms");
        Assert.True(after < before * 0.5, $"4K dim {after:F2} ms vs brush {before:F2} ms");
        Assert.True(after < 45, $"4K dim took {after:F2} ms");
    }

    [DllImport("user32.dll")]
    private static extern nint SetThreadDpiAwarenessContext(nint context);

    [Fact]
    public void FrozenReadyAreaEntranceOnWarmSurfaces()
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var priorDpi = SetThreadDpiAwarenessContext(-4); // PerMonitorV2, like WinShot.exe
            var original = SelectorFreeze.WarmGrab;
            var originalCursor = FastRegionSelectorDialog.CursorProvider;
            try
            {
                // Use the physical layout from the live log even if another test
                // primed WinForms' process-wide screen cache at a different DPI.
                Rectangle[] screens = [new(0, 0, 1920, 1200), new(7, -1080, 1920, 1080),
                    new(1927, -1091, 1920, 1080)];
                var desktop = screens.Aggregate(Rectangle.Union);
                output.WriteLine($"Area {desktop.Size} on {screens.Length} displays");
                FastRegionSelectorDialog.CursorProvider = () => new Point(720, 480);
                FastRegionSelectorDialog.WarmAreaEntrance();
                SelectorFreeze.WarmGrab = () =>
                {
                    var frame = new Bitmap(desktop.Width, desktop.Height, PixelFormat.Format32bppRgb);
                    using var graphics = Graphics.FromImage(frame);
                    graphics.Clear(Color.CornflowerBlue);
                    return frame;
                };
                static Task<List<WindowInfo>> Windows() => Task.FromResult(new List<WindowInfo>());
                using var selector = new FastRegionSelectorDialog(Windows, null);
                selector.MonitorsForRender = screens;
                selector.Prewarm();
                var times = new List<(double Dim, double Paint)>();
                var complete = typeof(FastRegionSelectorDialog).GetMethod("Complete",
                    System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!;
                for (int i = -2; i < 15; i++)
                {
                    var session = selector.ShowAsync(FastRegionSelectorDialog.SelectorMode.Area);
                    Assert.False(session.IsCompleted);
                    Assert.True(selector.HasFullSurfaceBackground);
                    double dim = selector.LastDimTime.TotalMilliseconds;
                    double paint = selector.LastPaintTime.TotalMilliseconds;
                    output.WriteLine($"Area {i}: dim {dim:F2} paint {paint:F2} ms");
                    if (i >= 0) times.Add((dim, paint));
                    complete.Invoke(selector, [WF.DialogResult.Cancel]);
                    FastRegionSelectorDialog.Return(selector);
                    Assert.Same(selector, FastRegionSelectorDialog.Rent(Windows, null));
                    WF.Application.DoEvents();
                }
                int middle = times.Count / 2;
                double median = times.Select(t => t.Dim + t.Paint).Order().ElementAt(middle);
                output.WriteLine($"Area medians: dim {times.Select(t => t.Dim).Order().ElementAt(middle):F2}, " +
                    $"paint {times.Select(t => t.Paint).Order().ElementAt(middle):F2}, combined {median:F2} ms");
                Assert.True(median < 25, $"Area dim + paint took {median:F2} ms");
            }
            catch (Exception ex) { failure = ex; }
            finally
            {
                SelectorFreeze.WarmGrab = original;
                FastRegionSelectorDialog.CursorProvider = originalCursor;
                SetThreadDpiAwarenessContext(priorDpi);
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (failure is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
    }

    private static Bitmap BrushDim(Bitmap frame, Rectangle source)
    {
        var bitmap = new Bitmap(source.Width, source.Height, PixelFormat.Format32bppRgb);
        using var g = Graphics.FromImage(bitmap);
        var target = new Rectangle(Point.Empty, source.Size);
        g.DrawImage(frame, target, source, GraphicsUnit.Pixel);
        using var brush = new SolidBrush(Color.FromArgb(SelectorChrome.LiveAlpha, Color.Black));
        g.FillRectangle(brush, target);
        return bitmap;
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ParallelTilesKeepOffsetsGapsAndLayerFlag(bool layered)
    {
        Rectangle bounds = new(-11, -5, 32, 19);
        Rectangle[] tiles = [new(-11, -5, 10, 13), new(-1, -3, 15, 17), new(14, 0, 7, 12)];
        Assert.True(CaptureService.CanCopyInParallel(tiles));
        Assert.False(CaptureService.CanCopyInParallel([tiles[0], tiles[0]]));
        static Color Pixel(int x, int y) => Color.FromArgb(123, x + 30, y + 20);
        using var frame = CaptureService.CaptureTiles(bounds, tiles, layered, (tile, include, ptr, stride) =>
        {
            Assert.Equal(layered, include);
            for (int y = 0; y < tile.Height; y++)
                for (int x = 0; x < tile.Width; x++)
                    Marshal.WriteInt32(ptr, y * stride + x * 4, Pixel(x + tile.X, y + tile.Y).ToArgb());
        });
        for (int y = bounds.Top; y < bounds.Bottom; y++)
            for (int x = bounds.Left; x < bounds.Right; x++)
            {
                var expected = tiles.Any(t => t.Contains(x, y)) ? Pixel(x, y) : Color.Black;
                Assert.Equal(expected.ToArgb(), frame.GetPixel(x - bounds.X, y - bounds.Y).ToArgb());
            }
    }

    [Fact]
    public void TimeNativeCaptureWithoutPersistingAnyPixels()
    {
        Rectangle bounds = CaptureService.VirtualScreen;
        output.WriteLine($"Desktop {bounds.Size}, {WF.Screen.AllScreens.Length} monitors");
        if (WF.Screen.AllScreens.Length > 1)
        {
            double before;
            try { before = Median(() => CaptureService.CaptureSingleBitBlt(bounds, true)); }
            catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode == 5)
            {
                output.WriteLine("Windows denies screen reads on this desktop. No native timings available.");
                return;
            }
            double after = Median(() => CaptureService.CaptureScreenRegionWithBitBlt(bounds, true));
            output.WriteLine($"Layered BitBlt median: single {before:F2} ms, tiled {after:F2} ms");
        }

        // Windows can deny duplication on a non-input desktop. Exercise the same
        // state transitions deterministically in CaptureFreshnessTests as well.
        CaptureService.WarmFreezeSource();
        if (!SpinWait.SpinUntil(() => !DesktopDuplicationCapture.IsTemporarilyUnavailable, 2000))
        {
            output.WriteLine("DXGI unavailable on this desktop, no warm timing.");
            return;
        }

        var reused = new List<Rectangle>();
        var grabs = new List<double>();
        var checks = new List<double>();
        var totals = new List<double>();
        for (int i = -1; i < 7; i++)
        {
            long start = Stopwatch.GetTimestamp();
            bool success = DesktopDuplicationCapture.TryCaptureWarm(bounds, out var frame, reused);
            long grabbed = Stopwatch.GetTimestamp();
            using var captured = frame;
            Assert.True(success);
            var stale = FreezeFrameCheck.FindStaleScreen(frame!, bounds, reused);
            long end = Stopwatch.GetTimestamp();
            Assert.False(DesktopDuplicationCapture.IsTemporarilyUnavailable);
            Assert.InRange(reused.Count, 0, WF.Screen.AllScreens.Length);
            if (i < 0)
                continue;
            grabs.Add(Stopwatch.GetElapsedTime(start, grabbed).TotalMilliseconds);
            checks.Add(Stopwatch.GetElapsedTime(grabbed, end).TotalMilliseconds);
            totals.Add(Stopwatch.GetElapsedTime(start, end).TotalMilliseconds);
            output.WriteLine($"DXGI {grabs[^1]:F2} ms, check {checks[^1]:F2} ms, " +
                $"reused {reused.Count}, stale {stale.HasValue}");
        }
        output.WriteLine($"Medians: DXGI {grabs.Order().ElementAt(3):F2} ms, " +
            $"check {checks.Order().ElementAt(3):F2} ms, combined {totals.Order().ElementAt(3):F2} ms");
    }

    private static double Median(Func<Bitmap> capture)
    {
        capture().Dispose();
        var samples = new double[7];
        for (int i = 0; i < samples.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            using var frame = capture();
            samples[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        }
        Array.Sort(samples);
        return samples[samples.Length / 2];
    }
}
