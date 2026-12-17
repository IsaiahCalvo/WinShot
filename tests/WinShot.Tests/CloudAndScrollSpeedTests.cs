using System.Diagnostics;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Windows;
using WinShot.Capture;
using WinShot.Editor;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

public class CloudAndScrollSpeedTests(ITestOutputHelper output)
{
    private static readonly Point[] Run = [new(10, 10), new(770, 92), new(820, 611),
        new(405, 213), new(65, 563), new(40, 210)];

    [Fact]
    public void SnapMatchesScalarRaysIncludingAlphaAndPartialBlocks()
    {
        using var image = new SD.Bitmap(79, 43);
        var rng = new Random(5237);
        for (int y = 0; y < image.Height; y++)
        for (int x = 0; x < image.Width; x++)
        {
            int delta = (x % 23 == 0 || y % 17 == 0) ? 95 : 6;
            int Channel() => 128 + rng.Next(-delta, delta + 1);
            image.SetPixel(x, y, SD.Color.FromArgb(Channel(), Channel(), Channel(), Channel()));
        }
        using var snap = EdgeSnap.Lock(image);
        foreach (bool perChannel in new[] { true, false })
        foreach (byte tolerance in new byte[] { 0, 10, 30, 95, 254, 255 })
        for (int i = 0; i < 150; i++)
        {
            var p = new SD.Point(rng.Next(-5, 84), rng.Next(-5, 48));
            int x = Math.Clamp(p.X, 1, snap.Width - 2), y = Math.Clamp(p.Y, 1, snap.Height - 2);
            uint origin = snap.PixelAt(x, y);
            bool Close(int a, int b) => EdgeSnap.PixelsClose(origin, snap.PixelAt(a, b), tolerance, perChannel);
            int l = x, r = x, t = y, b = y;
            while (l > 0 && Close(l - 1, y)) l--;
            while (r + 1 < snap.Width && Close(r + 1, y)) r++;
            while (t > 0 && Close(x, t - 1)) t--;
            while (b + 1 < snap.Height && Close(x, b + 1)) b++;
            Assert.Equal(SD.Rectangle.FromLTRB(l, t, r + 1, b + 1), snap.DetectEdges(p, tolerance, perChannel));
        }
    }

    [Fact]
    public void TileAndBothLiveReadsReturnTheSameRgb()
    {
        using var source = new SD.Bitmap(191, 141);
        var point = new SD.Point(151, 122);
        var monitor = new SD.Rectangle(0, 0, source.Width, source.Height);
        using var tile = new ScreenPixelTile();
        Assert.Null(tile.FirstPixel(point));
        Assert.True(tile.Prepare());
        foreach (var color in new[] { SD.Color.OrangeRed, SD.Color.DarkTurquoise, SD.Color.White })
        {
            WithMemoryScreen(tile, source, dc =>
            {
                Assert.True(SetPixelV(dc, point.X, point.Y, SD.ColorTranslator.ToWin32(color)));
                Assert.Equal(color.ToArgb(), tile.FirstPixel(point)?.ToArgb());
                Assert.Equal(color.ToArgb(), tile.Sample(point, monitor, 5)?.ToArgb());
                Assert.Equal(color.ToArgb(), tile.Sample(point, monitor, 0)?.ToArgb());
                Assert.Equal(color.ToArgb(), tile.Confirm(point)?.ToArgb());
                Assert.True(tile.Bounds.IsEmpty);
            });
        }
    }

    [Fact]
    public void FixedBandsAndEveryStitchedPixelMatchOnBothAxes()
    {
        foreach (bool horizontal in new[] { false, true })
        {
            using var a = Frame(493, 451, 0, horizontal);
            using var b = Frame(493, 451, 64, horizontal);
            Assert.Equal(new FixedBands(96, 128), horizontal
                ? FixedRegionDetector.DetectHorizontal(a, b, 64)
                : FixedRegionDetector.DetectVertical(a, b, 64));
            using var stitched = horizontal ? ImageStitcher.AppendRight(a, b, 61) : ImageStitcher.AppendBelow(a, b, 61);
            var first = Pixels(a);
            var second = Pixels(b);
            var result = Pixels(stitched);
            int width = a.Width, height = a.Height, stride = stitched.Width;
            for (int y = 0; y < stitched.Height; y++)
            for (int x = 0; x < stride; x++)
            {
                int expected = x < width && y < height ? first[y * width + x]
                    : second[(horizontal ? y : y - 61) * width + (horizontal ? x - 61 : x)];
                if (result[y * stride + x] != expected)
                    Assert.Fail($"Pixel differs at {x}, {y}");
            }
        }
    }

    private static int[] Pixels(SD.Bitmap image)
    {
        var result = new int[image.Width * image.Height];
        var data = image.LockBits(new(0, 0, image.Width, image.Height), ImageLockMode.ReadOnly,
            PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < data.Height; y++)
                Marshal.Copy(data.Scan0 + data.Stride * y, result, y * data.Width, data.Width);
        }
        finally { image.UnlockBits(data); }
        return result;
    }

    [Fact]
    public void DistinctiveMatchesCountLeadingBlanksAndBreakTiesBySmallerOffset()
    {
        var current = new ulong[150];
        var previous = Enumerable.Repeat(99UL, 150).ToArray();
        current[20] = 1;
        current[110] = 2;
        Array.Copy(current, 0, previous, 31, 24);
        Array.Copy(current, 90, previous, 95, 24);
        Assert.Equal(5, ImageStitcher.FindScrollOffsetFromHashes(previous, current, 0, 0));
        previous[95] = 99;
        Assert.Equal(31, ImageStitcher.FindScrollOffsetFromHashes(previous, current, 0, 0));
        current[70] = 1;
        Assert.Equal(0, ImageStitcher.FindScrollOffsetFromHashes(previous, current, 0, 0));
    }

    [Fact]
    public void HashesKeepTheExactByteOrderAndMargins()
    {
        using var frame = Frame(733, 501, 0);
        var pixels = Pixels(frame);
        int w = frame.Width, h = frame.Height;
        ulong Reference(int start, int step, int length)
        {
            ulong hash = ImageStitcher.FnvOffsetBasis;
            int margin = FrameSignature.SideMargin(length);
            for (int i = margin; i < length - margin; i++)
            {
                int pixel = pixels[start + i * step];
                for (int n = 0; n < 32; n += 8)
                    hash = (hash ^ (byte)(pixel >> n)) * ImageStitcher.FnvPrime;
            }
            return hash;
        }
        Assert.Equal(Enumerable.Range(0, h).Select(y => Reference(y * w, 1, w)), ImageStitcher.ComputeRowHashes(frame));
        Assert.Equal(Enumerable.Range(0, w).Select(x => Reference(x, w, h)), ImageStitcher.ComputeColumnHashes(frame));
    }

    [Fact]
    public void GlowReusePreservesCurvesAndTracksStrokeChanges()
    {
        var cloud = CloudPath.ForPolygon(Run);
        var first = CloudPath.HoverGlowRing(cloud, 3);
        Assert.Same(first, CloudPath.HoverGlowRing(cloud, 3));
        Assert.NotEqual(first.Bounds, CloudPath.HoverGlowRing(cloud, 6).Bounds);
        Assert.Equal(first.ToString(), CloudPath.HoverGlowRing(cloud.Clone(), 3).ToString());
        Assert.Equal(first.Bounds, CloudPath.HoverGlowRing(cloud, 3).Bounds);
    }

    // Run the same Release test on both builds. Set WINSHOT_SPEED_OUTPUT to a fresh
    // JSON path each time and WINSHOT_SPEED_BEFORE to the first path for comparison.
    // Shared CI machines shouldn't fail correctness tests on a scheduling delay.
    [Fact]
    public void CompareMedianMilliseconds()
    {
        if (Environment.GetEnvironmentVariable("WINSHOT_SPEED_OUTPUT") is not { Length: > 0 } path)
            return;
        var results = new Dictionary<string, double>();
        var baseline = Environment.GetEnvironmentVariable("WINSHOT_SPEED_BEFORE") is { Length: > 0 } before
            ? JsonSerializer.Deserialize<Dictionary<string, double>>(File.ReadAllText(before)) : null;

        void Time(string name, int batch, Action action)
        {
            for (int i = 0; i < 3; i++) action();
            double[] times = new double[11];
            for (int trial = 0; trial < times.Length; trial++)
            {
                long start = Stopwatch.GetTimestamp();
                for (int j = 0; j < batch; j++) action();
                times[trial] = Stopwatch.GetElapsedTime(start).TotalMilliseconds / batch;
            }
            Array.Sort(times);
            double ms = times[times.Length / 2];
            results.Add(name, ms);
            if (baseline != null && baseline.TryGetValue(name, out double original))
                output.WriteLine($"{name} {original:F6} -> {ms:F6} ms ({original / ms:F2}x)");
        }

        int step = 0;
        Rect NextBox() => new(0, 0, 950 + (step++ % 80), 620);
        Time("Rectangle drag", 20, () => CloudPath.ForBox(AnnotationData.TypeRectangle, NextBox(), 2, false));
        Time("Ellipse drag", 12, () => CloudPath.ForBox(AnnotationData.TypeEllipse, NextBox(), 2, false));
        Time("Polyline", 20, () => RevisionCloud.Outline(CloudKind.Polyline, Run));
        var cloud = CloudPath.ForPolygon(Run);
        Time("Glow", 4, () => CloudPath.HoverGlowRing(cloud, 3));
        Time("Hit test", 30, () => cloud.FillContains(new Point(102, 104)));

        foreach (int w in new[] { 1920, 3840 })
        {
            using var blank = new SD.Bitmap(w, w * 9 / 16);
            using var snap = EdgeSnap.Lock(blank);
            Time($"Snap {w}", 300, () => snap.DetectEdges(new(w / 2 + step++ % 80, w / 4), 30));
        }

        using var a = Frame(1920, 1080, 0);
        using var b = Frame(1920, 1080, 64);
        using var copy = (SD.Bitmap)a.Clone();
        using var canvas = new SD.Bitmap(1920, 2160);
        Time("Fixed rows", 4, () => FixedRegionDetector.DetectVertical(a, b, 64));
        using var left = Frame(1920, 1080, 0, true);
        using var right = Frame(1920, 1080, 64, true);
        Time("Fixed columns", 4, () => FixedRegionDetector.DetectHorizontal(left, right, 64));
        Time("Same frame", 2, () => ImageStitcher.FramesIdentical(a, copy));
        Time("Find offset", 2, () => ImageStitcher.FindScrollOffset(a, b, 96, 128));
        Time("Column hashes", 3, () => ImageStitcher.ComputeColumnHashes(a));
        ulong[] first = Enumerable.Range(0, 1080).Select(i => (ulong)i).ToArray();
        ulong[] next = first.Select(v => v + 64).ToArray();
        Time("Offset from hashes", 10, () => ImageStitcher.FindScrollOffsetFromHashes(first, next, 0, 0));
        Time("Copy rows", 20, () => ImageStitcher.CopyRowsInto(a, 600, 480, canvas, 1111));
        Time("Copy columns", 20, () => ImageStitcher.CopyColumnsInto(a, 900, 320, canvas, 200));
        Time("Append", 3, () => ImageStitcher.AppendBelow(a, b, 480).Dispose());

        using var tile = new ScreenPixelTile();
        Assert.True(tile.Prepare());
        var p = new SD.Point(10, 10);
        WithMemoryScreen(tile, a, dc =>
        {
            Assert.True(SetPixelV(dc, p.X, p.Y, SD.ColorTranslator.ToWin32(SD.Color.OrangeRed)));
            Assert.True(tile.FirstPixel(p).HasValue, "First pixel read failed");
            Assert.True(tile.Confirm(p).HasValue, "Confirmation read failed");
            Time("First pixel", 200, () => tile.FirstPixel(p));
            Time("Confirm", 200, () => tile.Confirm(p));
            var monitor = new SD.Rectangle(0, 0, 1920, 1080);
            Assert.True(tile.Sample(p, monitor, 0).HasValue);
            Time("Tile sample", 50000, () => tile.Sample(new(10 + step++ % 60, 10), monitor, 0));
        });
        File.WriteAllText(path, JsonSerializer.Serialize(results, new JsonSerializerOptions { WriteIndented = true }));
        if (baseline != null)
        {
            foreach (string name in new[] { "Snap 1920", "Snap 3840", "Fixed rows", "Fixed columns",
                         "Same frame", "Offset from hashes", "Glow" })
                Assert.True(results[name] < baseline[name], $"{name} did not improve over the supplied baseline.");
        }
    }

    // A hidden desktop has no readable DWM surface. Use a deterministic GDI
    // source so both production paths actually read pixels on the test runner.
    [DllImport("gdi32.dll")]
    private static extern bool SetPixelV(IntPtr dc, int x, int y, int color);

    private static void WithMemoryScreen(ScreenPixelTile tile, SD.Bitmap source, Action<IntPtr> check)
    {
        var field = typeof(ScreenPixelTile).GetField("_screen",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!;
        var original = field.GetValue(tile);
        using var graphics = SD.Graphics.FromImage(source);
        var dc = graphics.GetHdc();
        try
        {
            field.SetValue(tile, dc);
            check(dc);
        }
        finally
        {
            field.SetValue(tile, original);
            graphics.ReleaseHdc(dc);
        }
    }

    private static SD.Bitmap Frame(int width, int height, int shift, bool horizontal = false)
    {
        var image = new SD.Bitmap(width, height, PixelFormat.Format32bppArgb);
        var data = image.LockBits(new(0, 0, width, height), ImageLockMode.WriteOnly, image.PixelFormat);
        try
        {
            int[] row = new int[width];
            for (int y = 0; y < height; y++)
            {
                for (int x = 0; x < width; x++)
                {
                    int i = horizontal ? x : y;
                    int length = horizontal ? width : height;
                    int axis = i < 96 || i >= length - 128 ? i + 10000 : i + shift;
                    uint v = unchecked((uint)(axis * 374761393 + (horizontal ? y : x) * 668265263));
                    row[x] = unchecked((int)((v ^ (v >> 13)) * 1274126177u));
                }
                Marshal.Copy(row, 0, data.Scan0 + data.Stride * y, width);
            }
        }
        finally { image.UnlockBits(data); }
        return image;
    }
}
