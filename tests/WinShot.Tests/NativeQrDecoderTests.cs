using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Drawing;
using WinShot.Ocr;
using Xunit;
using Xunit.Abstractions;
using ZXing;
using ZXing.Common;
using ZXing.QrCode;
using ZXing.QrCode.Internal;
using BgraSnapshot = WinShot.Ocr.OcrService.BgraSnapshot;

namespace WinShot.Tests;

[Collection("Capture benchmarks")]
public sealed class NativeQrDecoderTests(ITestOutputHelper output)
{
    private const string Url = "https://example.org/qr?room=2&level=3";

    private static BitMatrix Symbol(string text, int version, string level, int mask = 0,
        string? charset = null, bool gs1 = false)
    {
        var hints = new Dictionary<EncodeHintType, object>
        {
            [EncodeHintType.QR_VERSION] = version,
            [EncodeHintType.QR_MASK_PATTERN] = mask,
            [EncodeHintType.ERROR_CORRECTION] = level switch
            {
                "L" => ErrorCorrectionLevel.L, "M" => ErrorCorrectionLevel.M,
                "Q" => ErrorCorrectionLevel.Q, _ => ErrorCorrectionLevel.H
            },
            [EncodeHintType.GS1_FORMAT] = gs1,
            [EncodeHintType.MARGIN] = 0
        };
        if (charset != null) hints[EncodeHintType.CHARACTER_SET] = charset;
        var matrix = new QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 0, 0, hints);
        Assert.Equal(17 + 4 * version, matrix.Width);
        return matrix;
    }

    // Inverse warp an independent writer's module grid. Supersampling simulates
    // antialiased screenshots without going through production image transforms.
    private static BgraSnapshot Render(BitMatrix matrix, int size, double angle = 0, bool inverted = false,
        double perspective = 0, int samples = 1, int noise = 0, bool gradient = false)
    {
        double cos = Math.Cos(angle * Math.PI / 180), sin = Math.Sin(angle * Math.PI / 180);
        double scale = (matrix.Width + 8) * (Math.Abs(cos) + Math.Abs(sin)) / size;
        var random = new Random(42);
        var pixels = new byte[size * size * 4];
        for (int y = 0; y < size; y++)
        for (int x = 0; x < size; x++)
        {
            int black = 0;
            for (int j = 0; j < samples; j++)
            for (int i = 0; i < samples; i++)
            {
                double px = (x + (i + .5) / samples - size * .5) * scale;
                double py = (y + (j + .5) / samples - size * .5) * scale;
                double w = 1 - perspective * (px + .4 * py) / matrix.Width;
                int xx = (int)Math.Floor((cos * px + sin * py) / w + matrix.Width * .5);
                int yy = (int)Math.Floor((cos * py - sin * px) / w + matrix.Width * .5);
                if ((uint)xx < matrix.Width && (uint)yy < matrix.Width && matrix[xx, yy]) black++;
            }
            int value = 255 * black / (samples * samples);
            if (!inverted) value = 255 - value;
            if (gradient) value = 12 + 150 * x / size + value / 3;
            if (noise > 0) value += random.Next(-noise, noise + 1);
            int index = (y * size + x) * 4;
            pixels[index] = pixels[index + 1] = pixels[index + 2] = (byte)Math.Clamp(value, 0, 255);
            pixels[index + 3] = 255;
        }
        return new(pixels, size, size);
    }

    public static IEnumerable<object[]> Versions()
    {
        for (int version = 1; version <= 40; version++)
        foreach (string level in new[] { "L", "M", "Q", "H" })
            yield return [version, level];
    }

    [Theory]
    [MemberData(nameof(Versions))]
    public void AllVersionsAndLevels(int version, string level)
    {
        string text = version == 1 ? "012345678901" : $"V{version} {level} 1234";
        var symbol = Symbol(text, version, level, version % 8);
        int size = (symbol.Width + 8) * 3;
        var hit = NativeQrDecoder.DecodeFast(Render(symbol, size));
        Assert.Equal(text, hit?.Text);
        Assert.Equal(new Rectangle(12, 12, size - 24, size - 24), hit?.Bounds);
    }

    [Theory]
    [InlineData("012345678901234567890", 1, 120, 0, false)]
    [InlineData("ABC:42%/$*+-.", 2, 120, 90, false)]
    [InlineData("café", 3, 260, 180, true)]
    [InlineData(Url, 5, 260, 270, false)]
    [InlineData(Url, 7, 260, 15, false)]
    [InlineData(Url, 10, 600, 35, true)]
    [InlineData("日本語 / café 🧭!? #42", 5, 260, 35, false, "UTF-8")]
    [InlineData("漢字東京", 3, 260, 0, false, "Shift_JIS")]
    [InlineData("202612170000", 1, 120, 35, true)]
    [InlineData(Url, 10, 120, 0, false)]
    [InlineData(Url, 5, 600, 45, false)]
    public void ScalesAnglesAndSegments(string text, int version, int size, int angle, bool inverted, string? charset = null)
    {
        System.Text.Encoding.RegisterProvider(System.Text.CodePagesEncodingProvider.Instance);
        var image = Render(Symbol(text, version, "M", 3, charset), size, angle, inverted, samples: 3);
        Assert.Equal(text, NativeQrDecoder.DecodeFast(image)?.Text);
    }

    [Theory]
    [InlineData(3, .10)]
    [InlineData(7, -.12)]
    [InlineData(10, .12)]
    public void Perspective(int version, double perspective)
    {
        var image = Render(Symbol("projective", version, "Q"), 460, 15, perspective: perspective, samples: 2);
        Assert.Equal("projective", NativeQrDecoder.DecodeDeep(image)?.Text);
    }

    [Fact]
    public void LocalThresholdOnShadedPaper()
    {
        var image = Render(Symbol(Url, 5, "M"), 260, gradient: true, noise: 4);
        Assert.Equal(Url, NativeQrDecoder.DecodeDeep(image)?.Text);
    }

    [Fact]
    public void CorrectsDamagedFormatVersionAndPayload()
    {
        var symbol = Symbol(Url, 7, "H", 7);
        int n = symbol.Width;
        for (int i = 0; i < 3; i++)
        {
            symbol.flip(8, i);
            symbol.flip(n - 1 - i, 8);
            symbol.flip(n - 11 + i, 0);
            symbol.flip(0, n - 11 + i);
        }
        for (int i = 0; i < 26; i++) symbol.flip(n - 1 - 2 * (i / 8), n - 1 - 4 * (i % 8));
        var image = Render(symbol, 360, samples: 2, noise: 45);
        Assert.Equal(Url, NativeQrDecoder.DecodeFast(image)?.Text);
    }

    [Fact]
    public void RejectsTooManyErrors()
    {
        var symbol = Symbol("123", 1, "L");
        for (int i = 0; i < 4; i++) symbol.flip(20, 20 - i * 3);
        symbol.flip(18, 11);
        var image = Render(symbol, 290);
        Assert.Null(NativeQrDecoder.DecodeDeep(image));
    }

    [Fact]
    public void Fnc1ConvertsSeparatorsAndEscapedPercent()
    {
        var image = Render(Symbol("ABC%42%%XYZ", 3, "Q", gs1: true), 260);
        Assert.Equal("ABC\u001d42%XYZ", NativeQrDecoder.DecodeFast(image)?.Text);
    }

    [Theory]
    [InlineData(1, 0, 1)]
    [InlineData(7, 0, 1)]
    [InlineData(20, 15, 4)]
    [InlineData(27, 35, 4)]
    [InlineData(40, 15, 3)]
    [InlineData(40, 0, 2)]
    public void DensePayloadAcrossBlocks(int version, int angle, int pitch)
    {
        string text = string.Concat(Enumerable.Repeat("a!0.?", version == 1 ? 1 : version * version / 4));
        var symbol = Symbol(text, version, "L", 5);
        var image = Render(symbol, (symbol.Width + 8) * pitch, angle);
        Assert.Equal(text, NativeQrDecoder.DecodeFast(image)?.Text);
    }

    [Theory]
    [InlineData(1, 15, 120)]
    [InlineData(2, 35, 120)]
    [InlineData(3, 15, 120)]
    [InlineData(5, 35, 120)]
    [InlineData(7, 15, 120)]
    [InlineData(10, 35, 260)]
    public void SmallAntialiasedCodes(int version, int angle, int size)
    {
        var symbol = Symbol("QR42", version, "H", 1);
        var image = Render(symbol, size, angle, samples: 4, noise: 8);
        Assert.Equal("QR42", NativeQrDecoder.DecodeFast(image)?.Text);
    }

    [Theory]
    [InlineData("café", "ISO-8859-1")]
    [InlineData("café", "UTF-8")]
    [InlineData("Текст", "windows-1251")]
    public void ByteEncoding(string text, string charset)
    {
        System.Text.Encoding.RegisterProvider(System.Text.CodePagesEncodingProvider.Instance);
        var symbol = Symbol(text, 2, "Q", 4, charset);
        Assert.Equal(text, NativeQrDecoder.DecodeFast(Render(symbol, 165))?.Text);
    }

    [Fact]
    public void BlankAndTruncatedInputs()
    {
        Assert.Null(NativeQrDecoder.DecodeDeep(new(new byte[320 * 200 * 4], 320, 200)));
        Assert.Null(NativeQrDecoder.DecodeFast(new(new byte[20 * 30 * 4], 20, 30)));
        Assert.Null(NativeQrDecoder.Segments([0x40, 0x30], 1));
        Assert.Null(NativeQrDecoder.Segments([0x71], 1));
        Assert.Null(NativeQrDecoder.Segments([0x80, 0x30], 1));
    }

    private static BgraSnapshot Page(bool withQr)
    {
        var pixels = new byte[1920 * 1080 * 4];
        using var bitmap = new Bitmap(1920, 1080);
        using (var g = Graphics.FromImage(bitmap))
        using (var font = new Font("Segoe UI", 23, GraphicsUnit.Pixel))
        {
            g.Clear(Color.White);
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;
            for (int y = 40; y < 1040; y += 38)
                g.DrawString($"Room {y}   Main lobby   South entrance   Office hours 8:00 AM to 4:30 PM   Directions and visitor check-in",
                    font, Brushes.Black, 30, y);
        }
        var data = bitmap.LockBits(new Rectangle(0, 0, 1920, 1080),
            System.Drawing.Imaging.ImageLockMode.ReadOnly, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        try { Marshal.Copy(data.Scan0, pixels, 0, pixels.Length); }
        finally { bitmap.UnlockBits(data); }
        if (withQr)
        {
            var code = Render(Symbol(Url, 5, "Q"), 270);
            for (int y = 0; y < code.Height; y++)
                Buffer.BlockCopy(code.Pixels, y * 270 * 4, pixels, ((y + 321) * 1920 + 1410) * 4, 270 * 4);
        }
        return new(pixels, 1920, 1080);
    }

    [Fact]
    public void DeepQrScanSuppliesBoundsForGarbageOcrLines()
    {
        var image = Render(Symbol(Url, 5, "M"), 460, gradient: true, noise: 4);
        Assert.Null(NativeQrDecoder.DecodeFast(image));
        var qr = Assert.IsType<QrDetection>(OcrService.DetectQr(image, out _));
        Assert.Equal(Url, qr.Text);

        var outside = new OcrTextWord("Keep this", new Rectangle(0, 0, 20, 15), 0);
        var inside = new OcrTextWord("bll 1l", new Rectangle(qr.Bounds.X + 10, qr.Bounds.Y + 10, 30, 10), 1);
        var lines = OcrService.FilterLinesInsideQrBoxes(new[] { outside, inside }, line => line.Box, [qr.Bounds]);
        Assert.Equal(outside, Assert.Single(lines));
    }

    [Fact]
    public void MasksOnlySymbolAndPreservesSource()
    {
        var image = Page(true);
        var qr = Assert.IsType<QrDetection>(NativeQrDecoder.DecodeFast(image));
        Assert.Equal(new Rectangle(1434, 345, 222, 222), qr.Bounds);
        int before = (345 * 1920 + 1433) * 4;
        image.Pixels[before] = 23;
        var clean = OcrService.WithoutQr(image, qr);
        Assert.Equal(23, clean.Pixels[before]);
        Assert.Equal(0, image.Pixels[before + 4]);
        Assert.Equal(255, clean.Pixels[before + 4]);
        Assert.Null(NativeQrDecoder.DecodeFast(clean));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CaptureWithoutLanguagePackKeepsQrFallback(bool withQr)
    {
        // Simulate the cached outcome of Windows failing to create an OCR engine.
        // Leave the machine's installed languages alone.
        const BindingFlags flags = BindingFlags.Static | BindingFlags.NonPublic;
        var fields = new[] { "_engine", "_engineLanguage", "_engineInitialized" }
            .Select(name => typeof(OcrService).GetField(name, flags)!).ToArray();
        var saved = fields.Select(field => field.GetValue(null)).ToArray();
        var image = withQr ? Render(Symbol(Url, 5, "M"), 460, gradient: true, noise: 4) : null;
        using var bitmap = new Bitmap(image?.Width ?? 64, image?.Height ?? 64);
        if (image is not null)
        {
            Assert.Null(NativeQrDecoder.DecodeFast(image));
            var bounds = new Rectangle(Point.Empty, bitmap.Size);
            var data = bitmap.LockBits(bounds, System.Drawing.Imaging.ImageLockMode.WriteOnly, bitmap.PixelFormat);
            try
            {
                for (int y = 0; y < bitmap.Height; y++)
                    Marshal.Copy(image.Pixels, y * bitmap.Width * 4, data.Scan0 + y * data.Stride, bitmap.Width * 4);
            }
            finally { bitmap.UnlockBits(data); }
        }

        try
        {
            fields[0].SetValue(null, null);
            fields[1].SetValue(null, OcrService.PreferredLanguage);
            fields[2].SetValue(null, true);
            if (withQr)
            {
                var result = await OcrService.ExtractAsync(bitmap, joinLines: false);
                Assert.Equal(Url, Assert.Single(result.QrCodes));
                Assert.Empty(result.Lines);
            }
            else
            {
                await Assert.ThrowsAsync<OcrUnavailableException>(() => OcrService.ExtractAsync(bitmap, joinLines: false));
            }
        }
        finally
        {
            for (int i = 0; i < fields.Length; i++) fields[i].SetValue(null, saved[i]);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void BenchmarkDeepScan(bool shadedSymbol)
    {
        var image = shadedSymbol ? Render(Symbol(Url, 5, "M"), 460, gradient: true, noise: 4) : Page(false);
        string? expected = shadedSymbol ? Url : null;
        var samples = new double[15];
        for (int i = -5; i < samples.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            var hit = NativeQrDecoder.DecodeDeep(image);
            double ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            Assert.Equal(expected, hit?.Text);
            if (i >= 0) samples[i] = ms;
        }
        Array.Sort(samples);
        output.WriteLine($"Deep QR shaded symbol={shadedSymbol}: median {samples[samples.Length / 2]:F3} ms");
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Benchmark1080p(bool withQr)
    {
        var image = Page(withQr);
        var reader = new BarcodeReaderGeneric();
        reader.Options.PossibleFormats = [BarcodeFormat.QR_CODE, BarcodeFormat.DATA_MATRIX, BarcodeFormat.AZTEC];
        string? Baseline() => reader.Decode(image.Pixels, image.Width, image.Height, RGBLuminanceSource.BitmapFormat.BGRA32)?.Text;
        string? Previous()
        {
            var source = new RGBLuminanceSource(image.Pixels, image.Width, image.Height,
                RGBLuminanceSource.BitmapFormat.BGRA32);
            var qr = new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(source)));
            return qr?.Text ?? reader.Decode(source)?.Text;
        }
        string? Native() => NativeQrDecoder.DecodeFast(image)?.Text;
        string? expected = withQr ? Url : null;
        Assert.Equal(expected, Native());
        Assert.Equal(expected, Baseline());
        Assert.Equal(expected, Previous());

        static double Median(Func<string?> decode, int repeats)
        {
            double[] timings = new double[21];
            for (int i = -5; i < timings.Length; i++)
            {
                long start = Stopwatch.GetTimestamp();
                for (int j = 0; j < repeats; j++) decode();
                if (i >= 0) timings[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds / repeats;
            }
            Array.Sort(timings);
            return timings[timings.Length / 2];
        }

        // Warm the tiered JIT before comparing steady-state scan times.
        for (int i = 0; i < 512; i++) Native();
        double previous = Median(Previous, 1), baseline = Median(Baseline, 1), native = Median(Native, 10);
        output.WriteLine($"1080p QR={withQr} previous median={previous:F3} ms speedup={previous / native:F1}x");
        long startBytes = GC.GetAllocatedBytesForCurrentThread();
        for (int i = 0; i < 100; i++) Native();
        long bytes = GC.GetAllocatedBytesForCurrentThread() - startBytes;
        output.WriteLine($"Native allocations: {bytes / 100} bytes per call");
        if (!withQr) Assert.Equal(0, bytes);
        output.WriteLine($"1080p QR={withQr} median ZXing={baseline:F3} ms Native={native:F3} ms speedup={baseline / native:F1}x");
    }
}
