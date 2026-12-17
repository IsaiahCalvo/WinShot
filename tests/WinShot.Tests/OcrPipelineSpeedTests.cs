using System.Diagnostics;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Ocr;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

[CollectionDefinition(nameof(OcrPipelineSpeedTests), DisableParallelization = true)]
public sealed class OcrSpeedCollection { }

[Collection(nameof(OcrPipelineSpeedTests))]
public class OcrPipelineSpeedTests(ITestOutputHelper output)
{
    [Theory]
    [InlineData(1, 1)]
    [InlineData(137, 53)]
    [InlineData(1920, 1080)]
    public void DirectBitmapWritePreservesRowsAndReleasesLock(int width, int height)
    {
        int size = width * height * 4;
        var bytes = new byte[size + 97]; // A pooled buffer can be larger than the image.
        new Random(713).NextBytes(bytes);
        var expected = bytes[..size];
        var bitmap = NativeWinRt.CreateBgraBitmap(bytes, width, height);
        try
        {
            Assert.Equal(87, bitmap.Get<int>(6)); // Bgra8
            Assert.Equal(2, bitmap.Get<int>(7)); // Ignore
            Assert.Equal(width, bitmap.Get<int>(8));
            Assert.Equal(height, bitmap.Get<int>(9));
            Array.Clear(bytes);
            // Read back through the independent ISoftwareBitmap.CopyToBuffer API.
            using var factory = NativeWinRt.Factory("Windows.Storage.Streams.Buffer", "71AF914D-C10F-484B-BC50-14BC623B3A27");
            using var buffer = factory.Indexed(6, size);
            buffer.Set(8, size);
            bitmap.Set(18, buffer.Ptr);
            using var access = buffer.Query("905A0FEF-BC53-11DF-8C49-001E4FC686DA");
            var actual = new byte[size];
            Marshal.Copy(access.Get<nint>(3), actual, 0, size);
            Assert.True(expected.AsSpan().SequenceEqual(actual), "SoftwareBitmap changed BGRA bytes or row order.");
        }
        finally { bitmap.Close(); }
    }

    [Fact]
    public void DirectBitmapWriteRejectsShortSource()
    {
        Assert.Throws<ArgumentOutOfRangeException>(() => NativeWinRt.CreateBgraBitmap(new byte[23], 3, 2));
    }

    [Fact]
    public void NativeSnapshotRespectsSignedPitchAndPadding()
    {
        const int stride = 16;
        nint memory = Marshal.AllocHGlobal(2 * stride);
        try
        {
            for (int i = 0; i < 8; i++)
                Marshal.WriteInt32(memory, i * 4, unchecked((int)0xff000000) | i);
            using var image = new SD.Bitmap(3, 2, -stride, SD.Imaging.PixelFormat.Format32bppArgb, memory + stride);
            using var snapshot = OcrService.SnapshotAtScale(image, 1);
            Assert.Equal(24, snapshot.Bytes.Length);
            Assert.Equal(new byte[] { 4, 5, 6, 0, 1, 2 }, Enumerable.Range(0, 6).Select(i => snapshot.Pixels[4 * i]));
        }
        finally { Marshal.FreeHGlobal(memory); }
    }

    [Theory]
    [InlineData(SD.Imaging.PixelFormat.Format32bppArgb)]
    [InlineData(SD.Imaging.PixelFormat.Format32bppPArgb)]
    [InlineData(SD.Imaging.PixelFormat.Format24bppRgb)]
    public void DownsampleIncludesThinStrokesAcrossRowBoundaries(SD.Imaging.PixelFormat format)
    {
        using var image = new SD.Bitmap(8, 8, format);
        using (var g = SD.Graphics.FromImage(image))
        {
            g.Clear(format == SD.Imaging.PixelFormat.Format24bppRgb ? SD.Color.White : SD.Color.Transparent);
            g.FillRectangle(SD.Brushes.Black, 3, 0, 1, 8);
        }
        using var result = OcrService.SnapshotAtScale(image, .25);
        Assert.Equal(2, result.Width);
        Assert.Equal(2, result.Height);
        Assert.Equal(new byte[] { 191, 191, 191, 255, 255, 255, 255, 255,
                                   191, 191, 191, 255, 255, 255, 255, 255 }, result.Bytes.ToArray());
    }

    // Run this fixture on both builds with detailed console logging. Leave image
    // creation, engine warm-up and result checks outside each timed interval.
    [Theory]
    [InlineData("Horizontal", 1920, 1080, 0)]
    [InlineData("Horizontal", 400, 400, 0)]
    [InlineData("Vertical", 400, 400, 90)]
    [InlineData("Vertical", 400, 400, 270)]
    [InlineData("Inverted", 400, 400, 180)]
    [InlineData("Diagonal", 400, 400, 45)]
    [InlineData("Off-grid", 400, 400, 27)]
    [InlineData("Drawing", 620, 420, 0)]
    [InlineData("Gradient", 420, 400, 45)]
    [InlineData("Card", 420, 400, 90)]
    [InlineData("Horizontal", 3840, 2160, 0)]
    public async Task WarmCapture(string scene, int width, int height, int angle)
    {
        using var image = new SD.Bitmap(width, height);
        string[] expected = ["North Entrance"];
        using (var g = SD.Graphics.FromImage(image))
        {
            g.Clear(SD.Color.White);
            g.TextRenderingHint = SD.Text.TextRenderingHint.AntiAlias;
            using var center = new SD.StringFormat { Alignment = SD.StringAlignment.Center, LineAlignment = SD.StringAlignment.Center };
            void Label(string text, float x, float y, int degrees, int size)
            {
                using var font = new SD.Font("Segoe UI", size, SD.GraphicsUnit.Pixel);
                g.ResetTransform();
                g.TranslateTransform(x, y);
                g.RotateTransform(degrees);
                g.DrawString(text, font, scene == "Card" ? SD.Brushes.White : SD.Brushes.Black, 0, 0, center);
            }
            if (scene == "Drawing")
            {
                g.DrawRectangle(SD.Pens.Black, 10, 10, 600, 400);
                g.DrawLine(SD.Pens.Black, 385, 10, 385, 410);
                Label("Main Lobby", 230, 90, 0, 26);
                Label("West Hall", 350, 165, 90, 26);
                Label("South Exit", 240, 200, 45, 26);
                Label("North Entrance", 475, 315, 180, 22);
                expected = ["Main Lobby", "North Entrance", "South Exit", "West Hall"];
            }
            else
            {
                if (scene == "Gradient")
                {
                    var area = new SD.Rectangle(0, 0, width, height);
                    using var brush = new SD.Drawing2D.LinearGradientBrush(area,
                        SD.Color.FromArgb(255, 246, 150), SD.Color.FromArgb(52, 90, 230), 0f);
                    g.FillRectangle(brush, area);
                }
                if (scene == "Card")
                {
                    g.FillRectangle(SD.Brushes.DarkSlateBlue, 22, 24, 376, 352);
                    expected = ["Main Lobby"];
                }
                Label(expected[0], width / 2, height / 2, angle, width > 2600 ? 64 : 32);
            }
        }

        var samples = new double[5];
        for (int i = -1; i < samples.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            var result = await OcrService.ExtractAsync(image, joinLines: false);
            double ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            Assert.Equal(expected, result.Lines.Order().ToArray());
            Assert.Empty(result.QrCodes);
            if (i >= 0) samples[i] = ms;
        }
        Array.Sort(samples);
        double median = samples[samples.Length / 2];
        output.WriteLine($"{scene} {width}x{height} {angle} deg median {median:F2} ms [{string.Join(", ", samples.Select(t => t.ToString("F2")))}]");
        Assert.True(median < (scene == "Drawing" || width > 2600 ? 1000 : 500), $"{scene} median {median:F2} ms");
    }
}
