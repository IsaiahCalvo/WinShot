using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Recording;
using Xunit;
using Xunit.Abstractions;
using static WinShot.Core.NativeDxgi;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("Capture benchmarks")]
public class GpuSelectorPerformanceTests(ITestOutputHelper output)
{
    // Same offsets as CaptureSpeedTests, translated seven pixels to exercise negative X.
    private static readonly Rectangle[] Screens =
        [new(-7, 0, 1920, 1200), new(0, -1080, 1920, 1080), new(1920, -1091, 1920, 1080)];
    private static readonly Rectangle Desktop = Screens.Aggregate(Rectangle.Union);
    private static readonly Rectangle Small = new(150, 120, 400, 400);

    private static double Median(IEnumerable<double> samples)
    {
        var sorted = samples.Order().ToArray();
        return (sorted[4] + sorted[5]) / 2;
    }

    // Upload the pattern once, outside the measured path. Every timed GPU
    // freeze copies actual device textures, just as a new DXGI image does.
    private sealed class Scene : IDisposable
    {
        internal nint Device, Context;
        internal readonly nint[] Sources = new nint[Screens.Length];
        private readonly GpuDesktopSnapshot.Frame[] _cache = Screens.Select(_ => new GpuDesktopSnapshot.Frame()).ToArray();
        private readonly StagingTexture[] _staging = new StagingTexture[Screens.Length];

        internal Scene()
        {
            CreateDevice(0, out Device, out Context);
            try
            {
                for (int i = 0; i < Screens.Length; i++)
                {
                    var r = Screens[i];
                    Sources[i] = ShaderTexture(Device, r.Width, r.Height);
                    _staging[i] = new StagingTexture(Device, (uint)r.Width, (uint)r.Height, Bgra);
                    int[] pixels = new int[r.Width * r.Height];
                    for (int y = 0; y < r.Height; y++)
                        for (int x = 0; x < r.Width; x++)
                            pixels[y * r.Width + x] = unchecked((int)0xff000000) |
                                ((i * 53 + y + x) & 255) << 16 | (x & 255) << 8 | (y & 255);
                    var pin = GCHandle.Alloc(pixels, GCHandleType.Pinned);
                    try { UploadPixels(Context, Sources[i], pin.AddrOfPinnedObject(), (uint)r.Width * 4); }
                    finally { pin.Free(); }
                }
            }
            catch { Dispose(); throw; }
        }

        internal GpuDesktopSnapshot Freeze()
        {
            var snapshot = new GpuDesktopSnapshot();
            try
            {
                for (int i = 0; i < Screens.Length; i++)
                {
                    var r = Screens[i];
                    _cache[i].Copy(Device, Context, r, Sources[i]);
                    snapshot.Add(r, this, Device, Context, _cache[i].Texture, _cache[i]);
                }
                return snapshot;
            }
            catch { snapshot.Dispose(); throw; }
        }

        internal Bitmap Cpu()
        {
            for (int i = 0; i < Screens.Length; i++)
                CopyResource(Context, _staging[i].Pointer, Sources[i]);
            var frame = new Bitmap(Desktop.Width, Desktop.Height, PixelFormat.Format32bppRgb);
            var data = frame.LockBits(new Rectangle(Point.Empty, frame.Size), ImageLockMode.WriteOnly, frame.PixelFormat);
            try
            {
                Parallel.For(0, Screens.Length, i =>
                {
                    MappedSubresource mapped;
                    lock (this) mapped = Map(Context, _staging[i].Pointer);
                    try
                    {
                        DesktopDuplicationCapture.CopyMappedRows(mapped.DataPointer, (int)mapped.RowPitch,
                            data, Desktop, Screens[i], Screens[i]);
                    }
                    finally { lock (this) Unmap(Context, _staging[i].Pointer); }
                });
            }
            finally { frame.UnlockBits(data); }
            return frame;
        }

        public void Dispose()
        {
            for (int i = 0; i < Screens.Length; i++)
            {
                _cache[i].Dispose();
                _staging[i].Dispose();
                ReleaseCom(ref Sources[i]);
            }
            ReleaseCom(ref Context);
            Assert.Equal(0u, ReleaseCom(ref Device));
        }
    }

    private static Bitmap Crop(Bitmap frame, Rectangle r)
    {
        r.Offset(-Desktop.X, -Desktop.Y);
        var result = new Bitmap(r.Width, r.Height);
        using var g = Graphics.FromImage(result);
        g.DrawImage(frame, new Rectangle(Point.Empty, r.Size), r, GraphicsUnit.Pixel);
        return result;
    }

    private static void SamePixels(Bitmap expected, Bitmap actual)
    {
        Assert.Equal(expected.Size, actual.Size);
        Rectangle area = new(Point.Empty, expected.Size);
        var a = expected.LockBits(area, ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        var b = actual.LockBits(area, ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try
        {
            var left = new int[area.Width];
            var right = new int[area.Width];
            for (int y = 0; y < area.Height; y++)
            {
                Marshal.Copy(a.Scan0 + y * a.Stride, left, 0, area.Width);
                Marshal.Copy(b.Scan0 + y * b.Stride, right, 0, area.Width);
                for (int x = 0; x < area.Width; x++)
                    if (((left[x] ^ right[x]) & 0xffffff) != 0)
                        Assert.Fail($"Pixel {x},{y} differs: {left[x]:X8} vs {right[x]:X8}");
            }
        }
        finally { expected.UnlockBits(a); actual.UnlockBits(b); }
    }

    [Fact]
    public void ScrollingPaneShaderKeepsCornersDimAndEdgesInsideThePane()
    {
        using var scene = new Scene();
        using var snapshot = scene.Freeze();
        var plane = snapshot[Screens[0]];
        using var surface = new GpuSelectorSurface(plane, 0);
        using var rendered = new GpuDesktopSnapshot();
        rendered.Add(Screens[0], scene, scene.Device, scene.Context, surface.Output);
        surface.Render(plane, default);
        using var dim = rendered.ReadBackCrop(Screens[0]);
        foreach (int radius in new[] { 8, 10, 12, 16 })
        {
            surface.Render(plane, Small, borderAlpha: 255, cornerRadius: radius);
            using var pixels = rendered.ReadBackCrop(Screens[0]);
            foreach (int x in new[] { Small.Left, Small.Right - 1 })
                foreach (int y in new[] { Small.Top, Small.Bottom - 1 })
                    Assert.Equal(dim.GetPixel(x, y), pixels.GetPixel(x, y));
            Assert.Equal(ThemePalette.Accent.ToArgb(), pixels.GetPixel(Small.Left + 30, Small.Top).ToArgb());
            Assert.Equal(dim.GetPixel(Small.Left, Small.Bottom), pixels.GetPixel(Small.Left, Small.Bottom));
        }
    }

    [Fact]
    public void PhysicalCropsAndShaderMatchCpu()
    {
        using var scene = new Scene();
        using var reference = scene.Cpu();
        using var snapshot = scene.Freeze();
        Assert.Equal(new Size(3847, 2291), Desktop.Size);
        Assert.Equal(0L, snapshot.ReadbackBytes);
        foreach (Rectangle r in new Rectangle[] { Small, Screens[1], new(-7, 200, 400, 400),
            new(1800, -500, 400, 400), new(1750, -150, 500, 350), new(100, -600, 64, 64) })
        {
            using var expected = Crop(reference, r);
            using var actual = snapshot.ReadBackCrop(r);
            SamePixels(expected, actual);
        }

        var plane = snapshot[Screens[0]];
        using var surface = new GpuSelectorSurface(plane, 0);
        surface.Render(plane, Small, new Rectangle(5, 5, 24, 24), g => g.FillRectangle(Brushes.Blue, 5, 5, 24, 24));
        using var rendered = new GpuDesktopSnapshot();
        rendered.Add(Screens[0], scene, scene.Device, scene.Context, surface.Output);
        using var pixels = rendered.ReadBackCrop(Screens[0]);
        using var dim = SelectorFreeze.DimSlice(reference, new Rectangle(0, -Desktop.Y, 1920, 1200));
        using (var g = Graphics.FromImage(dim))
        {
            var screenCrop = Small;
            screenCrop.Offset(Screens[0].Location);
            using var cutout = Crop(reference, screenCrop);
            g.DrawImageUnscaled(cutout, Small.Location);
            g.FillRectangle(Brushes.Blue, 5, 5, 24, 24);
        }
        SamePixels(dim, pixels);
        surface.Render(plane, default);
        using var plain = rendered.ReadBackCrop(Screens[0]);
        using var expectedDim = SelectorFreeze.DimSlice(reference, new Rectangle(0, -Desktop.Y, 1920, 1200));
        SamePixels(expectedDim, plain);

        // Deliberately cross the vertical seam. The shared edge stays bright
        // while all four outside edges stay inside the requested rectangle.
        Rectangle span = new(1880, -700, 90, 80);
        using var left = new GpuSelectorSurface(snapshot[Screens[1]], 0);
        using var right = new GpuSelectorSurface(snapshot[Screens[2]], 0);
        using var joined = new GpuDesktopSnapshot();
        foreach (int i in new[] { 1, 2 })
        {
            var local = span;
            local.Offset(-Screens[i].X, -Screens[i].Y);
            var pane = i == 1 ? left : right;
            pane.Render(snapshot[Screens[i]], local, borderAlpha: 255);
            joined.Add(Screens[i], scene, scene.Device, scene.Context, pane.Output);
        }
        using var stitched = joined.ReadBackCrop(span);
        using var correct = Crop(reference, span);
        using (var g = Graphics.FromImage(correct))
        using (var pen = new Pen(ThemePalette.Accent))
            g.DrawRectangle(pen, 0, 0, span.Width - 1, span.Height - 1);
        SamePixels(correct, stitched);
    }

    [Fact]
    public void CacheNeverOverwritesAnOpenSelection()
    {
        using var scene = new Scene();
        using var first = scene.Freeze();
        using var next = scene.Freeze();
        Assert.NotEqual(first[Screens[0]].Texture, next[Screens[0]].Texture);
        nint reusable = next[Screens[0]].Texture;
        first.Dispose();
        next.Dispose();
        using var third = scene.Freeze();
        Assert.Equal(reusable, third[Screens[0]].Texture);
    }

    [Fact]
    public void WarmReadbackAndDimming()
    {
        using var scene = new Scene();
        using var initial = scene.Freeze();
        var surfaces = Screens.Select(r => new GpuSelectorSurface(initial[r], 0)).ToArray();
        initial.Dispose();
        try
        {
            foreach (var crop in new[] { Small, Screens[1] })
            {
                List<double> cpu = [], gpu = [], read = [], submit = [], cpuRead = [], setup = [];
                long baseline = 0, bytes = 0;
                for (int i = -3; i < 10; i++)
                {
                    var timer = Stopwatch.StartNew();
                    using (var frame = scene.Cpu())
                    {
                        var dim = new Dictionary<Rectangle, Bitmap>();
                        FastRegionSelectorDialog.PrepareSlices(frame, Desktop, Screens, dim);
                        var preCrop = timer.Elapsed;
                        using var result = Crop(frame, crop);
                        var complete = timer.Elapsed;
                        if (i >= 0)
                        {
                            cpu.Add(complete.TotalMilliseconds);
                            cpuRead.Add((complete - preCrop).TotalMilliseconds);
                        }
                        baseline = 4L * (frame.Width * frame.Height + dim.Values.Sum(b => b.Width * b.Height));
                        foreach (var image in dim.Values) FastRegionSelectorDialog.DisposeSlice(image);
                    }
                    timer.Restart();
                    using var snapshot = scene.Freeze();
                    var start = timer.Elapsed;
                    for (int j = 0; j < Screens.Length; j++) surfaces[j].Render(snapshot[Screens[j]], default);
                    var prepared = timer.Elapsed;
                    Assert.Equal(0L, snapshot.ReadbackBytes);
                    using var shot = snapshot.ReadBackCrop(crop);
                    var end = timer.Elapsed;
                    bytes = snapshot.ReadbackBytes;
                    if (i < 0) continue;
                    setup.Add(prepared.TotalMilliseconds);
                    gpu.Add(end.TotalMilliseconds);
                    read.Add((end - prepared).TotalMilliseconds);
                    submit.Add((prepared - start).TotalMilliseconds);
                }
                Assert.Equal(crop.Width * crop.Height * 4L, bytes);
                if (crop == Small) Assert.True(baseline >= 40 * bytes);
                output.WriteLine($"{crop.Size} CPU pixel storage {baseline} B + crop, GPU readback {bytes} B, " +
                    $"CPU total {Median(cpu):F3}, CPU crop {Median(cpuRead):F3}, GPU total {Median(gpu):F3}, " +
                    $"GPU prep {Median(setup):F3}, draw submission {Median(submit):F3}, " +
                    $"read incl. GPU wait {Median(read):F3} ms (10 warm medians)");
            }
        }
        finally { foreach (var surface in surfaces) surface.Dispose(); }
    }

    // Timestamp queries measure execution on the adapter independently of
    // CPU submission, Present, and the blocking crop map.
    [Fact]
    public void GpuDimmingTime()
    {
        using var scene = new Scene();
        using var snapshot = scene.Freeze();
        var surfaces = new List<GpuSelectorSurface>();
        nint disjoint = 0, begin = 0, end = 0;
        var create = Slot<CreateQuery>(scene.Device, 24);
        var start = Slot<QueryCommand>(scene.Context, 27);
        var finish = Slot<QueryCommand>(scene.Context, 28);
        var read = Slot<GetData>(scene.Context, 29);
        try
        {
            foreach (var r in Screens) surfaces.Add(new(snapshot[r], 0));
            Marshal.ThrowExceptionForHR(create(scene.Device, [3, 0], out disjoint));
            Marshal.ThrowExceptionForHR(create(scene.Device, [2, 0], out begin));
            Marshal.ThrowExceptionForHR(create(scene.Device, [2, 0], out end));
            List<double> samples = [];
            for (int i = -5; i < 10; i++)
            {
                start(scene.Context, disjoint);
                finish(scene.Context, begin);
                for (int j = 0; j < Screens.Length; j++) surfaces[j].Render(snapshot[Screens[j]], default);
                finish(scene.Context, end);
                finish(scene.Context, disjoint);
                var frequency = Result(disjoint, 16);
                Assert.Equal(0, frequency.Invalid);
                var ticks = Result(end, 8).Ticks - Result(begin, 8).Ticks;
                if (i >= 0) samples.Add(ticks * 1000d / frequency.Ticks);
            }
            output.WriteLine($"Three-monitor GPU draw interval {Median(samples):F3} ms, " +
                $"mean per pane {Median(samples) / Screens.Length:F3} ms (median of 10 warm runs)");
        }
        finally
        {
            ReleaseCom(ref end);
            ReleaseCom(ref begin);
            ReleaseCom(ref disjoint);
            foreach (var surface in surfaces) surface.Dispose();
        }

        QueryResult Result(nint query, uint bytes)
        {
            var timer = Stopwatch.StartNew();
            while (timer.ElapsedMilliseconds < 3000)
            {
                int hr = read(scene.Context, query, out QueryResult result, bytes, 0);
                Marshal.ThrowExceptionForHR(hr);
                if (hr == 0) return result;
                Thread.Yield();
            }
            throw new TimeoutException("GPU timestamp did not complete.");
        }
    }

    private static T Slot<T>(nint owner, int index) where T : Delegate =>
        Marshal.GetDelegateForFunctionPointer<T>(Marshal.ReadIntPtr(Marshal.ReadIntPtr(owner), index * IntPtr.Size));

    [StructLayout(LayoutKind.Sequential)]
    private struct QueryResult { internal long Ticks; internal int Invalid; }
    private delegate int CreateQuery(nint device, uint[] desc, out nint query);
    private delegate void QueryCommand(nint context, nint query);
    private delegate int GetData(nint context, nint query, out QueryResult result, uint bytes, uint flags);

    [DllImport("user32.dll")] private static extern uint GetGuiResources(nint process, uint flags);

    [Fact]
    public void HiddenSelectorConfirmsPhysicalPixelsAndReusesLoupeTile()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        using var scene = new Scene();
        var grab = SelectorFreeze.GpuGrab;
        var cursor = FastRegionSelectorDialog.CursorProvider;
        var scale = RecordingMonitorDpi.ScaleSource;
        try
        {
            GpuDesktopSnapshot? frame = null;
            SelectorFreeze.GpuGrab = () => frame = scene.Freeze();
            FastRegionSelectorDialog.CursorProvider = () => new Point(155, 196);
            RecordingMonitorDpi.ScaleSource = _ => 1;
            var settings = new SettingsService();
            settings.Current.ShowCrosshair = false;
            settings.Current.ShowMagnifier = settings.Current.FreezeScreen = true;
            settings.Current.SelectorHintSessions = SelectorHint.SessionsShown;
            using var dialog = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), settings)
                { MonitorsForRender = [.. Screens, Screens[1]] };
            var session = dialog.ShowAsync();
            Assert.False(session.IsFaulted, session.Exception?.ToString());
            Assert.True(dialog.UsesGpu);
            Assert.Equal(16384L, frame!.ReadbackBytes);
            dialog.Refresh();
            Assert.Equal(16384L, frame.ReadbackBytes);
            Rectangle span = new(1800, -500, 400, 400);
            var relative = span;
            relative.Offset(-Desktop.X, -Desktop.Y);
            typeof(FastRegionSelectorDialog).GetMethod("Confirm", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(dialog, [relative, IntPtr.Zero]);
            using var shot = dialog.TakeCapturedRegion();
            Assert.NotNull(shot);
            Assert.Equal(16384L + 640000L, frame.ReadbackBytes);
            using var reference = scene.Cpu();
            using var expected = Crop(reference, span);
            SamePixels(expected, shot);
            Assert.Null(dialog.TakeCapturedRegion());
        }
        finally
        {
            SelectorFreeze.GpuGrab = grab;
            FastRegionSelectorDialog.CursorProvider = cursor;
            RecordingMonitorDpi.ScaleSource = scale;
        }
    }

    [Fact]
    public void AllInOneOpenAndCropUsesOnlyTheSelectedGpuPixels()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        using var scene = new Scene();
        var oldGpuGrab = SelectorFreeze.GpuGrab;
        var oldWarmGrab = SelectorFreeze.WarmGrab;
        var oldCursor = FastAllInOneSelectorDialog.CursorProvider;
        Func<Task<List<WindowInfo>>> windows = () => Task.FromResult(new List<WindowInfo>());
        var settings = new SettingsService();
        settings.Current.FreezeScreen = true;
        settings.Current.ShowMagnifier = settings.Current.ShowCrosshair = false;
        var span = new Rectangle(1800, -500, 400, 400);
        var relative = span;
        relative.Offset(-Desktop.X, -Desktop.Y);
        using var reference = scene.Cpu();
        using var expected = Crop(reference, span);
        var type = typeof(FastAllInOneSelectorDialog);
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var reset = type.GetMethod("ResetForUse", flags)!;
        var confirm = type.GetMethod("Confirm", flags)!;
        var cropFrozen = type.GetMethod("CropFrozen", flags)!;
        GpuDesktopSnapshot? snapshot = null;
        try
        {
            FastAllInOneSelectorDialog.CursorProvider = () => new Point(310, 225);
            foreach (bool gpu in new[] { false, true })
            {
                SelectorFreeze.WarmGrab = gpu ? CaptureService.TryCaptureFreezeFrameWarm : scene.Cpu;
                SelectorFreeze.GpuGrab = () => snapshot = scene.Freeze();
                using var dialog = new FastAllInOneSelectorDialog(windows, settings) { MonitorsForRender = Screens };
                List<double> open = [], crop = [];
                for (int i = -3; i < 10; i++)
                {
                    reset.Invoke(dialog, [windows, settings]);
                    var timer = Stopwatch.StartNew();
                    var completion = dialog.ShowAsync();
                    double opened = timer.Elapsed.TotalMilliseconds;
                    Assert.False(completion.IsFaulted, completion.Exception?.ToString());
                    Assert.Equal(gpu, dialog.UsesGpu);
                    if (gpu) Assert.Equal(0, snapshot!.ReadbackBytes);

                    timer.Restart();
                    using var result = (Bitmap?)cropFrozen.Invoke(dialog, [relative]);
                    double cropped = timer.Elapsed.TotalMilliseconds;
                    Assert.NotNull(result);
                    SamePixels(expected, result);
                    if (gpu) Assert.Equal(640_000, snapshot!.ReadbackBytes);

                    confirm.Invoke(dialog, [relative, IntPtr.Zero]);
                    using var confirmed = dialog.TakeCapturedRegion();
                    Assert.NotNull(confirmed);
                    SamePixels(expected, confirmed);
                    Assert.False(dialog.UsesGpu);
                    Assert.Null(dialog.TakeCapturedRegion());
                    WF.Application.DoEvents();
                    Assert.True(completion.IsCompletedSuccessfully);
                    Assert.Equal(WF.DialogResult.OK, dialog.DialogResult);
                    if (i < 0) continue;
                    open.Add(opened);
                    crop.Add(cropped);
                }
                output.WriteLine($"All-in-One hidden {(gpu ? "GPU" : "CPU")} open {Median(open):F3} ms, " +
                    $"crop {Median(crop):F3} ms (10 warm three-monitor samples)");
            }
        }
        finally
        {
            SelectorFreeze.WarmGrab = oldWarmGrab;
            SelectorFreeze.GpuGrab = oldGpuGrab;
            FastAllInOneSelectorDialog.CursorProvider = oldCursor;
        }
    }

    [Fact]
    public void AllInOneReturnsToLiveWhenTheFrozenGpuFrameIsLost()
    {
        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        using var scene = new Scene();
        var oldGrab = SelectorFreeze.GpuGrab;
        var oldCursor = FastAllInOneSelectorDialog.CursorProvider;
        GpuDesktopSnapshot? snapshot = null;
        try
        {
            SelectorFreeze.GpuGrab = () => snapshot = scene.Freeze();
            FastAllInOneSelectorDialog.CursorProvider = () => new Point(310, 225);
            var settings = new SettingsService();
            settings.Current.FreezeScreen = true;
            settings.Current.ShowMagnifier = true;
            settings.Current.ShowCrosshair = false;
            using var dialog = new FastAllInOneSelectorDialog(
                () => Task.FromResult(new List<WindowInfo>()), settings) { MonitorsForRender = Screens };
            var session = dialog.ShowAsync();
            Assert.False(session.IsFaulted, session.Exception?.ToString());
            Assert.True(dialog.UsesGpu);
            Assert.Equal(16_384, snapshot!.ReadbackBytes);
            dialog.Refresh();
            Assert.Equal(16_384, snapshot.ReadbackBytes);

            snapshot.Dispose();
            dialog.Refresh();
            Assert.False(dialog.UsesGpu);
            Assert.False(dialog.HasFullSurfaceBackground);

            dialog.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Escape));
            WF.Application.DoEvents();
            Assert.True(session.IsCompletedSuccessfully);
            Assert.Equal(WF.DialogResult.Cancel, dialog.DialogResult);
        }
        finally
        {
            SelectorFreeze.GpuGrab = oldGrab;
            FastAllInOneSelectorDialog.CursorProvider = oldCursor;
        }
    }

    [Fact]
    public Task HiddenWarmOpenAndResources() =>
        IsolatedWpfTest.RunAsync<GpuSelectorPerformanceTests>(() =>
        {
            CheckHiddenWarmOpenAndResources();
            return Task.CompletedTask;
        });

    private void CheckHiddenWarmOpenAndResources()
    {
        // The counters below cover the entire process. Sample in a fresh host so GUI
        // activity left by other tests cannot change the selector's measured counts.
        var oldGrab = SelectorFreeze.GpuGrab;
        var oldWarm = SelectorFreeze.WarmGrab;
        var oldCursor = FastRegionSelectorDialog.CursorProvider;
        var oldScale = RecordingMonitorDpi.ScaleSource;
        using var process = Process.GetCurrentProcess();
        using var scene = new Scene();
        var settings = new SettingsService();
        settings.Current.SelectorHintSessions = SelectorHint.SessionsShown;
        settings.Current.ShowMagnifier = settings.Current.ShowCrosshair = false;
        settings.Current.FreezeScreen = true;
        Func<Task<List<WindowInfo>>> provider = () => Task.FromResult(new List<WindowInfo>());
        var reset = typeof(FastRegionSelectorDialog).GetMethod("ResetForUse", BindingFlags.NonPublic | BindingFlags.Instance)!;
        try
        {
            SelectorFreeze.GpuGrab = scene.Freeze;
            FastRegionSelectorDialog.CursorProvider = () => new Point(310, 225);
            RecordingMonitorDpi.ScaleSource = r => r == Screens[0] ? 1.25 : r == Screens[1] ? 1.5 : 2;
            using var dialog = new FastRegionSelectorDialog(provider, settings) { MonitorsForRender = Screens };
            void Run(bool gpu)
            {
                SelectorFreeze.WarmGrab = gpu ? CaptureService.TryCaptureFreezeFrameWarm : scene.Cpu;
                List<double> open = [], setup = [], unpark = [], focus = [], paint = [];
                for (int i = -3; i < 10; i++)
                {
                    reset.Invoke(dialog, [provider, settings]);
                    var watch = Stopwatch.StartNew();
                    var done = dialog.ShowAsync();
                    watch.Stop();
                    Assert.False(done.IsFaulted, done.Exception?.ToString());
                    Assert.Equal(gpu, dialog.UsesGpu);
                    if (i >= 0)
                    {
                        open.Add(watch.Elapsed.TotalMilliseconds);
                        setup.Add(dialog.LastPaneTime.TotalMilliseconds);
                        unpark.Add(dialog.LastUnparkTime.TotalMilliseconds);
                        focus.Add(dialog.LastFocusTime.TotalMilliseconds);
                        paint.Add(dialog.LastPaintTime.TotalMilliseconds);
                    }
                    dialog.HandleKeyDown(new WF.KeyEventArgs(WF.Keys.Escape));
                    WF.Application.DoEvents();
                }
                output.WriteLine($"Hidden {(gpu ? "GPU" : "CPU")} open {Median(open):F3} ms setup {Median(setup):F3} " +
                    $"unpark {Median(unpark):F3} focus {Median(focus):F3} paint {Median(paint):F3} ms, occluded {dialog.OccludedPanes}");
            }
            Run(false);
            Run(true);
            var before = Counts();
            Run(true);
            Run(true);
            var after = Counts();
            output.WriteLine($"GDI/USER {before} -> {after}");
            Assert.True(after.Item1 <= before.Item1 && after.Item2 <= before.Item2);
        }
        finally
        {
            SelectorFreeze.GpuGrab = oldGrab;
            SelectorFreeze.WarmGrab = oldWarm;
            FastRegionSelectorDialog.CursorProvider = oldCursor;
            RecordingMonitorDpi.ScaleSource = oldScale;
        }

        (uint, uint) Counts()
        {
            var wait = Stopwatch.StartNew();
            do
            {
                WF.Application.DoEvents();
                if (Motion.Holders == 0)
                    break;
                Thread.Sleep(10);
            }
            while (wait.Elapsed < TimeSpan.FromSeconds(2));

            Assert.Equal(0, Motion.Holders);
            GC.Collect();
            GC.WaitForPendingFinalizers();
            WF.Application.DoEvents();
            return (GetGuiResources(process.Handle, 0), GetGuiResources(process.Handle, 1));
        }
    }
}
