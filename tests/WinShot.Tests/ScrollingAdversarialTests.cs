using System.Diagnostics;
using System.Drawing.Imaging;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

[Collection("Runtime speed")]
public class ScrollingAdversarialTests(ITestOutputHelper output)
{
    [Fact]
    public async Task HundredFrameMarathonAndRapidFlickWithBouncePreserveEveryPixel()
    {
        using var page = Page(false, 2400);
        using var marathon = await Manual(page, false, Enumerable.Range(0, 101).Select(i => i * 24).ToArray());
        EqualPixels(page, marathon);
        using var flick = await Manual(page, false,
            [0, 275, 546, 825, 722, 604, 801, 980, 1271, 1490, 1754, 2054, 2300, 2400, 2348, 2400]);
        EqualPixels(page, flick);
    }

    [Fact]
    public async Task SlowStitchSamplesLatestViewportFrom120HzProducer()
    {
        // A 120 Hz compositor moves four pixels per presentation. Model an
        // irregular consumer that stalls for up to eight presentations.
        const int frames = 360;
        using var page = Page(false, frames * 4);
        long clock = 0;
        int pulls = 0;
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        SD.Bitmap Grab(SD.Rectangle _)
        {
            int latest = (int)Math.Min(frames, clock * 120 / 1000);
            var current = Crop(page, false, latest * 4);
            clock += ++pulls % 4 == 0 ? 67 : 19;
            if (latest == frames) done.Cancel();
            return current;
        }
        var controls = new ScrollingCaptureService.Controls { Clock = () => clock, AdvanceTime = ms => clock += ms };
        using var outputImage = await ScrollingCaptureService.RunControlledAsync(View(false), ScrollDirection.Vertical,
            () => false, _ => { }, _ => { }, done.Token, controls, frameSource: Grab);
        Assert.InRange(pulls, 50, frames - 1);
        Assert.NotNull(outputImage);
        EqualPixels(page, outputImage);
    }

    [Fact]
    public void WheelPacingRampsBackAfterLoadingAndReducesWeakOverlap()
    {
        var pacing = new ScrollPacing();
        Assert.Equal(3, pacing.Limit);
        for (int i = 4; i <= 8; i++) { pacing.Observe(240, 600, 40); Assert.Equal(i, pacing.Limit); }
        pacing.Observe(0, 600, 480);
        Assert.Equal(4, pacing.Limit);
        pacing.Observe(510, 600, 50);
        Assert.Equal(2, pacing.Limit);
        pacing.Observe(100, 600, 200);
        Assert.Equal(1, pacing.Limit);
        for (int i = 0; i < 8; i++) pacing.Observe(180, 600, 60);
        Assert.Equal(8, pacing.Limit);
    }

    [Fact]
    public async Task DividerlessInspectorWithBottomControlsAndFloatingToggle()
    {
        using var page = Page(false, 960);
        void Paint(SD.Bitmap frame, int _)
        {
            using var g = SD.Graphics.FromImage(frame);
            g.FillRectangle(SD.Brushes.Black, 540, 0, 180, frame.Height);
            for (int i = 0; i < 4; i++)
                g.FillRectangle(SD.Brushes.White, 552, 21 + 32 * i, 144 - i * 13, 13);
            g.FillRectangle(SD.Brushes.Gray, 560, frame.Height - 50, 78, 24);
            g.FillRectangle(SD.Brushes.Black, 416, 144, 81, 40);
            g.FillRectangle(SD.Brushes.White, 433, 154, 44, 14);
            g.FillRectangle(SD.Brushes.Black, 371, frame.Height - 173, 96, 39);
            g.FillRectangle(SD.Brushes.Gray, 386, frame.Height - 166, 57, 18);
        }
        using var result = await Manual(page, false, [0, 120, 240, 360, 480, 600, 720, 840, 960], Paint);
        Paint(page, 0);
        EqualPixels(page, result);
    }

    [Fact]
    public void SharedSessionAcceptsIdleRepaintAndConsumesTheNativeRaster()
    {
        using var page = Page(false, 96);
        using var first = Crop(page, false, 0);
        using var blink = Crop(page, false, 0);
        using (var g = SD.Graphics.FromImage(blink))
            g.FillRectangle(SD.Brushes.Navy, 3, 20, 24, 18);
        using var last = Crop(page, false, 96);
        using var session = new RustScrollSession();
        Assert.Equal(0, session.Track(first));
        Assert.Equal(0, session.Track(blink));
        using var idle = session.Preview();
        Assert.NotNull(idle);
        Assert.Equal(96, session.Track(last));
        using var preview = session.Preview();
        Assert.NotNull(preview);
        Assert.Equal(408, preview.Width);
        Assert.True(preview.Height > idle.Height);
        // Retain both bitmaps after Rust has freed and reused its buffers.
        for (int i = 0; i < 8; i++) session.Preview()?.Dispose();
        foreach (var (thumb, source) in new[] { (idle, first), (preview, page) })
        {
            for (int y = 0; y < thumb.Height; y += 7)
            for (int x = 0; x < thumb.Width; x += 9)
                Assert.Equal(source.GetPixel((2 * x + 1) * source.Width / (2 * thumb.Width),
                    (2 * y + 1) * source.Height / (2 * thumb.Height)), thumb.GetPixel(x, y));
        }
        using var output = new SD.Bitmap(page.Width, page.Height, PixelFormat.Format32bppArgb);
        Assert.True(session.FinishInto(output));
        Assert.False(session.FinishInto(output));
        EqualPixels(page, output);
    }

    [Fact]
    public void ChatClockAndCaretAreIdleButARealScrollIsNot()
    {
        using var page = Page(false, 80);
        using var first = Crop(page, false, 0);
        using var blink = Crop(page, false, 0);
        using var moved = Crop(page, false, 80);
        using (var g = SD.Graphics.FromImage(blink))
        {
            g.FillRectangle(SD.Brushes.Black, 27, Length - 30, 1, 18);
            g.FillRectangle(SD.Brushes.Black, Cross - 60, 10, 48, 12);
        }
        Assert.True(ViewportContent.LocalChange(first, blink));
        using (var g = SD.Graphics.FromImage(blink))
            g.FillRectangle(SD.Brushes.Silver, 48, 332, 100, 90);
        Assert.True(ViewportContent.LocalChange(first, blink));
        Assert.False(ViewportContent.LocalChange(first, moved));
    }

    [Fact]
    public void ToolbarOutsideTheMessageColumnIsNotALoadingRow()
    {
        using var frame = new SD.Bitmap(Cross, Length);
        using (var g = SD.Graphics.FromImage(frame))
        {
            g.Clear(SD.Color.White);
            for (int y = 12; y < Length; y += 40)
                for (int i = 0; i < (y == 12 ? 10 : 26); i++)
                    g.FillRectangle(SD.Brushes.Black, (y == 12 ? 16 : 200) + i * 10, y, 6, 14);
        }
        Assert.False(ViewportContent.HasPendingEntry(frame));
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task SplitViewKeepsOneCompleteRailAcrossReversal(bool horizontal, bool farEdge)
    {
        int width = horizontal ? Cross * 35 / 100 : Cross * 40 / 100;
        int origin = farEdge ? Cross - width : 0;
        using var page = Page(horizontal, 800);
        void Paint(SD.Bitmap frame, int index)
        {
            using var g = SD.Graphics.FromImage(frame);
            if (horizontal) g.FillRectangle(SD.Brushes.AliceBlue, 0, origin, frame.Width, width);
            else g.FillRectangle(SD.Brushes.AliceBlue, origin, 0, width, frame.Height);
            for (int i = 10; i + 8 <= Length; i += 31)
            {
                if (horizontal) g.FillRectangle(SD.Brushes.Navy, i, origin + 12, 8, width - 22);
                else g.FillRectangle(SD.Brushes.Navy, origin + 12, i, width - 22, 8);
            }
        }
        using var result = await Manual(page, horizontal, [400, 220, 80, 0, 160, 320, 490, 640, 800], Paint);
        Paint(page, 0);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ShortFirstReverseTickInsideSolidFixedBand(bool horizontal)
    {
        using var page = Page(horizontal, 720);
        void Paint(SD.Bitmap frame, int index)
        {
            using var g = SD.Graphics.FromImage(frame);
            if (horizontal) g.FillRectangle(SD.Brushes.Navy, 0, 0, 96, Cross);
            else g.FillRectangle(SD.Brushes.Navy, 0, frame.Height - 96, Cross, 96);
        }
        using var result = await Manual(page, horizontal, [720, 688, 560, 420, 290, 140, 0], Paint);
        Paint(page, 0);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UpwardChatDoesNotStampJumpButtonOrToast(bool crossStart)
    {
        using var page = Page(false, 800);
        int[] positions = crossStart ? [400, 300, 200, 100, 0, 100, 200, 300, 400, 500, 600, 700, 800] :
            [800, 700, 600, 500, 400, 300, 200, 100, 0];
        void Paint(SD.Bitmap frame, int i)
        {
            using var g = SD.Graphics.FromImage(frame);
            g.FillRectangle(SD.Brushes.LightBlue, 0, Length - 60, Cross, 60);
            if (positions[i] != 800) g.FillEllipse(SD.Brushes.Navy, 310, Length - 108, 100, 30);
            if (i == 2) g.FillRectangle(SD.Brushes.Orange, 90, Length - 135, 180, 42);
        }
        using var result = await Manual(page, false, positions, Paint);
        using (var g = SD.Graphics.FromImage(page))
            g.FillRectangle(SD.Brushes.LightBlue, 0, page.Height - 60, Cross, 60);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false, 300)]
    [InlineData(true, 300)]
    [InlineData(false, 600)]
    [InlineData(true, 600)]
    public async Task EndOfPageReplacesDelayedImageBeforeStopping(bool horizontal, int delay)
    {
        using var page = Page(horizontal, 400);
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        int position = 0;
        long now = 0, end = -1;
        var controls = new ScrollingCaptureService.Controls
        {
            Clock = () => now, AdvanceTime = ms => now += ms, MaxNotches = 1
        };
        SD.Bitmap Grab(SD.Rectangle region)
        {
            var frame = Crop(page, horizontal, position);
            if (end >= 0 && now - end < delay)
            {
                using var g = SD.Graphics.FromImage(frame);
                g.FillRectangle(SD.Brushes.Silver, horizontal ? 404 : 120, horizontal ? 120 : 404, 60, 60);
            }
            return frame;
        }
        var statuses = new List<string>();
        using var result = await ScrollingCaptureService.RunControlledAsync(View(horizontal),
            horizontal ? ScrollDirection.Horizontal : ScrollDirection.Vertical, () => true,
            statuses.Add, _ => { }, done.Token, controls, frameSource: Grab, paneScoped: true,
            cursorSource: () => new SD.Point(30, 30), scrollInput: (delta, sideways) =>
            {
                position = Math.Min(position + 100, 400);
                if (position == 400 && end < 0) end = now;
            });
        Assert.NotNull(result);
        Assert.StartsWith("Reached", statuses[^1]);
        Assert.True(end >= 0 && now - end >= delay);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ReviewKeepsTrailingBarFromActualEndpoint(bool horizontal)
    {
        using var page = Page(horizontal, 600);
        int[] positions = [0, 140, 280, 450, 600, 460, 280];
        void Paint(SD.Bitmap frame, int i)
        {
            using var g = SD.Graphics.FromImage(frame);
            var bounds = horizontal ? new SD.Rectangle(frame.Width - 48, 0, 48, Cross)
                : new SD.Rectangle(0, frame.Height - 48, Cross, 48);
            g.FillRectangle(SD.Brushes.Navy, bounds);
            if (positions[i] == 600) g.FillRectangle(SD.Brushes.White, bounds.X + 10, bounds.Y + 10, 12, 12);
        }
        using var result = await Manual(page, horizontal, positions, Paint);
        Paint(page, 4);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(100)]
    [InlineData(125)]
    [InlineData(150)]
    [InlineData(200)]
    public async Task ScaledSplitViewUsesPhysicalPixels(int percent)
    {
        int Scale(int x) => x * percent / 100;
        var window = new SD.Rectangle(-Scale(800), -Scale(40), Scale(800), Scale(520));
        var pane = new SD.Rectangle(-Scale(480), 0, Scale(480), Scale(480));
        var point = new SD.Point(pane.Left + 1, pane.Bottom - 1);
        Assert.Equal(pane, ScrollPaneDetector.HoverPane([pane, window], point, window, null));
        using var source = Page(false, 320);
        using var page = new SD.Bitmap(source, pane.Width, Scale(800));
        using var done = new CancellationTokenSource();
        int step = 0;
        using var result = await ScrollingCaptureService.RunAsync(pane, null, () => false, _ => { }, _ => { },
            done.Token, paneScoped: true, frameSource: region =>
            {
                Assert.Equal(pane, region);
                var frame = page.Clone(new SD.Rectangle(0, Scale(step * 80), pane.Width, pane.Height),
                    PixelFormat.Format32bppArgb);
                if (++step == 5) done.Cancel();
                return frame;
            });
        Assert.NotNull(result);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(1920, 1080, 64)]
    [InlineData(1200, 900, 64)]
    [InlineData(1920, 1080, 810)]
    [InlineData(1200, 900, 675)]
    public async Task ViewportThroughput(int width, int height, int step)
    {
        int count = step == 64 ? 18 : 33;
        var region = new SD.Rectangle(0, 0, width, height);
        using var page = new SD.Bitmap(width, height + count * step, PixelFormat.Format32bppRgb);
        using (var g = SD.Graphics.FromImage(page))
        {
            g.Clear(SD.Color.WhiteSmoke);
            var rng = new Random(451);
            for (int y = 0; y < page.Height; y += 20)
                for (int x = 160; x < width - 200; x += 90)
                    g.FillRectangle(SD.Brushes.DarkSlateGray, x, y, rng.Next(10, 85), rng.Next(6, 16));
        }

        var processing = new List<double>();
        var intervals = new List<double>();
        var source = new List<double>();
        using var prior = page.Clone(region, PixelFormat.Format32bppRgb);
        using var current = page.Clone(region with { Y = step }, PixelFormat.Format32bppRgb);
        var anchor = FrameSignature.Build(prior);
        for (int i = 0; i < count; i++)
        {
            long tick = Stopwatch.GetTimestamp();
            var signature = FrameSignature.Build(current);
            var seam = ScrollConsensus.Measure(prior, current, false, 0, 0);
            int offset = seam is { Offset: 0, Ambiguous: false }
                ? ScrollMatcher.FindOffset(anchor, signature) : seam.Offset;
            Assert.True(step == offset, $"Expected {step}, measured {offset}, consensus {seam}");
            processing.Add(Stopwatch.GetElapsedTime(tick).TotalMilliseconds);
        }
        using var done = new CancellationTokenSource();
        int index = 0;
        long last = 0;
        SD.Bitmap Grab(SD.Rectangle r)
        {
            long start = Stopwatch.GetTimestamp();
            if (index > 2) intervals.Add(Stopwatch.GetElapsedTime(last, start).TotalMilliseconds);
            last = start;
            var frame = page.Clone(r with { Y = index * step }, PixelFormat.Format32bppRgb);
            source.Add(Stopwatch.GetElapsedTime(start).TotalMilliseconds);
            if (++index == count) done.Cancel();
            return frame;
        }
        using var result = await ScrollingCaptureService.RunAsync(region, null,
            () => false, _ => { }, _ => { }, done.Token, frameSource: Grab);
        static double Median(List<double> samples) => samples.Order().ElementAt(samples.Count / 2);
        output.WriteLine($"{width}x{height}, {step}px step, signature + match {Median(processing):F2} ms, " +
            $"RGB clone {Median(source):F2} ms, paced interval {Median(intervals):F2} ms, " +
            $"mean {intervals.Average():F3} ms over {intervals.Count} intervals, " +
            $"{1000 / intervals.Average():F2} fps, {step * 1000 / intervals.Average():F0} px/s, " +
            $"longest interval {intervals.Max():F3} ms");
        Assert.NotNull(result);
        Assert.Equal(height + (count - 1) * step, result.Height);
        using var expected = page.Clone(new SD.Rectangle(SD.Point.Empty, result.Size), PixelFormat.Format32bppArgb);
        Assert.True(ImageStitcher.FramesIdentical(expected, result));
    }

    private const int Length = 480, Cross = 720;
    private static SD.Rectangle View(bool horizontal) => horizontal
        ? new(0, 0, Length, Cross) : new(0, 0, Cross, Length);

    // Each document scan line contains independent ink at several positions.
    // A full pixel comparison catches a missing line even if another is duplicated.
    private static SD.Bitmap Page(bool horizontal, int travel)
    {
        var page = new SD.Bitmap(Cross, Length + travel);
        using (var g = SD.Graphics.FromImage(page))
        using (var brush = new SD.SolidBrush(SD.Color.Black))
        {
            g.Clear(SD.Color.Ivory);
            var random = new Random(418);
            for (int y = 0; y < page.Height; y++)
            {
                brush.Color = SD.Color.FromArgb(random.Next(200), random.Next(200), random.Next(200));
                for (int x = 0; x < Cross; x += 120)
                    g.FillRectangle(brush, x, y, random.Next(65, 120), 1);
            }
        }
        if (!horizontal) return page;
        // Keep the graphics clip in landscape coordinates when painting
        // frozen columns onto the full reference page.
        using (page)
        {
            page.RotateFlip(SD.RotateFlipType.Rotate90FlipNone);
            return page.Clone(new SD.Rectangle(SD.Point.Empty, page.Size), PixelFormat.Format32bppArgb);
        }
    }

    private static SD.Bitmap Crop(SD.Bitmap page, bool horizontal, int position)
    {
        var view = View(horizontal);
        if (horizontal) view.X = position;
        else view.Y = position;
        return page.Clone(view, PixelFormat.Format32bppArgb);
    }

    private static async Task<SD.Bitmap> Manual(SD.Bitmap page, bool horizontal, int[] positions,
        Action<SD.Bitmap, int>? paint = null, Action<ScrollHint>? hint = null,
        ScrollDirection? axis = null, bool reverse = false, Action<int>? wait = null,
        Action<string>? status = null)
    {
        int index = 0;
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        SD.Bitmap Grab(SD.Rectangle _)
        {
            var frame = Crop(page, horizontal, positions[index]);
            paint?.Invoke(frame, index);
            if (++index == positions.Length) done.Cancel();
            return frame;
        }
        long now = 0;
        var controls = new ScrollingCaptureService.Controls
        {
            Clock = () => now, AdvanceTime = ms => { now += ms; wait?.Invoke(ms); }
        };
        var result = await ScrollingCaptureService.RunControlledAsync(View(horizontal), axis,
            () => false, status ?? (_ => { }), hint ?? (_ => { }), done.Token, controls,
            frameSource: Grab, reverse: reverse);
        Assert.NotNull(result);
        Assert.Equal(positions.Length, index);
        return result;
    }

    private static void EqualPixels(SD.Bitmap expected, SD.Bitmap actual)
    {
        Assert.Equal(expected.Size, actual.Size);
        var bounds = new SD.Rectangle(SD.Point.Empty, expected.Size);
        var a = expected.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        var b = actual.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var first = new int[expected.Width];
            var second = new int[expected.Width];
            for (int y = 0; y < expected.Height; y++)
            {
                System.Runtime.InteropServices.Marshal.Copy(a.Scan0 + y * a.Stride, first, 0, first.Length);
                System.Runtime.InteropServices.Marshal.Copy(b.Scan0 + y * b.Stride, second, 0, second.Length);
                if (!first.AsSpan().SequenceEqual(second))
                {
                    int x = Enumerable.Range(0, expected.Width).First(x => first[x] != second[x]);
                    Assert.Fail($"Pixel ({x},{y}) expected {first[x]:X8}, got {second[x]:X8}");
                }
            }
        }
        finally { expected.UnlockBits(a); actual.UnlockBits(b); }
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task FirstMovementDetectsEitherSignAtSeventyFivePercentJumps(bool horizontal, bool reverse)
    {
        int[] positions = [0, 360, 696, 1056, 1416];
        using var page = Page(horizontal, positions[^1]);
        if (reverse) Array.Reverse(positions);
        var status = new List<string>();
        using var result = await Manual(page, horizontal, positions, status: status.Add);
        EqualPixels(page, result);
        string heading = horizontal ? (reverse ? "Left" : "Right") : (reverse ? "Up" : "Down");
        Assert.Contains(heading, status[1]);
        Assert.Contains((Length + 360).ToString(), status[1]);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task MidStartCrossesBothEdgesAndRevisitsInterior(bool horizontal, bool reverse)
    {
        int[] positions = [400, 250, 80, 50, 210, 390, 550, 800, 900, 650, 330, 120, 0, 100];
        if (reverse) positions = positions.Select(p => 900 - p).ToArray();
        using var page = Page(horizontal, 900);
        using var result = await Manual(page, horizontal, positions);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LostOverlapThenReturnToCanvas(bool horizontal)
    {
        using var page = Page(horizontal, 1320);
        var hints = new List<ScrollHint>();
        using var result = await Manual(page, horizontal, [0, 150, 1300, 290, 520, 860, 1100, 1320],
            hint: hints.Add);
        Assert.Contains(ScrollHint.SlowDown, hints);
        EqualPixels(page, result);
    }

    [Fact]
    public async Task LongReversalHealsAcrossBufferBlocksWithoutRepeatedFooter()
    {
        using var page = Page(false, 3900);
        int[] positions = [1950, 1650, 1350, 1050, 750, 450, 150, 0,
            .. Enumerable.Range(1, 13).Select(i => i * 300)];
        void Paint(SD.Bitmap image, int _)
        {
            using var g = SD.Graphics.FromImage(image);
            g.FillRectangle(SD.Brushes.Navy, 0, 0, Cross, 38);
            g.FillRectangle(SD.Brushes.Coral, 0, image.Height - 42, Cross, 42);
        }
        using var result = await Manual(page, false, positions, Paint);
        Paint(page, 0);
        EqualPixels(page, result);
    }

    [Fact]
    public async Task ManualCadenceRelaxesAtRestAndResumesImmediately()
    {
        using var page = Page(false, 160);
        var waits = new List<int>();
        using var result = await Manual(page, false, [0, 64, 64, 64, 64, 64, 64, 64, 128, 160],
            wait: waits.Add);
        Assert.InRange(waits[1], 12, 16);
        Assert.InRange(waits[^2], 30, 50);
        Assert.InRange(waits[^1], 12, 16);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData("Down", false, -1)]
    [InlineData("Up", false, 1)]
    [InlineData("Right", true, 1)]
    [InlineData("Left", true, -1)]
    public async Task ScrollHudChoiceDrivesOnlyTheRequestedDirection(string heading, bool horizontal, int sign)
    {
        using var bar = new ScrollControlsBar(View(horizontal));
        bool auto = false;
        int starts = 0;
        bar.AutoScrollToggled += on => auto = on;
        bar.StartRequested += () => starts++;
        void Click(string name) => Assert.IsType<WinShot.Core.DarkButton>(
            Assert.Single(bar.Controls.Find("ScrollCapture" + name, true))).PerformClick();
        bar.Show();
        Assert.Equal(0, starts);
        foreach (string name in new[] { "Down", "Up", "Right", "Left" })
            Assert.True(Assert.Single(bar.Controls.Find("ScrollCapture" + name, true)).Visible);
        // Switch before the first movement, without starting a second capture.
        Click(heading == "Left" ? "Up" : "Left");
        Assert.True(auto);
        Click("Auto");
        Assert.False(auto);
        Click("Auto");
        Click(heading);
        Assert.True(auto);
        Assert.Equal(1, starts);
        bar.Close();

        const int travel = 420;
        using var page = Page(horizontal, travel);
        int position = 0;
        long now = 0;
        var controls = new ScrollingCaptureService.Controls
        {
            Requested = bar.Session.Requested, Clock = () => now, AdvanceTime = ms => now += ms
        };
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        bool reverse = heading is "Up" or "Left";
        var statuses = new List<string>();
        using var result = await ScrollingCaptureService.RunControlledAsync(View(horizontal), null,
            () => auto, statuses.Add, _ => { }, done.Token, controls, paneScoped: true,
            frameSource: _ => Crop(page, horizontal, reverse ? travel - position : position),
            cursorSource: () => new SD.Point(20, 20), scrollInput: (delta, sideways) =>
            {
                Assert.Equal(horizontal, sideways);
                Assert.Equal(sign, Math.Sign(delta));
                position = Math.Min(position + Math.Abs(delta / 120) * 55, travel);
            });
        Assert.False(done.IsCancellationRequested);
        Assert.NotNull(result);
        Assert.Equal(heading, controls.Detected.ToString());
        Assert.Contains(heading, statuses[0]);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false, false, false)]
    [InlineData(false, true, false)]
    [InlineData(true, false, false)]
    [InlineData(true, true, false)]
    [InlineData(false, true, true)]
    [InlineData(true, true, true)]
    public async Task AutoCalibratesWaitsForLazyLoadingAndStopsAtEnd(bool horizontal, bool reverse, bool preset)
    {
        const int travel = 1223;
        using var page = Page(horizontal, travel);
        int sign = (horizontal ? 1 : -1) * (reverse ? -1 : 1);
        int position = 0, inputCount = 0, largest = 0, stalled = 0;
        long now = 0;
        var statuses = new List<string>();
        var controls = new ScrollingCaptureService.Controls
        {
            Clock = () => now, AdvanceTime = ms => now += ms
        };
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        void Wheel(int delta, bool sideways)
        {
            if (++inputCount > 50) { done.Cancel(); return; }
            var packet = ScrollingCaptureService.WheelPacket(delta, sideways);
            if (packet.Flags != (horizontal ? 0x1000u : 0x0800u) ||
                Math.Sign(unchecked((int)packet.Data)) != sign) return;
            if (position >= 400 && stalled++ < 2) return;
            int movement = Math.Abs(delta / 120) * 55;
            largest = Math.Max(largest, movement);
            position = Math.Min(position + movement, travel);
        }
        using var result = await ScrollingCaptureService.RunControlledAsync(View(horizontal),
            preset ? (horizontal ? ScrollDirection.Horizontal : ScrollDirection.Vertical) : null,
            () => true, statuses.Add, _ => { }, done.Token, controls, paneScoped: true,
            frameSource: _ => Crop(page, horizontal, reverse ? travel - position : position),
            cursorSource: () => new SD.Point(20, 20), scrollInput: Wheel, reverse: preset && reverse);
        Assert.NotNull(result);
        Assert.False(done.IsCancellationRequested);
        Assert.Equal(travel, position);
        Assert.InRange(largest, 220, Length - 24);
        Assert.StartsWith("Reached", statuses[^1]);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task AutoResumesInLastManualDirectionInsideCanvas(bool horizontal, bool reverse)
    {
        const int travel = 1200;
        using var page = Page(horizontal, travel);
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        int position = travel / 2, inputs = 0;
        int edge = reverse ? 0 : travel;
        bool turned = false;
        long now = 0;
        var controls = new ScrollingCaptureService.Controls
        {
            Clock = () => now, AdvanceTime = ms => now += ms
        };
        bool Auto()
        {
            if (turned || position != edge) return true;
            // Toggle to manual at the first edge. Move back just one
            // notch inside the captured area, then turn Auto on again.
            turned = true;
            position += reverse ? 40 : -40;
            return false;
        }
        void Wheel(int delta, bool sideways)
        {
            if (turned && position == edge + (reverse ? 40 : -40))
                Assert.Equal(ScrollCaptureCommand.Heading(horizontal ? ScrollDirection.Horizontal : ScrollDirection.Vertical,
                    !reverse), controls.Detected);
            if (++inputs > 65) { done.Cancel(); return; }
            if (sideways != horizontal) return;
            position = Math.Clamp(position + (horizontal ? 1 : -1) * delta / 120 * 40, 0, travel);
        }
        var status = new List<string>();
        using var result = await ScrollingCaptureService.RunControlledAsync(View(horizontal),
            horizontal ? ScrollDirection.Horizontal : ScrollDirection.Vertical,
            Auto, status.Add, _ => { }, done.Token, controls, paneScoped: true,
            frameSource: _ => Crop(page, horizontal, position),
            cursorSource: () => new SD.Point(20, 20), scrollInput: Wheel, reverse: reverse);
        Assert.NotNull(result);
        Assert.True(turned);
        Assert.False(done.IsCancellationRequested);
        Assert.Equal(travel - edge, position);
        Assert.StartsWith("Reached", status[^1]);
        EqualPixels(page, result);
    }

    [Fact]
    public async Task GmailRoundedPaneWithWideMarginsAndTwentyBottomBounces()
    {
        using var page = Page(false, 800);
        using (var g = SD.Graphics.FromImage(page))
        {
            g.FillRectangle(SD.Brushes.White, 0, 0, 252, page.Height);
            g.FillRectangle(SD.Brushes.Beige, 468, 0, 252, page.Height);
        }
        void Paint(SD.Bitmap frame, int _)
        {
            using var g = SD.Graphics.FromImage(frame);
            g.FillRectangle(SD.Brushes.LightSteelBlue, 0, frame.Height - 52, Cross, 52);
            g.DrawString("[Reply]     [Forward]", SD.SystemFonts.DefaultFont, SD.Brushes.Black,
                292, frame.Height - 34);
            g.FillEllipse(SD.Brushes.SlateGray, -12, -12, 24, 24);
            g.FillEllipse(SD.Brushes.SlateGray, Cross - 12, frame.Height - 12, 24, 24);
        }
        int[] positions = [0, 180, 390, 580, 800,
            .. Enumerable.Range(0, 20).SelectMany(i => new[] { 793 - i, 800 })];
        using var result = await Manual(page, false, positions, Paint);
        Paint(page, 0);
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ChatWithStationarySidebarShadowAndBlinkingComposer(bool bottomUp)
    {
        using var page = Page(false, 900);
        int[] positions = [0, 90, 220, 410, 590, 730, 900];
        if (bottomUp) Array.Reverse(positions);
        void Paint(SD.Bitmap frame, int i)
        {
            using var g = SD.Graphics.FromImage(frame);
            g.FillRectangle(SD.Brushes.Gainsboro, 0, 0, 170, Length);
            for (int y = 12; y < Length; y += 29)
                g.FillRectangle(SD.Brushes.DimGray, 12, y, 118, 10);
            g.FillRectangle(SD.Brushes.Navy, 170, 0, Cross - 170, 42);
            g.FillRectangle(positions[i] > 0 ? SD.Brushes.Gray : SD.Brushes.DarkGray, 170, 42, Cross - 170, 3);
            g.FillRectangle(SD.Brushes.LightBlue, 170, Length - 72, Cross - 170, 72);
            g.FillRectangle(i % 2 == 0 ? SD.Brushes.Black : SD.Brushes.White, 280, Length - 58, 2, 21);
        }
        using var result = await Manual(page, false, positions, Paint);
        Assert.Equal(page.Size, result.Size);
        for (int y = 45; y < page.Height - 72; y++)
            Assert.Equal(page.GetPixel(370, y), result.GetPixel(370, y));
        Assert.Equal(SD.Color.Navy.ToArgb(), result.GetPixel(370, 10).ToArgb());
        Assert.Equal(SD.Color.LightBlue.ToArgb(), result.GetPixel(370, result.Height - 20).ToArgb());
        Assert.Equal(SD.Color.DimGray.ToArgb(), result.GetPixel(30, 15).ToArgb());
        Assert.DoesNotContain(Enumerable.Range(Length, result.Height - Length),
            y => result.GetPixel(30, y).ToArgb() == SD.Color.DimGray.ToArgb());
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task WideTableWithFrozenColumnsCrossesStartingPoint(bool left)
    {
        using var page = Page(true, 800);
        int[] positions = [400, 250, 70, 0, 160, 320, 520, 690, 800];
        if (!left) positions = positions.Select(p => 800 - p).ToArray();
        void Paint(SD.Bitmap frame, int _)
        {
            using var g = SD.Graphics.FromImage(frame);
            g.FillRectangle(SD.Brushes.MidnightBlue, 0, 0, 60, Cross);
            g.FillRectangle(SD.Brushes.Coral, frame.Width - 40, 0, 40, Cross);
            for (int y = 0; y < Cross; y += 40)
                g.DrawLine(SD.Pens.Black, 0, y, frame.Width, y);
        }
        using var result = await Manual(page, true, positions, Paint, axis: ScrollDirection.Horizontal);
        Paint(page, 0);
        Assert.Equal(SD.Color.Coral.ToArgb(), page.GetPixel(page.Width - 1, 1).ToArgb());
        EqualPixels(page, result);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public void ProbeAtBottomOrRightRestoresOnlySuccessfulTick(bool horizontal, bool horizontalHint)
    {
        var region = new SD.Rectangle(-180, 60, 900, 600);
        var pane = new SD.Rectangle(-160, 80, 290, 540);
        var pointer = new SD.Point(-45, 140);
        Assert.Equal(pointer, ScrollProbe.ProbePoint(region, pointer));
        Assert.False(pane.Contains(ScrollProbe.ProbePoint(region, null)));
        int offset = 100;
        using var page = Page(horizontal, 400);
        SD.Bitmap Grab(SD.Rectangle r)
        {
            var frame = new SD.Bitmap(r.Width, r.Height);
            using var g = SD.Graphics.FromImage(frame);
            g.Clear(SD.Color.DimGray);
            g.DrawImage(page, new SD.Rectangle(20, 20, pane.Width, pane.Height),
                new SD.Rectangle(horizontal ? offset : 0, horizontal ? 0 : offset, pane.Width, pane.Height),
                SD.GraphicsUnit.Pixel);
            return frame;
        }
        void Wheel(int delta) => offset = Math.Clamp(offset + Math.Sign(delta) * 100, 0, 100);
        int verticalTicks = 0;
        var hint = new PaneInfo(pane, PaneSource.UiaUnverified) { HorizontalOnly = horizontalHint };
        var actual = ScrollProbe.Refine(region, hint, Grab,
            d => { verticalTicks++; if (!horizontal) Wheel(-d); }, _ => { },
            d => { if (horizontal) Wheel(d); }, pointer);
        if (horizontalHint) Assert.Equal(0, verticalTicks);
        Assert.Equal(pane, actual);
        Assert.Equal(100, offset);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task FlickWithChangingSubpixelColorsAndMomentum(bool horizontal, bool reverse)
    {
        // At a 16 ms cadence the first steps simulate 6,250 to 3,000 px/s.
        int[] positions = [0, 100, 185, 260, 324, 372, 410, 440, 456, 463];
        using var page = Page(horizontal, positions[^1]);
        if (reverse) Array.Reverse(positions);
        void Paint(SD.Bitmap frame, int index)
        {
            // Change the RGB balance of ink on alternate frames so exact
            // hashes cannot match, as with a subpixel text rasterizer.
            if (index % 2 == 0) return;
            var data = frame.LockBits(View(horizontal), ImageLockMode.ReadWrite, PixelFormat.Format32bppArgb);
            try
            {
                var row = new int[frame.Width];
                for (int y = 0; y < frame.Height; y++)
                {
                    var ptr = data.Scan0 + y * data.Stride;
                    System.Runtime.InteropServices.Marshal.Copy(ptr, row, 0, row.Length);
                    for (int x = 0; x < row.Length; x++)
                        if ((row[x] & 255) < 200) row[x] ^= 0x00030103;
                    System.Runtime.InteropServices.Marshal.Copy(row, 0, ptr, row.Length);
                }
            }
            finally { frame.UnlockBits(data); }
        }
        using var result = await Manual(page, horizontal, positions, Paint);
        Assert.Equal(page.Size, result.Size);
        for (int i = 0; i < Length + positions.Max(); i++)
        {
            int x = horizontal ? i : 120, y = horizontal ? 120 : i;
            int diff = page.GetPixel(x, y).ToArgb() ^ result.GetPixel(x, y).ToArgb();
            Assert.True(diff is 0 or 0x00030103, $"Wrong line at {i}");
        }
    }

    [Fact]
    public async Task RepetitiveThreadListWithDistinctTitlesAndFloatingJumpPill()
    {
        using var page = Page(false, 960);
        using (var g = SD.Graphics.FromImage(page))
        {
            g.Clear(SD.Color.White);
            g.TextRenderingHint = SD.Text.TextRenderingHint.ClearTypeGridFit;
            var random = new Random(49);
            for (int y = 0; y < page.Height; y += 40)
            {
                g.FillEllipse(SD.Brushes.DarkGray, 18, y + 4, 30, 30);
                g.DrawString($"Thread #{random.Next()}   Updated {random.Next()}   Entry {random.Next()}",
                    SD.SystemFonts.DefaultFont, SD.Brushes.Black, 88, y + 6);
                g.DrawLine(SD.Pens.Silver, 0, y + 39, Cross, y + 39);
            }
        }
        int[] positions = [0, 80, 200, 360, 520, 640, 800, 960];
        void Paint(SD.Bitmap frame, int i)
        {
            if (i == positions.Length - 1) return;
            using var g = SD.Graphics.FromImage(frame);
            g.FillEllipse(SD.Brushes.Navy, 300, 401, 120, 34);
            g.DrawString("Jump to bottom", SD.SystemFonts.DefaultFont, SD.Brushes.White, 310, 409);
        }
        using var result = await Manual(page, false, positions, Paint);
        EqualPixels(page, result);
    }

    [Fact]
    public void HoverUsesInnerPaneEvenWhenWindowAlreadySnapped()
    {
        var window = new SD.Rectangle(-1920, 0, 1920, 1140);
        var sidebar = new SD.Rectangle(-1920, 104, 462, 986);
        var chat = new SD.Rectangle(-1458, 50, 1452, 1090);
        var nested = new SD.Rectangle(-760, 990, 452, 340);
        SD.Rectangle? At(int x, int y) => ScrollPaneDetector.HoverPane(
            [nested, sidebar, chat, window], new SD.Point(x, y), window, window);
        Assert.Equal(sidebar, At(-1750, 477));
        Assert.Equal(chat, At(-900, 477));
        Assert.Equal(SD.Rectangle.Intersect(window, nested), At(-550, 1040));
        Assert.Equal(window, At(-1400, 20));
    }

    [Fact]
    public void ReviewHintWorksForAllFourDirections()
    {
        Assert.DoesNotContain("scroll down", ScrollHintText.For(ScrollHint.AlreadyCaptured));
    }

    [Fact]
    public void CalibrationAccountsForSuddenAccelerationAndClipping()
    {
        var faster = ScrollCalibration.Update(26, 260, 4, 400, 50, 40);
        Assert.True(faster.Notches * 65 <= faster.MaxSafeMovement);
        var clipped = ScrollCalibration.Update(65, 10, 4, 400, 50, 40);
        Assert.True(clipped.Notches * 65 <= clipped.MaxSafeMovement);
    }

    [Fact]
    public async Task RedOnlyContentCannotLookIdleToSparseProbe()
    {
        using var page = Page(false, 600);
        using (var g = SD.Graphics.FromImage(page))
        using (var brush = new SD.SolidBrush(SD.Color.Red))
        {
            var rng = new Random(91);
            for (int y = 0; y < page.Height; y++)
            {
                brush.Color = SD.Color.FromArgb(rng.Next(256), 0, 0);
                g.FillRectangle(brush, 0, y, Cross, 1);
            }
        }
        using var result = await Manual(page, false, [0, 80, 180, 360, 600]);
        EqualPixels(page, result);
    }

    [Fact]
    public async Task ContinuousFractionalMomentumKeepsTheOnlyOverlappingFrames()
    {
        // A ramp whose slope changes at random locations gives the energy
        // profile a distinctive peak. Alternate phases so every second frame
        // is nearly half a pixel between two scan lines.
        const int jump = 320;
        int[] positions = [0, jump, 2 * jump, 3 * jump, 4 * jump];
        var rng = new Random(52);
        int[] levels = new int[positions[^1] + Length + 1];
        int value = 100, direction = 1;
        for (int i = 0; i < levels.Length; i++)
        {
            if (value >= 205) direction = -1;
            if (value <= 50) direction = 1;
            levels[i] = value += direction * rng.Next(2, 19);
        }
        void Paint(SD.Bitmap frame, int index)
        {
            using var g = SD.Graphics.FromImage(frame);
            using var brush = new SD.SolidBrush(SD.Color.Black);
            for (int y = 0; y < Length; y++)
            {
                int at = positions[index] + y;
                int v = index % 2 == 0 ? levels[at] :
                    (int)Math.Round(levels[at] * 0.55 + levels[at + 1] * 0.45);
                brush.Color = SD.Color.FromArgb(v, v, v);
                // Balance light and dark content so the mean stays stable
                // while the gradient profile carries the fractional motion.
                g.FillRectangle(brush, 0, y, Cross / 2, 1);
                brush.Color = SD.Color.FromArgb(255 - v, 255 - v, 255 - v);
                g.FillRectangle(brush, Cross / 2, y, Cross / 2, 1);
            }
        }
        using var page = Page(false, positions[^1]);
        using var first = Crop(page, false, 0);
        using var second = Crop(page, false, jump);
        Paint(first, 0);
        Paint(second, 1);
        Assert.Equal(jump, ScrollMatcher.FindOffset(FrameSignature.Build(first), FrameSignature.Build(second)));
        Assert.True(ScrollMatcher.LastPeakFraction > 0.25f, $"Fraction {ScrollMatcher.LastPeakFraction}");
        using var result = await Manual(page, false, positions, Paint, axis: ScrollDirection.Vertical);
        Assert.Equal(page.Height, result.Height);
        for (int y = 0; y < result.Height; y++)
            Assert.InRange(Math.Abs(result.GetPixel(100, y).R - levels[y]), 0, 9);
    }
}
