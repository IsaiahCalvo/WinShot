using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Drawing.Drawing2D;
using System.Buffers.Binary;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Recording;
using WinShot.Scrolling;
using Xunit;
using Xunit.Abstractions;

namespace WinShot.Tests;

[CollectionDefinition("Runtime speed", DisableParallelization = true)]
public class RuntimeSpeedCollection { }

[Collection("Runtime speed")]
public class RuntimeSpeedBenchmarkTests(ITestOutputHelper output)
{
    // A desktop with a textured gradient, a flat sidebar and rows of UI strokes.
    private static Bitmap Desktop(int w, int h)
    {
        var bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        var data = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, bmp.PixelFormat);
        try
        {
            var random = new Random(42);
            int[] row = new int[w];
            for (int y = 0; y < h; y++)
            {
                for (int x = 0; x < w; x++)
                {
                    int r = x * 220 / w + random.Next(32);
                    int g = y * 220 / h + random.Next(32);
                    int b = ((x + y) / 8 + random.Next(32)) & 255;
                    row[x] = unchecked((int)0xff000000) | (x < w / 4
                        ? (y % 28 < 3 && x % 100 < 75 ? 0xdddddd : 0x252525)
                        : (r << 16) | (g << 8) | b);
                }
                Marshal.Copy(row, 0, data.Scan0 + y * data.Stride, w);
            }
        }
        finally { bmp.UnlockBits(data); }
        return bmp;
    }

    private void Measure(string name, Action run, double limitMs, int batch = 1, Action? reset = null)
    {
        double[] samples = new double[5];
        reset?.Invoke();
        run();
        for (int i = 0; i < samples.Length; i++)
        {
            reset?.Invoke();
            long start = Stopwatch.GetTimestamp();
            for (int j = 0; j < batch; j++) run();
            samples[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds / batch;
        }
        Array.Sort(samples);
        output.WriteLine($"{name} {samples[2]:F6} ms");
        Assert.True(samples[2] < limitMs, $"{name} median {samples[2]:F4} ms exceeds {limitMs} ms");
    }

    [Theory]
    [InlineData(1920, 1080)]
    [InlineData(3840, 2160)]
    public void DesktopTimings(int w, int h)
    {
        using var bmp = Desktop(w, h);
        var all = new Rectangle(0, 0, w, h);
        Point center = new(w / 2, h / 2);
        System.Windows.Point point = new(center.X, center.Y);
        var loupe = typeof(FastSelectorLoupeRenderer).GetMethod("ReadTargetPixel",
            BindingFlags.Static | BindingFlags.NonPublic)!.CreateDelegate<Func<Bitmap, Point, Color>>();
        // Millisecond budgets scale with area for full-frame operations only.
        // Use a warm median to reduce noise from JIT and scheduling pauses.
        double area = (double)w * h / (1920 * 1080);
        Measure("Choose", () => ImageFormatChooser.Choose(bmp), .5, 20);
        Measure("Average", () => EyedropperSampler.Average(bmp, all), .25, 50);
        Measure("Darkest64", () => EyedropperSampler.Darkest(bmp, center, 64), .25, 50);
        Measure("SampleAt", () => EyedropperSampler.SampleAt(bmp, center), .004, 10000);
        Measure("SampleClamped", () => EyedropperSampler.SampleClamped(bmp, point), .004, 10000);
        Measure("Loupe", () => loupe(bmp, center), .004, 10000);
        Measure("Dominant", () => StationaryViewportCompositor.DominantColor(bmp), 6 * area);
        Measure("Signature", () => FrameSignature.Build(bmp), 35 * area);
        Bitmap? work = null;
        void Reset() { work?.Dispose(); work = bmp.Clone(all, bmp.PixelFormat); }
        try
        {
            Measure("Pixelate12", () => BitmapEffects.PixelateRandomized(work!, all, 23), 50 * area, reset: Reset);
            Measure("Blur6", () => BitmapEffects.Blur(work!, all), 90 * area, reset: Reset);
        }
        finally { work?.Dispose(); }
        using var gif = new GifEncoder(Stream.Null, w, h, 15);
        Measure("GIF", () => gif.AddFrame(bmp), 140 * area);
        var indices = (byte[])typeof(GifEncoder).GetField("_indices", BindingFlags.NonPublic |
            BindingFlags.Instance)!.GetValue(gif)!;
        var lzw = typeof(GifEncoder).GetMethod("WriteLzwImageData", BindingFlags.NonPublic |
            BindingFlags.Instance)!.CreateDelegate<Action<byte[], int>>(gif);
        Measure("LZW", () => lzw(indices, indices.Length), 80 * area);
        var data = bmp.LockBits(all, ImageLockMode.ReadOnly, bmp.PixelFormat);
        try { Measure("PNG", () => FastPngEncoder.Write(data, Stream.Null), 135 * area); }
        finally { bmp.UnlockBits(data); }
    }

    [Theory]
    [InlineData(PixelFormat.Format32bppArgb)]
    [InlineData(PixelFormat.Format24bppRgb)]
    [InlineData(PixelFormat.Format32bppRgb)]
    [InlineData(PixelFormat.Format32bppPArgb)]
    public void PickerAndFormatMatchGetPixel(PixelFormat format)
    {
        using var source = Desktop(409, 301);
        using var bmp = source.Clone(new Rectangle(0, 0, 409, 301), format);
        bmp.SetPixel(0, 300, Color.FromArgb(148, 5, 33, 40));
        Point pt = new(-100, 309);
        var expected = bmp.GetPixel(0, 300);
        Assert.Equal(expected.ToArgb(), EyedropperSampler.SampleAt(bmp, pt).ToArgb());
        var clamped = EyedropperSampler.SampleClamped(bmp, new System.Windows.Point(pt.X, pt.Y));
        Assert.Equal((expected.R, expected.G, expected.B), (clamped.R, clamped.G, clamped.B));
        var loupe = typeof(FastSelectorLoupeRenderer).GetMethod("ReadTargetPixel",
            BindingFlags.Static | BindingFlags.NonPublic)!.CreateDelegate<Func<Bitmap, Point, Color>>();
        Assert.Equal(expected.ToArgb(), loupe(bmp, pt).ToArgb());

        var rect = new Rectangle(-7, 27, 387, 320);
        int r = 0, g = 0, b = 0, count = 0;
        for (int y = 27; y < 301; y += 274 / 64)
        for (int x = 0; x < 380; x += 380 / 64)
        {
            var p = bmp.GetPixel(x, y);
            r += p.R; g += p.G; b += p.B; count++;
        }
        Assert.Equal(Color.FromArgb(r / count, g / count, b / count).ToArgb(),
            EyedropperSampler.Average(bmp, rect).ToArgb());
        var darkest = (from y in Enumerable.Range(279, 22)
                       from x in Enumerable.Range(0, 20)
                       let c = bmp.GetPixel(x, y)
                       orderby .2126 * c.R + .7152 * c.G + .0722 * c.B
                       select c).First();
        Assert.Equal(darkest.ToArgb(), EyedropperSampler.Darkest(bmp, new Point(0, 299), 40).ToArgb());

        string ReferenceChoice()
        {
            var colors = new HashSet<int>();
            int n = 0;
            for (int y = 0; y < bmp.Height; y += 4)
            for (int x = 0; x < bmp.Width; x += 4)
            {
                Color c = bmp.GetPixel(x, y);
                if (Image.IsAlphaPixelFormat(bmp.PixelFormat) && c.A < 255) return "png";
                colors.Add((c.R >> 3) * 1024 + (c.G >> 3) * 32 + (c.B >> 3));
                n++;
            }
            return colors.Count / (double)n < .18 ? "png" : "jpg";
        }
        Assert.Equal(ReferenceChoice(), ImageFormatChooser.Choose(bmp));
        bmp.SetPixel(0, 300, Color.Black);
        bmp.SetPixel(1, 1, Color.Transparent); // off grid
        Assert.Equal(ReferenceChoice(), ImageFormatChooser.Choose(bmp));
    }

    [Fact]
    public void DominantColorUsesFirstSeenBinWhenCountsTie()
    {
        using var bmp = new Bitmap(16, 4);
        bmp.SetPixel(0, 0, Color.Red);
        bmp.SetPixel(4, 0, Color.Black);
        bmp.SetPixel(8, 0, Color.Black);
        bmp.SetPixel(12, 0, Color.FromArgb(248, 7, 3));
        Assert.Equal(Color.FromArgb(252, 4, 4), StationaryViewportCompositor.DominantColor(bmp));
    }

    [Fact]
    public void GifFramesDecodeWithExactSmallPaletteAndBoundedPhotoError()
    {
        const int w = 514, h = 375;
        using var photo = Desktop(w, h);
        using var indexed = new Bitmap(w, h);
        var random = new Random(44);
        for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++)
            indexed.SetPixel(x, y, Color.FromArgb(random.Next(256), 17, 42));
        using var stream = new MemoryStream();
        using var encoder = new GifEncoder(stream, w, h, 10);
        encoder.AddFrame(photo);
        encoder.AddFrame(indexed);
        encoder.AddFrame(photo);
        encoder.Finish();
        stream.Position = 0;
        using var image = (Bitmap)Image.FromStream(stream, false, true);
        Assert.Equal(3, image.GetFrameCount(FrameDimension.Time));
        int[]? first = null;
        for (int i = 0; i < 3; i++)
        {
            image.SelectActiveFrame(FrameDimension.Time, i);
            int[] decoded = Pixels(image);
            if (i == 1) Assert.Equal(Pixels(indexed), decoded);
            else if (i == 2) Assert.Equal(first!, decoded);
            else
            {
                first = decoded;
                int[] original = Pixels(photo);
                long error = 0;
                for (int j = 0; j < original.Length; j++)
                    for (int shift = 0; shift < 24; shift += 8)
                        error += Math.Abs((byte)(original[j] >> shift) - (byte)(decoded[j] >> shift));
                Assert.True(error / (3.0 * w * h) < 14);
            }
        }
        using var copy = new MemoryStream(stream.ToArray());
        var wic = new System.Windows.Media.Imaging.GifBitmapDecoder(copy,
            System.Windows.Media.Imaging.BitmapCreateOptions.PreservePixelFormat,
            System.Windows.Media.Imaging.BitmapCacheOption.OnLoad);
        Assert.Equal(3, wic.Frames.Count);
        var converted = new System.Windows.Media.Imaging.FormatConvertedBitmap(wic.Frames[1],
            System.Windows.Media.PixelFormats.Bgra32, null, 0);
        int[] pixels = new int[w * h];
        converted.CopyPixels(pixels, w * 4, 0);
        Assert.Equal(Pixels(indexed), pixels);
    }

    [Fact]
    public void BottomUpRowsAndPaddingStayInsideTheBitmap()
    {
        const int w = 147, h = 49, pitch = w + 5;
        int[] storage = new int[pitch * h];
        Array.Fill(storage, -12345);
        var handle = GCHandle.Alloc(storage, GCHandleType.Pinned);
        try
        {
            using var bottomUp = new Bitmap(w, h, -pitch * 4, PixelFormat.Format32bppArgb,
                handle.AddrOfPinnedObject() + (h - 1) * pitch * 4);
            using var regular = Desktop(w, h);
            int[] original = Pixels(regular);
            for (int y = 0; y < h; y++)
                Array.Copy(original, y * w, storage, (h - 1 - y) * pitch, w);
            var all = new Rectangle(0, 0, w, h);
            Assert.Equal(FrameSignature.Build(regular).RowHash, FrameSignature.Build(bottomUp).RowHash);
            Assert.Equal(ImageFormatChooser.Choose(regular), ImageFormatChooser.Choose(bottomUp));
            Assert.Equal(EyedropperSampler.Average(regular, all), EyedropperSampler.Average(bottomUp, all));
            Assert.Equal(StationaryViewportCompositor.DominantColor(regular),
                StationaryViewportCompositor.DominantColor(bottomUp));
            byte[] Encode(Bitmap frame)
            {
                using var bytes = new MemoryStream();
                using var gif = new GifEncoder(bytes, w, h, 10);
                gif.AddFrame(frame);
                gif.Finish();
                return bytes.ToArray();
            }
            Assert.Equal(Encode(regular), Encode(bottomUp));
            BitmapEffects.Blur(regular, all);
            BitmapEffects.Blur(bottomUp, all);
            Assert.Equal(Pixels(regular), Pixels(bottomUp));
            for (int y = 0; y < h; y++)
            for (int x = w; x < pitch; x++)
                Assert.Equal(-12345, storage[y * pitch + x]);
        }
        finally { handle.Free(); }
    }

    [Theory]
    [InlineData(3, 5)]
    [InlineData(1921, 1200)]
    [InlineData(1023, 475)]
    public void PngMatchesEveryPixelAndChunkCrc(int w, int h)
    {
        using var bmp = Desktop(w, h);
        if (w == 1023)
        {
            // Incompressible RGBA forces expansion in the fixed-size output stream.
            var rng = new Random(9);
            var noise = new byte[w * 4];
            var bits = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, bmp.PixelFormat);
            try
            {
                for (int y = 0; y < h; y++)
                {
                    rng.NextBytes(noise);
                    Marshal.Copy(noise, 0, bits.Scan0 + y * bits.Stride, noise.Length);
                }
            }
            finally { bmp.UnlockBits(bits); }
        }
        bmp.SetPixel(w - 1, h - 1, Color.FromArgb(122, 34, 55, 66));
        using var encoded = new MemoryStream();
        var data = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, bmp.PixelFormat);
        try { FastPngEncoder.Write(data, encoded); }
        finally { bmp.UnlockBits(data); }
        var bytes = encoded.GetBuffer().AsSpan(0, (int)encoded.Length);
        int idat = 0;
        for (int offset = 8; offset < bytes.Length;)
        {
            int size = BinaryPrimitives.ReadInt32BigEndian(bytes[offset..]);
            var chunk = bytes.Slice(offset + 4, size + 4);
            if (chunk.StartsWith("IDAT"u8)) idat++;
            uint crc = uint.MaxValue;
            foreach (byte value in chunk)
            {
                crc ^= value;
                for (int bit = 0; bit < 8; bit++)
                    crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0u : 0xedb88320u);
            }
            Assert.Equal(~crc, BinaryPrimitives.ReadUInt32BigEndian(bytes[(offset + 8 + size)..]));
            offset += size + 12;
        }
        Assert.True(w switch { 3 => idat == 1, 1023 => idat > 1, _ => idat > 8 });
        encoded.Position = 0;
        using var result = (Bitmap)Image.FromStream(encoded, false, true);
        Assert.Equal(Pixels(bmp), Pixels(result));
    }

    private static int[] Pixels(Bitmap bitmap)
    {
        int w = bitmap.Width, h = bitmap.Height;
        var pixels = new int[w * h];
        var data = bitmap.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < h; y++)
                Marshal.Copy(data.Scan0 + y * data.Stride, pixels, y * w, w);
        }
        finally { bitmap.UnlockBits(data); }
        return pixels;
    }

    [Theory]
    [InlineData(2, 3, 6)]
    [InlineData(55, 23, 1)]
    [InlineData(512, 261, 6)]
    [InlineData(267, 7, 155)]
    [InlineData(3, 300, 400)]
    public void BlurMatchesIntegerBoxesIncludingAlphaAndMargins(int w, int h, int radius)
    {
        using var bmp = Desktop(w + 2, h + 2);
        bmp.SetPixel(1, 1, Color.FromArgb(0, 65, 23, 99));
        bmp.SetPixel(w, h, Color.FromArgb(133, 28, 129, 255));
        int[] expected = Pixels(bmp);
        int stride = bmp.Width;
        for (int pass = 0; pass < 6; pass++)
        {
            int[] prior = (int[])expected.Clone();
            bool horizontal = pass % 2 == 0;
            for (int y = 1; y <= h; y++)
            for (int x = 1; x <= w; x++)
            {
                int start = Math.Max(-radius, 1 - (horizontal ? x : y));
                int end = Math.Min(radius, horizontal ? w - x : h - y);
                int pos = y * stride + x;
                int pixel = 0;
                for (int shift = 0; shift < 32; shift += 8)
                {
                    int sum = 0;
                    for (int k = start; k <= end; k++)
                        sum += (prior[pos + k * (horizontal ? 1 : stride)] >> shift) & 255;
                    pixel |= (sum / (end - start + 1)) << shift;
                }
                expected[pos] = pixel;
            }
        }
        BitmapEffects.Blur(bmp, new Rectangle(1, 1, w, h), radius);
        Assert.Equal(expected, Pixels(bmp));
    }

    [Fact]
    public void PixelateMatchesSeededGetAndSetPixel()
    {
        using var bmp = Desktop(103, 79);
        bmp.SetPixel(23, 45, Color.Transparent);
        using var expected = (Bitmap)bmp.Clone();
        var rect = new Rectangle(3, 4, 96, 72);
        using var small = new Bitmap(8, 6);
        using (var g = Graphics.FromImage(small))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBilinear;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.DrawImage(expected, new Rectangle(0, 0, 8, 6), rect, GraphicsUnit.Pixel);
        }
        var rng = new Random(44);
        for (int y = 0; y < 6; y++)
        for (int x = 0; x < 8; x++)
        {
            Color p = small.GetPixel(x, y);
            int shift = rng.Next(-26, 27);
            int Jitter(byte c) => Math.Clamp(c + shift + rng.Next(-12, 13), 0, 255);
            small.SetPixel(x, y, Color.FromArgb(p.A, Jitter(p.R), Jitter(p.G), Jitter(p.B)));
        }
        using (var g = Graphics.FromImage(expected))
        {
            g.InterpolationMode = InterpolationMode.NearestNeighbor;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.CompositingMode = CompositingMode.SourceCopy;
            g.DrawImage(small, rect, new Rectangle(0, 0, 8, 6), GraphicsUnit.Pixel);
        }
        BitmapEffects.PixelateRandomized(bmp, rect, 44);
        Assert.Equal(Pixels(expected), Pixels(bmp));
    }

    [Theory]
    [InlineData(1, 9)]
    [InlineData(2, 5)]
    [InlineData(71, 29)]
    [InlineData(717, 455)]
    public void SignatureMatchesEveryScalarField(int w, int h)
    {
        using var bmp = Desktop(w, h);
        bmp.SetPixel(w / 2, h / 2, Color.FromArgb(17, 19, 37, 77));
        var actual = FrameSignature.Build(bmp, 57, 39);
        int left = Math.Max(FrameSignature.SideMargin(w), 57);
        int right = w - Math.Max(FrameSignature.SideMargin(w), 39);
        if (left >= right) { left = 0; right = w; }
        int span = right - left, length = Math.Max(1, span / 3);
        int[] previous = new int[w], pixels = Pixels(bmp);
        const ulong initial = 14695981039346656037UL, prime = 1099511628211UL;
        for (int y = 0; y < h; y++)
        {
            ulong hash = initial;
            ulong[] strips = [initial, initial, initial];
            int[] sums = new int[3], grads = new int[3], counts = new int[3];
            for (int x = left; x < right; x++)
            {
                int s = Math.Min(2, (x - left) / length);
                int pixel = pixels[y * w + x];
                for (int c = 0; c < 4; c++)
                {
                    byte value = (byte)(pixel >> (c * 8));
                    hash = (hash ^ value) * prime;
                    if (c != 3) strips[s] = (strips[s] ^ value) * prime;
                }
                var color = Color.FromArgb(pixel);
                int l = (color.R * 77 + color.G * 151 + color.B * 28) >> 8;
                sums[s] += l;
                if (y > 0) grads[s] += Math.Abs(l - previous[x]);
                previous[x] = l;
                counts[s]++;
            }
            Assert.Equal(hash, actual.RowHash[y]);
            Assert.Equal(sums.Sum() / (float)span, actual.Mean[y]);
            Assert.Equal(grads.Sum() / (float)span, actual.Energy[y]);
            for (int s = 0; s < 3; s++)
            {
                Assert.Equal(strips[s], actual.StripHash[s][y]);
                Assert.Equal(sums[s] / (float)Math.Max(1, counts[s]), actual.StripMean[s][y]);
                Assert.Equal(grads[s] / (float)Math.Max(1, counts[s]), actual.StripEnergy[s][y]);
            }
        }
    }
}
