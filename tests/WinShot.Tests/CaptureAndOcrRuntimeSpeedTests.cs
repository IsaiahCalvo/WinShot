using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Ocr;
using Xunit;
using Xunit.Abstractions;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("Capture benchmarks")]
public class CaptureAndOcrRuntimeSpeedTests(ITestOutputHelper output)
{
    private static MethodInfo Method(Type type, string name) =>
        type.GetMethod(name, BindingFlags.Static | BindingFlags.NonPublic)!;

    private static object Part(string name, params object[] args) =>
        Activator.CreateInstance(typeof(OcrService).GetNestedType(name, BindingFlags.NonPublic)!, args)!;

    private static readonly object White = Part("Rgb", (byte)255, (byte)255, (byte)255);

    private static double Median(Action action, int repeats = 1)
    {
        var times = new double[15];
        for (int i = -4; i < times.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            for (int j = 0; j < repeats; j++) action();
            if (i >= 0) times[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds / repeats;
        }
        Array.Sort(times);
        return times[times.Length / 2];
    }

    [Fact]
    public async Task OcrTimings()
    {
        using var page = new Bitmap(850, 540);
        using (var g = Graphics.FromImage(page))
        using (var font = new Font("Segoe UI", 32, GraphicsUnit.Pixel))
        using (var center = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center })
        {
            g.Clear(Color.White);
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;
            void Label(string text, int x, int y, float angle)
            {
                g.ResetTransform();
                g.TranslateTransform(x, y);
                g.RotateTransform(angle);
                g.DrawString(text, font, Brushes.Black, 0, 0, center);
            }
            Label("Main Lobby", 200, 76, 0);
            Label("West Hall", 750, 230, 90);
            Label("South Exit", 340, 345, -37);
        }

        object snapshot = Method(typeof(OcrService), "CaptureBgraSnapshot").Invoke(null, [page])!;
        var bounds = new Rectangle(0, 0, page.Width, page.Height);
        var block = Part("Block", bounds, new Rectangle[3], 32);
        var canvas = Method(typeof(OcrService), "Canvas").Invoke(null, [1100, 1100, White])!;
        void Time(string name, params object?[] args)
        {
            var method = Method(typeof(OcrService), name);
            output.WriteLine($"{name} {Median(() => method.Invoke(null, args)):F4} ms");
        }
        Time("FindBlocks", snapshot, White, false, false, false);
        Time("LocalContrast", snapshot);
        output.WriteLine("27 degrees at 1x, then 90 degrees at 1.2x");
        Time("Draw", canvas, snapshot, bounds, 550d, 550d, 27d, 1d, true);
        Time("Draw", canvas, snapshot, bounds, 550d, 550d, 90d, 1.2d, true);
        Time("HasStrokes", Method(typeof(OcrService), "Canvas").Invoke(null, [850, 540, White]));
        output.WriteLine("Sparse mixed page, then dense stripes (28,000 ink pixels)");
        Time("FindAngle", block, snapshot, White);
        var denseBounds = new Rectangle(0, 0, 200, 150);
        var dense = new byte[30000 * 4];
        for (int i = 0; i < 30000; i++)
            if (i / 200 % 15 == 0) Array.Fill(dense, (byte)255, 4 * i, 4);
        Time("FindAngle", Part("Block", denseBounds, new Rectangle[3], 15),
            Part("BgraSnapshot", dense, 200, 150), White);

        var times = new List<double>();
        for (int i = -2; i < 9; i++)
        {
            long start = Stopwatch.GetTimestamp();
            var result = await OcrService.ExtractAsync(page, false);
            if (i >= 0) times.Add(Stopwatch.GetElapsedTime(start).TotalMilliseconds);
            Assert.Equal(new[] { "Main Lobby", "South Exit", "West Hall" }, result.Lines.Order().ToArray());
        }
        output.WriteLine($"ExtractAsync {times.Order().ElementAt(4):F3} ms");
    }

    [Fact]
    public void ThinBaselinesAtEveryDegree()
    {
        const int size = 157;
        var method = Method(typeof(OcrService), "FindAngle");
        var bounds = new Rectangle(0, 0, size, size);
        var block = Part("Block", bounds, new Rectangle[3], 12);
        var pixels = new byte[size * size * 4];
        var image = Part("BgraSnapshot", pixels, size, size);
        for (int angle = 0; angle <= 180; angle++)
        {
            Array.Fill(pixels, (byte)255);
            double rad = angle * Math.PI / 180;
            for (int u = -70; u <= 70; u++)
            for (int v = -6; v <= 6; v += 12)
            {
                if (Math.Abs(u) % 13 < 2) continue;
                int x = 78 + (int)Math.Round(u * Math.Cos(rad) - v * Math.Sin(rad));
                int y = 78 + (int)Math.Round(u * Math.Sin(rad) + v * Math.Cos(rad));
                Array.Clear(pixels, 4 * (y * size + x), 3);
            }
            int actual = (int)method.Invoke(null, [block, image, White])!;
            Assert.True(Math.Abs(Math.IEEERemainder(angle - actual, 180)) <= 1,
                $"Expected {angle} degrees, got {actual}");
        }
    }

    [Fact]
    public void TiledContrastMatchesSortedReferenceIncludingPartialTiles()
    {
        const int width = 413, height = 311;
        var input = new byte[width * height * 4];
        new Random(53).NextBytes(input);
        var image = Part("BgraSnapshot", input, width, height);
        var result = Method(typeof(OcrService), "LocalContrast").Invoke(null, [image])!;
        var actual = (byte[])result.GetType().GetProperty("Pixels")!.GetValue(result)!;
        var expected = new byte[input.Length];
        var samples = new byte[25];
        var median = new byte[3];
        for (int top = 0; top < height; top += 24)
        for (int left = 0; left < width; left += 24)
        {
            int w = Math.Min(24, width - left), h = Math.Min(24, height - top);
            for (int channel = 0; channel < 3; channel++)
            {
                int n = 0;
                for (int y = 1; y < 10; y += 2)
                for (int x = 1; x < 10; x += 2)
                    samples[n++] = input[4 * ((top + h * y / 10) * width + left + w * x / 10) + channel];
                Array.Sort(samples);
                median[channel] = samples[12];
            }
            for (int y = top; y < top + h; y++)
            for (int x = left; x < left + w; x++)
            {
                int i = 4 * (y * width + x);
                int diff = 0;
                for (int c = 0; c < 3; c++) diff = Math.Max(diff, Math.Abs(input[i + c] - median[c]));
                expected[i] = expected[i + 1] = expected[i + 2] = (byte)Math.Clamp(279 - 2 * diff, 0, 255);
                expected[i + 3] = 255;
            }
        }
        Assert.Equal(expected, actual);
    }

    [Fact]
    public void ReadbackRespectsPitchClippingAndNegativeOrigins()
    {
        Rectangle screen = new(-9, -2, 7, 4), region = new(-7, -3, 8, 4);
        var source = Marshal.AllocHGlobal(4 * 40);
        var target = new BitmapData { Scan0 = Marshal.AllocHGlobal(4 * 36), Stride = 36 };
        try
        {
            for (int i = 0; i < 40; i++) Marshal.WriteInt32(source, 4 * i, i + 1);
            for (int i = 0; i < 36; i++) Marshal.WriteInt32(target.Scan0, 4 * i, -1);
            DesktopDuplicationCapture.CopyMappedRows(source, 40, target, region, screen,
                Rectangle.Intersect(screen, region));
            for (int i = 0; i < 36; i++)
            {
                int x = i % 9, y = i / 9;
                int expected = y > 0 && x < 5 ? (y - 1) * 10 + x + 3 : -1;
                Assert.Equal(expected, Marshal.ReadInt32(target.Scan0, 4 * i));
            }
        }
        finally { Marshal.FreeHGlobal(source); Marshal.FreeHGlobal(target.Scan0); }
    }

    [Theory]
    [InlineData(40, 20, false)]
    [InlineData(41, 3, false)]
    [InlineData(41, 4, true)]
    public void BandThresholdsAreStrictAndIgnoreAlpha(int change, int changed, bool stale)
    {
        using var frame = new Bitmap(80, 5, PixelFormat.Format32bppRgb);
        var bounds = new Rectangle(-80, -5, 80, 5);
        var pixels = Marshal.AllocHGlobal(4 * 80 * 4);
        try
        {
            for (int i = 0; i < 320; i++)
                Marshal.WriteInt32(pixels, i * 4, (255 << 24) | (i % 80 < 4 * changed ? change : 0));
            var result = FreezeFrameCheck.FindStaleBands(frame, bounds, [bounds], _ => (pixels, 320));
            Assert.Equal(stale, result.HasValue);
            if (stale) Assert.Equal(changed / 20.0, result!.Value.Share);
        }
        finally { Marshal.FreeHGlobal(pixels); }
    }

    [Fact]
    public void SnapOrderAndTimings()
    {
        var filter = Method(typeof(WindowEnumerator), "DropCoveredControls")
            .CreateDelegate<Func<List<SnapRect>, List<SnapRect>>>();
        var grid = Enumerable.Range(0, 500).Select(i =>
            new SnapRect(i, new Rectangle(i % 25 * 50 - 500, i / 25 * 30, 49, 29), false)).ToList();
        Assert.Equal(grid, filter(grid));
        output.WriteLine($"500 controls {Median(() => filter(grid), 20):F5} ms");
        var random = new Random(97);
        var mixed = Enumerable.Range(0, 500).Select(i => new SnapRect(i,
            new Rectangle(random.Next(-400, 400), random.Next(-300, 300), random.Next(1, 400),
                random.Next(1, 300)), i % 31 == 0)).ToList();
        var expected = new List<SnapRect>();
        foreach (var item in mixed)
            if (item.IsWindow || !expected.Any(k => k.Bounds.Contains(item.Bounds))) expected.Add(item);
        Assert.Equal(expected, filter(mixed));
    }

    [Fact]
    public void BandTiming()
    {
        Rectangle bounds = new(-1920, -1080, 5760, 1080);
        Rectangle[] screens = [new(-1920, -1080, 1920, 1080), new(0, -1080, 1920, 1080),
            new(1920, -1080, 1920, 1080)];
        using var frame = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
        using var live = new Bitmap(1920, 649, PixelFormat.Format32bppRgb);
        var data = live.LockBits(new Rectangle(Point.Empty, live.Size), ImageLockMode.ReadOnly, live.PixelFormat);
        try
        {
            (Rectangle Screen, double Share)? Check() => FreezeFrameCheck.FindStaleBands(frame, bounds,
                screens, _ => (data.Scan0, data.Stride));
            Assert.Null(Check());
            output.WriteLine($"3 bands comparison {Median(() => Check(), 100):F5} ms");
        }
        finally { live.UnlockBits(data); }
    }

    [Fact]
    public void ReadbackTimings()
    {
        using var source = new Bitmap(1920, 1080, PixelFormat.Format32bppRgb);
        using var target = new Bitmap(1920, 1080, PixelFormat.Format32bppRgb);
        var bounds = new Rectangle(Point.Empty, source.Size);
        source.SetPixel(1919, 1079, Color.Tomato);
        var src = source.LockBits(bounds, ImageLockMode.ReadOnly, source.PixelFormat);
        var dst = target.LockBits(bounds, ImageLockMode.WriteOnly, target.PixelFormat);
        try
        {
            void Copy()
            {
                DesktopDuplicationCapture.CopyMappedRows(src.Scan0, src.Stride, dst, bounds, bounds, bounds);
            }
            output.WriteLine($"1080p readback {Median(Copy):F4} ms");
        }
        finally { source.UnlockBits(src); target.UnlockBits(dst); }
        Assert.Equal(Color.Tomato.ToArgb(), target.GetPixel(1919, 1079).ToArgb());
    }

    [DllImport("user32.dll")]
    private static extern nint SetThreadDpiAwarenessContext(nint context);

    // Explicit timing-only probe. No desktop pixels, titles or handles leave this process.
    internal static void NativeTimings(Action<string> report)
    {
        var dispatcher = System.Windows.Threading.Dispatcher.FromThread(Thread.CurrentThread);
        var owned = dispatcher == null ? System.Windows.Threading.Dispatcher.CurrentDispatcher : null;
        var previous = SetThreadDpiAwarenessContext(-4);
        try
        {
            var screens = WF.Screen.AllScreens.Select(s => s.Bounds).ToArray();
            var bounds = screens.Aggregate(Rectangle.Union);
            report($"{screens.Length} screens {bounds.Size}, {WindowEnumerator.GetSnapRectangles().Count} rectangles");
            report($"Snap {Median(() => WindowEnumerator.GetSnapRectangles(), 8):F4} ms");
            report($"Titles {Median(() => WindowEnumerator.GetTopLevelWindows(), 8):F4} ms");
            var screen = screens.OrderByDescending(s => s.Width).ThenBy(s => s.Height).First();
            var rows = FreezeFrameCheck.RowFractions.Select(f =>
                new Rectangle(screen.Left, screen.Top + (int)(screen.Height * f), screen.Width, 1)).ToArray();
            var band = Rectangle.Union(rows[0], rows[^1]);
            report($"New DIB {band.Size} {Median(() => {
                using var temp = new CaptureService.ScreenDib(band.Width, band.Height);
                temp.Read(band, true);
            }):F3} ms");
            using var big = new CaptureService.ScreenDib(band.Width, band.Height);
            using var thin = new CaptureService.ScreenDib(band.Width, 1);
            report($"Reuse band {Median(() => big.Read(band, true)):F3} ms");
            report($"Reuse rows {Median(() => { foreach (var row in rows) thin.Read(row, true); }):F3} ms");
            var combined = screens.Select(s => new Rectangle(s.Left, s.Top + (int)(s.Height * .2),
                s.Width, (int)(s.Height * .8) - (int)(s.Height * .2) + 1)).Aggregate(Rectangle.Union);
            using var wide = new CaptureService.ScreenDib(combined.Width, combined.Height);
            report($"Combined band {Median(() => wide.Read(combined, true)):F3} ms");
            report($"Parallel bands {Median(() => Parallel.ForEach(screens, s => {
                var rect = new Rectangle(s.Left, s.Top + (int)(s.Height * .2), s.Width,
                    (int)(s.Height * .8) - (int)(s.Height * .2) + 1);
                using var temp = new CaptureService.ScreenDib(rect.Width, rect.Height);
                temp.Read(rect, true);
            })):F3} ms");
            DesktopDuplicationCapture.Warm(bounds);
            if (!SpinWait.SpinUntil(() => !DesktopDuplicationCapture.IsTemporarilyUnavailable, 5000))
            {
                report("DXGI unavailable");
                return;
            }
            var reused = new List<Rectangle>();
            Bitmap Grab()
            {
                if (!DesktopDuplicationCapture.TryCaptureWarm(bounds, out var frame, reused))
                    throw new InvalidOperationException("Warm capture unavailable");
                return frame!;
            }
            report($"Warm DXGI {Median(() => Grab().Dispose()):F3} ms");
            using var capture = Grab();
            report($"One reused {Median(() => FreezeFrameCheck.FindStaleScreen(capture, bounds, new[] { screen })):F3} ms");
            report($"All reused {Median(() => FreezeFrameCheck.FindStaleScreen(capture, bounds, screens)):F3} ms");
        }
        finally
        {
            DesktopDuplicationCapture.ReleaseResources();
            owned?.InvokeShutdown();
            SetThreadDpiAwarenessContext(previous);
        }
    }
}
