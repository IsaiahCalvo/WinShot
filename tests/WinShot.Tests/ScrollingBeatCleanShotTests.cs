using System.Diagnostics;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

[Collection("Runtime speed")]
public class ScrollingBeatCleanShotTests(ITestOutputHelper output)
{
    private const int Row = 64 * 2, Height = 640 * 2, Width = 900 * 2, Body = 740 * 2;

    [Theory]
    [InlineData(false, false, 0)]
    [InlineData(true, false, 0)]
    [InlineData(true, true, 17)]
    [InlineData(true, false, 17)]
    [InlineData(true, true, 18)] // The published loop also schedules row 97.
    public async Task AuditPage(bool sticky, bool rail, int delayed)
    {
        int width = delayed > 0 && !rail ? Body : Width;
        using var page = new SD.Bitmap(width, Row * 100);
        using var label = new SD.Font("Segoe UI", 44, SD.GraphicsUnit.Pixel);
        using var detail = new SD.Font("Segoe UI", 28, SD.GraphicsUnit.Pixel);
        using var ink = new SD.SolidBrush(SD.Color.FromArgb(14, 39, 56));
        using var rule = new SD.SolidBrush(SD.Color.FromArgb(64, 128, 157));
        using var stripe = new SD.SolidBrush(SD.Color.FromArgb(222, 235, 252));
        void Draw(SD.Graphics g, int id, int y, bool pending)
        {
            var bg = sticky && id == 1 ? SD.Brushes.Gold :
                sticky && id == 100 ? SD.Brushes.Salmon :
                id % 2 == 0 ? stripe : SD.Brushes.White;
            g.FillRectangle(bg, 0, y, width, Row);
            g.FillRectangle(rule, 0, y, width, 4);
            g.DrawString((pending ? "Loading " : "Row ") + id, label, ink, 40, y + 24);
            if (!pending)
                g.DrawString(string.Concat(Enumerable.Repeat("▌▍▊▁ ▏▏▚ ", id % 6 + 1)) +
                    " • " + id * 3217 % 9431, detail, ink, 370, y + 38);
        }
        using (var g = SD.Graphics.FromImage(page))
            for (int i = 1; i <= 100; i++) Draw(g, i, (i - 1) * Row, false);

        long now = 0;
        int top = 0, steps = 0;
        var seen = new Dictionary<int, long>();
        var exposed = new HashSet<int>();
        var status = new List<string>();
        var controls = new ScrollingCaptureService.Controls
        {
            Clock = () => now, AdvanceTime = ms => now += ms, MaxNotches = 1
        };
        SD.Bitmap Grab(SD.Rectangle viewport)
        {
            var frame = page.Clone(viewport with { Y = top }, PixelFormat.Format32bppArgb);
            if (sticky)
            {
                ImageStitcher.CopyRowsInto(page, 0, Row, frame, 0);
                ImageStitcher.CopyRowsInto(page, 99 * Row, Row, frame, Height - Row);
            }
            using var g = SD.Graphics.FromImage(frame);
            for (int i = 0; i < delayed; i++)
            {
                int id = 12 + i * 5;
                int y = (id - 1) * Row - top;
                if (y < 0 || y >= Height) continue;
                seen.TryAdd(id, now);
                if (y < Row || y >= Height - Row || now - seen[id] >= 1150) continue;
                exposed.Add(id);
                Draw(g, id, y, true);
            }
            if (rail)
            {
                g.FillRectangle(SD.Brushes.Yellow, Body, 0, Width - Body, Height);
                g.DrawString("Fixed sidebar", label, ink, Body, 0);
                g.FillRectangle((now + 50) / 80 % 2 == 0 ? SD.Brushes.Blue : SD.Brushes.Red,
                    Body, 60, Width - Body, 260);
            }
            return frame;
        }
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(90));
        bool Continue()
        {
            if (top < 90 * Row && steps < 50) return true;
            done.Cancel();
            return false;
        }
        var timer = Stopwatch.StartNew();
        using var result = await ScrollingCaptureService.RunControlledAsync(
            new SD.Rectangle(0, 0, width, Height), null, Continue, status.Add, _ => { },
            done.Token, controls, frameSource: Grab, cursorSource: () => new SD.Point(40, 40),
            scrollInput: (delta, horizontal) =>
            {
                steps++;
                top = Math.Clamp(top - delta / 120 * 2 * Row, 0, 90 * Row);
            });
        timer.Stop();
        output.WriteLine($"steps={steps}, simulated wait={now}ms, wall={timer.ElapsedMilliseconds}ms, " +
            $"pending={exposed.Count}, waits={status.Count(s => s.Contains("Waiting"))}, " +
            $"tail={string.Join(", ", status.TakeLast(4))}");
        Assert.NotNull(result);
        Assert.Equal(page.Size, result.Size);
        Assert.Equal(45, steps);
        Assert.Equal(delayed, exposed.Count);
        Assert.Equal(45, controls.Seams.Count);
        Assert.All(controls.Seams, seam =>
        {
            Assert.Equal(2 * Row, seam.Offset);
            Assert.True(seam.Votes >= 2 && seam.Confidence > 0.5 && !seam.Ambiguous);
        });
        Assert.Contains(status, s => s.Contains($"{width} × 12800 px"));
        if (delayed == 0) Assert.InRange(now, 45 * 33, 45 * 80);
        else Assert.Contains(status, s => s.Contains("Waiting for content"));

        // Compare every document pixel, including all unique IDs, the rule
        // above each row, the sticky endpoints and all resolved text.
        int bytes = (rail ? Body : width) * 4;
        var expected = new byte[bytes];
        var actual = new byte[bytes];
        var area = new SD.Rectangle(SD.Point.Empty, page.Size);
        var a = page.LockBits(area, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        var b = result.LockBits(area, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < area.Height; y++)
            {
                Marshal.Copy(a.Scan0 + a.Stride * y, expected, 0, bytes);
                Marshal.Copy(b.Scan0 + b.Stride * y, actual, 0, bytes);
                Assert.True(expected.AsSpan().SequenceEqual(actual), $"Row {y / Row + 1}, scanline {y}");
            }
        }
        finally { page.UnlockBits(a); result.UnlockBits(b); }
    }

    [Fact]
    public void RepeatingRowsWithoutUniqueIdsCannotVoteForAJump()
    {
        using var a = new SD.Bitmap(480, 1024);
        using var b = new SD.Bitmap(480, 1024);
        for (int y = 0; y < a.Height; y++)
        {
            using var g = SD.Graphics.FromImage(a);
            using var h = SD.Graphics.FromImage(b);
            using var p = new SD.Pen(SD.Color.FromArgb(y % 192, 0, 0));
            using var q = new SD.Pen(SD.Color.FromArgb((y + 64) % 192, 0, 0));
            g.DrawLine(p, 0, y, 479, y);
            h.DrawLine(q, 0, y, 479, y);
        }
        Assert.Equal(0, ImageStitcher.FindScrollOffset(a, b));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void IndependentAnimationDoesNotMoveTheJoin(bool horizontal)
    {
        using var page = new SD.Bitmap(600, 480);
        using (var g = SD.Graphics.FromImage(page))
        {
            var rng = new Random(9471);
            using var brush = new SD.SolidBrush(SD.Color.Black);
            for (int y = 0; y < page.Height; y++)
            {
                brush.Color = SD.Color.FromArgb(rng.Next(256), rng.Next(256), rng.Next(256));
                g.FillRectangle(brush, 0, y, page.Width, 1);
            }
        }
        using var a = page.Clone(new SD.Rectangle(0, 0, 600, 400), PixelFormat.Format32bppArgb);
        using var b = page.Clone(new SD.Rectangle(0, 65, 600, 400), PixelFormat.Format32bppArgb);
        using (var g = SD.Graphics.FromImage(a)) g.FillRectangle(SD.Brushes.Blue, 175, 60, 135, 200);
        using (var g = SD.Graphics.FromImage(b)) g.FillRectangle(SD.Brushes.Red, 175, 60, 135, 200);
        if (horizontal)
        {
            a.RotateFlip(SD.RotateFlipType.Rotate270FlipNone);
            b.RotateFlip(SD.RotateFlipType.Rotate270FlipNone);
        }
        Assert.Equal(65, horizontal ? ImageStitcher.FindScrollOffsetHorizontal(a, b)
            : ImageStitcher.FindScrollOffset(a, b));
    }

    [Fact]
    public async Task DoneDuringPausePreservesTheLastViewport()
    {
        using var done = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var session = new ScrollingCaptureService.Controls();
        var status = new List<string>();
        int grabs = 0, wheels = 0;
        using var result = await ScrollingCaptureService.RunControlledAsync(
            new SD.Rectangle(0, 0, 200, 200), ScrollDirection.Vertical, () => true,
            text =>
            {
                status.Add(text);
                if (text.StartsWith("Paused")) done.Cancel();
                else session.Paused = true;
            }, _ => { }, done.Token, session, frameSource: r =>
            {
                grabs++;
                var bmp = new SD.Bitmap(r.Width, r.Height);
                bmp.SetPixel(15, 20, SD.Color.Red);
                return bmp;
            }, cursorSource: () => new SD.Point(40, 40), scrollInput: (_, _) => wheels++);
        Assert.Contains(status, text => text.StartsWith("Paused"));
        Assert.Equal(1, grabs);
        Assert.Equal(0, wheels);
        Assert.NotNull(result);
        Assert.Equal(SD.Color.Red.ToArgb(), result.GetPixel(15, 20).ToArgb());
    }

    [Fact]
    public void PauseAndResumeLeaveTheCaptureOpen()
    {
        using var bar = new ScrollControlsBar(new SD.Rectangle(0, 0, 900, 640));
        int done = 0, cancel = 0;
        bar.DoneRequested += () => done++;
        bar.CancelRequested += () => cancel++;
        bar.PerformAction(ScrollChromeAction.Start);
        bar.PerformAction(ScrollChromeAction.Pause);
        Assert.True(bar.Session.Paused);
        bar.PerformAction(ScrollChromeAction.Pause);
        Assert.False(bar.Session.Paused);
        Assert.Equal(0, done + cancel);
        bar.PerformAction(ScrollChromeAction.Done);
        Assert.Equal(1, done);
    }
}
