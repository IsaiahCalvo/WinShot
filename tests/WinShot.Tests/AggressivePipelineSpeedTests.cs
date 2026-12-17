using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Editor;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;
using SDPixel = System.Drawing.Imaging.PixelFormat;

namespace WinShot.Tests;

[Collection("Runtime speed")]
public class AggressivePipelineSpeedTests(ITestOutputHelper output)
{
    [Fact]
    public void AFirstPaintJustBeforeTheNoMovementLimitCanStillSettle()
    {
        using var before = Document(96, 120);
        long now = 0;
        SD.Bitmap Grab()
        {
            var frame = (SD.Bitmap)before.Clone();
            // A change outside the sparse sample rows, followed by motion
            // beyond the no-movement deadline, then a stable final value.
            if (now >= 460) frame.SetPixel(48, 1, SD.Color.FromArgb((int)Math.Min(now - 460, 200), 0, 0));
            return frame;
        }
        using var settled = ScrollingCaptureService.PollAfterScroll(before, Grab,
            ms => { now += ms; return true; }, () => now);
        Assert.NotNull(settled);
        Assert.Equal(200, settled.GetPixel(48, 1).R);
        Assert.InRange(now, 661, ScrollingCaptureService.SettleTimeoutMs);
    }

    [Theory]
    [InlineData(420, 260)]
    [InlineData(2450, 410)]
    public void OverlappingInkPreservesLayerOrderAndVisibility(int width, int height) => OnSta(() =>
    {
        var region = new Rect(-41, -17, width, height);
        var host = new Grid { Width = width, Height = height };
        var shot = new Border { Background = Brushes.LightSteelBlue };
        var marks = new Canvas { Background = Brushes.Transparent };
        host.Children.Add(shot);
        host.Children.Add(marks);
        for (int i = 0; i < 8; i++)
        {
            var mark = new System.Windows.Shapes.Path
            {
                Data = new EllipseGeometry(new Point(15 + i * 22, 32 + i * 17), 87.5, 55.25),
                Fill = new SolidColorBrush(Color.FromArgb(119, 255, (byte)(i * 30), 44)),
                RenderTransform = new RotateTransform(-8),
            };
            if (i is 1 or 4) mark.Tag = new AnnotationData { Type = AnnotationData.TypeHighlighter };
            if (i == 3) mark.Visibility = Visibility.Collapsed;
            if (i == 5) mark.Visibility = Visibility.Hidden;
            if (i == 7) Canvas.SetLeft(mark, width + 100);
            marks.Children.Add(mark);
        }
        host.Measure(region.Size);
        host.Arrange(new Rect(region.Size));
        host.UpdateLayout();
        var initial = marks.Children.Cast<UIElement>().Select(c => c.Visibility).ToArray();
        using var expected = LegacyFlatten(host, shot, marks, region);
        using var actual = HighlighterBlend.Flatten(host, shot, marks, region);
        EqualPixels(expected, actual);
        Assert.Equal(initial, marks.Children.Cast<UIElement>().Select(c => c.Visibility));
        Assert.Equal(Visibility.Visible, shot.Visibility);
    });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DelayedSmoothScrollWaitsForTheFinalPosition(bool reverse)
    {
        var viewport = new SD.Rectangle(0, 0, 320, 400);
        using var page = Document(320, 520);
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        int steps = 0, polls = 0;
        // Several unchanged frames before the first paint, followed by a
        // series of different positions. Only the last one repeats.
        int[] positions = [0, 0, 0, 2, 8, 18, 31, 47, 63, 82, 98, 110, 118, 120, 120];
        SD.Bitmap Grab(SD.Rectangle r)
        {
            int top = steps == 0 ? 0 : positions[Math.Min(polls++, positions.Length - 1)];
            r.Y = reverse ? 120 - top : top;
            return page.Clone(r, SDPixel.Format32bppArgb);
        }
        using var result = await ScrollingCaptureService.RunAsync(viewport, ScrollDirection.Vertical,
            () => true, _ => { }, _ => { }, done.Token, frameSource: Grab,
            cursorSource: () => new SD.Point(10, 10),
            scrollInput: (_, _) => { if (++steps == 2) done.Cancel(); }, reverse: reverse);
        Assert.Equal(2, steps);
        Assert.Equal(positions.Length, polls);
        Assert.NotNull(result);
        EqualPixels(page, result);
    }

    [Fact]
    public async Task NoMovementWaitsForDelayedContentBeforeRetrying()
    {
        using var page = Document(320, 400);
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var timer = new Stopwatch();
        int steps = 0;
        using var result = await ScrollingCaptureService.RunAsync(new SD.Rectangle(0, 0, 320, 400),
            ScrollDirection.Vertical, () => true, _ => { }, _ => { }, done.Token,
            frameSource: _ => (SD.Bitmap)page.Clone(), cursorSource: () => new SD.Point(10, 10),
            scrollInput: (_, _) =>
            {
                if (++steps == 1) timer.Start();
                else { timer.Stop(); done.Cancel(); }
            });
        Assert.Equal(2, steps);
        Assert.True(timer.ElapsedMilliseconds >= ScrollingCaptureService.NoMovementMs);
        Assert.NotNull(result);
        EqualPixels(page, result);
    }

    [Fact]
    public async Task TimeoutDoesNotAppendAMovingFrame()
    {
        using var page = Document(320, 500);
        var viewport = new SD.Rectangle(0, 0, 320, 400);
        using var expected = page.Clone(viewport, SDPixel.Format32bppArgb);
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        int frames = 0, steps = 0;
        var status = new List<string>();
        using var result = await ScrollingCaptureService.RunAsync(viewport, ScrollDirection.Vertical,
            () => true, status.Add, _ => { }, done.Token,
            frameSource: r => page.Clone(r with { Y = frames++ % 100 }, SDPixel.Format32bppArgb),
            cursorSource: () => new SD.Point(10, 10), scrollInput: (_, _) => steps++);
        Assert.Equal(1, steps);
        Assert.Contains(status, message => message.Contains("kept moving"));
        Assert.NotNull(result);
        EqualPixels(expected, result);
    }

    [Theory]
    [InlineData(1920, 1080)]
    [InlineData(3840, 2160)]
    public void RenderAndFlattenMatchPng(int width, int height) => OnSta(() =>
    {
        var region = new Rect(0, 0, width, height);
        var host = new Grid { Width = width, Height = height };
        var shot = new Image();
        var marks = new Canvas { Background = Brushes.Transparent };
        host.Children.Add(shot);
        host.Children.Add(marks);
        var pixels = new byte[width * height * 4];
        new Random(42).NextBytes(pixels);
        foreach (bool opaque in new[] { false, true })
        {
            if (opaque)
                for (int i = 3; i < pixels.Length; i += 4) pixels[i] = 255;
            shot.Source = BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgra32,
                null, pixels, width * 4);
            host.Measure(region.Size);
            host.Arrange(region);
            host.UpdateLayout();
            var rendered = BitmapEffects.RenderTarget(host, region);
            Compare($"Copy {width} {(opaque ? "opaque" : "translucent")}",
                () => LegacyCopy(rendered), () => BitmapEffects.CopyRenderedPixels(rendered, Int32Rect.Empty));
            Compare($"Render {width} {(opaque ? "opaque" : "translucent")}",
                () => LegacyRender(host, region), () => BitmapEffects.RenderVisual(host, region));
        }

        for (int i = 0; i < 20; i++)
        {
            var mark = new System.Windows.Shapes.Rectangle
            {
                Width = 240, Height = 65, RadiusX = 5, RadiusY = 5,
                Fill = new SolidColorBrush(Color.FromArgb((byte)(64 + 8 * i), 242, (byte)(i * 9), 97)),
                RenderTransform = new RotateTransform(i * 2),
            };
            if (i == 10) mark.Tag = new AnnotationData { Type = AnnotationData.TypeHighlighter };
            Canvas.SetLeft(mark, 15.5 + (i % 5) * 325);
            Canvas.SetTop(mark, 10.25 + (i / 5) * 225);
            marks.Children.Add(mark);
        }
        host.UpdateLayout();
        Compare($"Flatten {width} 20 layers",
            () => LegacyFlatten(host, shot, marks, region),
            () => HighlighterBlend.Flatten(host, shot, marks, region));
    });

    private void Compare(string label, Func<SD.Bitmap> before, Func<SD.Bitmap> after)
    {
        var timer = Stopwatch.StartNew();
        using var expected = before();
        double oldMs = timer.Elapsed.TotalMilliseconds;
        timer.Restart();
        using var actual = after();
        double newMs = timer.Elapsed.TotalMilliseconds;
        output.WriteLine($"{label}: {oldMs:F2} -> {newMs:F2} ms ({oldMs / newMs:F2}x)");
        EqualPixels(expected, actual);
        Assert.True(newMs < oldMs, label);
    }

    // Retain the original rasterization and detached PNG decode as the independent
    // reference. Comparing only WPF pixels would miss GDI+ alpha rounding.
    private static SD.Bitmap LegacyRender(Visual visual, Rect region)
    {
        var brush = new VisualBrush(visual) { ViewboxUnits = BrushMappingMode.Absolute, Viewbox = region };
        var drawing = new DrawingVisual();
        using (var dc = drawing.RenderOpen()) dc.DrawRectangle(brush, null, new Rect(region.Size));
        var target = new RenderTargetBitmap((int)region.Width, (int)region.Height, 96, 96, PixelFormats.Pbgra32);
        target.Render(drawing);
        return LegacyCopy(target);
    }

    private static SD.Bitmap LegacyCopy(RenderTargetBitmap target)
    {
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(target));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        stream.Position = 0;
        using var decoded = new SD.Bitmap(stream);
        return new SD.Bitmap(decoded);
    }

    private static SD.Bitmap LegacyFlatten(Grid host, UIElement shot, Canvas marks, Rect region)
    {
        var children = marks.Children.Cast<UIElement>().ToArray();
        var visibility = children.Select(c => c.Visibility).ToArray();
        var shotWas = shot.Visibility;
        try
        {
            foreach (var child in children) child.Visibility = Visibility.Hidden;
            shot.Visibility = Visibility.Visible;
            host.UpdateLayout();
            var result = LegacyRender(host, region);
            shot.Visibility = Visibility.Hidden;
            for (int i = 0; i < children.Length; i++)
            {
                if (visibility[i] != Visibility.Visible) continue;
                var child = children[i];
                child.Visibility = Visibility.Visible;
                host.UpdateLayout();
                using var layer = LegacyRender(host, region);
                if (HighlighterBlend.IsHighlighter(child)) HighlighterBlend.MultiplyOnto(result, layer);
                else HighlighterBlend.SrcOver(result, layer);
                child.Visibility = Visibility.Hidden;
            }
            return result;
        }
        finally
        {
            shot.Visibility = shotWas;
            for (int i = 0; i < children.Length; i++) children[i].Visibility = visibility[i];
        }
    }

    private static void OnSta(Action action)
    {
        var task = new Task(action);
        var thread = new Thread(() => task.RunSynchronously(TaskScheduler.Default));
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        task.GetAwaiter().GetResult();
    }

    [Fact]
    public async Task TenFastStepsStitchTheEntireDocument()
    {
        const int steps = 10, advance = 60;
        var viewport = new SD.Rectangle(0, 0, 320, 400);
        using var page = Document(viewport.Width, viewport.Height + steps * advance);
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        int step = 0;
        bool Continue()
        {
            if (step < steps) return true;
            done.Cancel();
            return false;
        }

        var timer = Stopwatch.StartNew();
        using var result = await ScrollingCaptureService.RunAsync(viewport, ScrollDirection.Vertical,
            Continue, _ => { }, _ => { }, done.Token,
            frameSource: r => page.Clone(r with { Y = step * advance }, SDPixel.Format32bppArgb),
            cursorSource: () => new SD.Point(10, 10), scrollInput: (_, _) => step++);
        timer.Stop();
        output.WriteLine($"10 steps {timer.Elapsed.TotalMilliseconds:F2} ms");
        Assert.True(timer.Elapsed.TotalMilliseconds < 1500, $"Ten steps took {timer.Elapsed}.");
        Assert.Equal(steps, step);
        Assert.NotNull(result);
        EqualPixels(page, result);
    }

    private static SD.Bitmap Document(int width, int height)
    {
        var bitmap = new SD.Bitmap(width, height);
        using var g = SD.Graphics.FromImage(bitmap);
        var rng = new Random(175);
        using var brush = new SD.SolidBrush(SD.Color.Black);
        for (int y = 0; y < height; y++)
        {
            brush.Color = SD.Color.FromArgb(rng.Next(256), rng.Next(256), rng.Next(256));
            g.FillRectangle(brush, 0, y, width, 1);
        }
        return bitmap;
    }

    private static void EqualPixels(SD.Bitmap expected, SD.Bitmap actual)
    {
        Assert.Equal(expected.Size, actual.Size);
        Assert.Equal(SDPixel.Format32bppArgb, actual.PixelFormat);
        var rect = new SD.Rectangle(SD.Point.Empty, actual.Size);
        var a = expected.LockBits(rect, SD.Imaging.ImageLockMode.ReadOnly, SDPixel.Format32bppArgb);
        try
        {
            var b = actual.LockBits(rect, SD.Imaging.ImageLockMode.ReadOnly, SDPixel.Format32bppArgb);
            try
            {
                int[] left = new int[rect.Width], right = new int[rect.Width];
                for (int y = 0; y < rect.Height; y++)
                {
                    Marshal.Copy(a.Scan0 + y * a.Stride, left, 0, left.Length);
                    Marshal.Copy(b.Scan0 + y * b.Stride, right, 0, right.Length);
                    if (left.AsSpan().SequenceEqual(right)) continue;
                    int x = Enumerable.Range(0, left.Length).First(i => left[i] != right[i]);
                    Assert.Fail($"Pixel ({x},{y}) expected {left[x]:X8}, got {right[x]:X8}");
                }
            }
            finally { actual.UnlockBits(b); }
        }
        finally { expected.UnlockBits(a); }
    }
}
