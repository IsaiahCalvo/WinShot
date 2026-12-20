using System.Diagnostics;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

public sealed class ScrollingPipelineSpeedTests(ITestOutputHelper output)
{
    [Theory]
    [InlineData("Tall vertical", 21, 105, 2360)]
    [InlineData("Horizontal", 18, 41, 1057)]
    [InlineData("Sticky header", 12, 37, 667)]
    [InlineData("Animated sidebar", 5, 135, 900)]
    public async Task StitchSequence(string scene, int count, int step, int expectedLength)
    {
        bool horizontal = scene == "Horizontal";
        var time = new double[7];
        var bytes = new long[time.Length];
        string? fingerprint = null;
        for (int sample = -2; sample < time.Length; sample++)
        {
            using var stop = new CancellationTokenSource();
            var frames = Enumerable.Range(0, count + 1)
                .Select(i => CreateFrame(scene, Math.Min(i, count - 1), step)).ToArray();
            var region = new SD.Rectangle(SD.Point.Empty, frames[0].Size);
            int next = 0;
            SD.Bitmap Grab(SD.Rectangle _)
            {
                if (next == count) stop.Cancel();
                return frames[next++];
            }

            try
            {
                var controls = new ScrollingCaptureService.Controls { AdvanceTime = _ => { } };
                long allocations = GC.GetTotalAllocatedBytes(precise: true);
                long start = Stopwatch.GetTimestamp();
                using var stitched = await ScrollingCaptureService.RunControlledAsync(region,
                    horizontal ? ScrollDirection.Horizontal : ScrollDirection.Vertical,
                    () => false, _ => { }, _ => { }, stop.Token, controls, frameSource: Grab);
                double elapsed = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                long allocated = GC.GetTotalAllocatedBytes(precise: true) - allocations;

                Assert.NotNull(stitched);
                int length = horizontal ? stitched.Width : stitched.Height;
                if (scene == "Animated sidebar") Assert.InRange(length, expectedLength - 48, expectedLength);
                else Assert.Equal(expectedLength, length);
                if (sample == -2) fingerprint = Fingerprint(stitched);
                if (sample == time.Length - 1) Assert.Equal(fingerprint, Fingerprint(stitched));
                if (sample < 0) continue;
                time[sample] = elapsed;
                bytes[sample] = allocated;
            }
            finally
            {
                // The capture loop owns any frame it takes from Grab.
                while (next < frames.Length) frames[next++].Dispose();
            }
        }
        Array.Sort(time);
        Array.Sort(bytes);
        output.WriteLine($"{scene}: median {time[time.Length / 2]:F3} ms, {bytes[bytes.Length / 2]} managed bytes " +
            $"[{string.Join(", ", time.Select(t => t.ToString("F3")))}]");
        output.WriteLine($"{scene}: pixels {fingerprint}");
    }

    private static string Fingerprint(SD.Bitmap bitmap)
    {
        var data = bitmap.LockBits(new SD.Rectangle(SD.Point.Empty, bitmap.Size),
            ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var row = new byte[bitmap.Width * 4];
            for (int y = 0; y < bitmap.Height; y++)
            {
                Marshal.Copy(data.Scan0 + y * data.Stride, row, 0, row.Length);
                hash.AppendData(row);
            }
            return Convert.ToHexString(hash.GetHashAndReset());
        }
        finally { bitmap.UnlockBits(data); }
    }

    private static SD.Bitmap CreateFrame(string scene, int index, int step)
    {
        int position = index * step;
        if (scene == "Horizontal") return ScrollingFixedRegionTests.MakeHorizontalFrame(position, 26, 48, index);
        if (scene == "Sticky header") return ScrollingFixedRegionTests.MakeVerticalFrame(position, 30, 58, index, true, true);
        if (scene != "Animated sidebar") return ScrollingFixedRegionTests.MakeVerticalFrame(position, 0, 0, index, false, false);

        var frame = ScrollingSidebarNccRegressionTests.MakeJitteredFrame(position, index);
        using var graphics = SD.Graphics.FromImage(frame);
        graphics.FillRectangle(index % 2 == 0 ? SD.Brushes.Coral : SD.Brushes.DarkBlue, 590, 15, 32, 28);
        return frame;
    }
}
