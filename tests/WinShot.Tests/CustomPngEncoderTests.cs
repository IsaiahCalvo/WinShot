using System.Buffers.Binary;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Windows.Media.Imaging;
using WinShot.Core;
using Xunit;
using Xunit.Abstractions;

namespace WinShot.Tests;

[Collection("Runtime speed")]
public class CustomPngEncoderTests(ITestOutputHelper output)
{
    [Fact]
    public void NormalAndHistoryWritesShareOneExactCapture()
    {
        using var source = Fixture(513, 361, "alpha");
        var shared = new ImageSaver.SharedPng();
        string path = Path.Combine(AppContext.BaseDirectory, $"{Guid.NewGuid():N}.png");
        try
        {
            ImageSaver.Save(source, path, shared);
            using var encoded = new MemoryStream();
            encoded.Write(File.ReadAllBytes(path));
            Verify(source, encoded, "alpha");
            using var second = new MemoryStream();
            using var disposed = new Bitmap(1, 1);
            disposed.Dispose(); // A redundant encode would touch this bitmap and throw.
            shared.Write(disposed, second);
            Assert.Equal(encoded.ToArray(), second.ToArray());
        }
        finally { File.Delete(path); }
    }

    // Run the same warm median on both revisions. Exclude fixture creation,
    // allocation of the output stream, disk I/O and decoder checks.
    [Theory]
    [InlineData(1920, 1080, "desktop")]
    [InlineData(3840, 2160, "desktop")]
    [InlineData(1920, 1080, "textured")]
    [InlineData(3840, 2160, "textured")]
    [InlineData(1920, 1080, "noise")]
    [InlineData(3840, 2160, "noise")]
    public void Benchmark(int width, int height, string kind)
    {
        using var source = Fixture(width, height, kind);
        using var encoded = new MemoryStream(width * height * 5);
        var bits = source.LockBits(new Rectangle(Point.Empty, source.Size), ImageLockMode.ReadOnly, source.PixelFormat);
        try
        {
            double[] samples = new double[7];
            for (int i = -2; i < samples.Length; i++)
            {
                encoded.SetLength(0);
                long start = Stopwatch.GetTimestamp();
                FastPngEncoder.Write(bits, encoded);
                if (i >= 0) samples[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            }
            Array.Sort(samples);
            output.WriteLine($"{kind} {width}x{height} {samples[3]:F2} ms {encoded.Length} bytes");
        }
        finally { source.UnlockBits(bits); }
        Verify(source, encoded, kind);
    }

    [Theory]
    [InlineData(1, 1, "solid")]
    [InlineData(1, 1, "alpha")]
    [InlineData(13, 17, "random")]
    [InlineData(513, 513, "fade")]
    [InlineData(13, 17, "textured")]
    [InlineData(8, 33, "gradient")]
    [InlineData(9, 35, "alpha")]
    [InlineData(3840, 2160, "solid")]
    [InlineData(1023, 753, "random")]
    [InlineData(1921, 1081, "alpha")]
    [InlineData(1301, 701, "gradient")]
    [InlineData(4096, 128, "mixed")]
    [InlineData(21844, 1, "noise")]
    [InlineData(21845, 1, "noise")]
    public void ExactPixelsAndChecksums(int width, int height, string kind)
    {
        using var source = Fixture(width, height, kind);
        using var encoded = new MemoryStream();
        var bits = source.LockBits(new Rectangle(Point.Empty, source.Size), ImageLockMode.ReadOnly, source.PixelFormat);
        try { FastPngEncoder.Write(bits, encoded); }
        finally { source.UnlockBits(bits); }
        Verify(source, encoded, kind);
    }

    [Fact]
    public void NegativeStrideAndPaddingDoNotChangePixelsOrAlpha()
    {
        using var source = Fixture(341, 479, "textured");
        int width = source.Width, height = source.Height;
        int pitch = width * 4 + 28;
        var rows = new byte[height * pitch];
        byte[] expected = Pixels(source);
        for (int y = 0; y < height; y++)
            Array.Copy(expected, y * width * 4, rows, (height - y - 1) * pitch, width * 4);
        var handle = GCHandle.Alloc(rows, GCHandleType.Pinned);
        using var encoded = new MemoryStream();
        try
        {
            FastPngEncoder.Write(new BitmapData
            {
                Width = width, Height = height, Stride = -pitch,
                Scan0 = handle.AddrOfPinnedObject() + (height - 1) * pitch,
                PixelFormat = PixelFormat.Format32bppArgb
            }, encoded);
        }
        finally { handle.Free(); }
        Verify(source, encoded, "textured");
    }

    private static void Verify(Bitmap source, MemoryStream encoded, string kind)
    {
        int w = source.Width, h = source.Height;
        byte[] expected = Pixels(source);
        bool opaque = true;
        for (int i = 3; i < expected.Length; i += 4)
            if (expected[i] != 255) { opaque = false; break; }

        CheckChunks(encoded.GetBuffer().AsSpan(0, (int)encoded.Length), w, h, opaque);
        if (kind == "solid" && w > 1) Assert.True(encoded.Length < w * h / 20);
        // Allow some margin over the previous Fastest output (~0.113 bytes/pixel).
        if (kind == "desktop") Assert.True(encoded.Length < w * h / 6);
        if (kind is "random" or "noise")
        {
            long raw = (w * (opaque ? 3L : 4L) + 1) * h;
            Assert.True(encoded.Length <= raw + raw / 1000 + 100);
        }

        encoded.Position = 0;
        using var gdi = new Bitmap(encoded);
        Assert.Equal(source.Size, gdi.Size);
        Assert.True(expected.AsSpan().SequenceEqual(Pixels(gdi)), "GDI+ pixel mismatch");

        encoded.Position = 0;
        var decoder = new PngBitmapDecoder(encoded, BitmapCreateOptions.PreservePixelFormat,
            BitmapCacheOption.OnLoad);
        var frame = new FormatConvertedBitmap(decoder.Frames.Single(),
            System.Windows.Media.PixelFormats.Bgra32, null, 0);
        Assert.Equal((w, h), (frame.PixelWidth, frame.PixelHeight));
        byte[] actual = new byte[expected.Length];
        frame.CopyPixels(actual, w * 4, 0);
        Assert.True(expected.AsSpan().SequenceEqual(actual), "WIC pixel mismatch");
    }

    private static byte[] Pixels(Bitmap bitmap)
    {
        int pitch = bitmap.Width * 4;
        var pixels = new byte[pitch * bitmap.Height];
        var bits = bitmap.LockBits(new Rectangle(Point.Empty, bitmap.Size),
            ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < bits.Height; y++)
                Marshal.Copy(bits.Scan0 + y * bits.Stride, pixels, y * pitch, pitch);
        }
        finally { bitmap.UnlockBits(bits); }
        return pixels;
    }

    private static void CheckChunks(ReadOnlySpan<byte> png, int w, int h, bool opaque)
    {
        Assert.True(png[..8].SequenceEqual((ReadOnlySpan<byte>)[137, 80, 78, 71, 13, 10, 26, 10]));
        Assert.True(png[12..].StartsWith("IHDR"u8));
        Assert.Equal(opaque ? 2 : 6, png[25]);
        using var payload = new MemoryStream();
        for (int offset = 8; offset < png.Length;)
        {
            int size = BinaryPrimitives.ReadInt32BigEndian(png[offset..]);
            var chunk = png.Slice(offset + 4, size + 4);
            uint crc = uint.MaxValue;
            foreach (byte value in chunk)
                crc = (crc >> 8) ^ CrcTable[(byte)(crc ^ value)];
            Assert.Equal(~crc, BinaryPrimitives.ReadUInt32BigEndian(png[(offset + size + 8)..]));
            if (chunk.StartsWith("IDAT"u8)) payload.Write(chunk[4..]);
            offset += size + 12;
            if (offset == png.Length) Assert.True(chunk.SequenceEqual("IEND"u8));
        }

        var stream = payload.GetBuffer().AsSpan(0, (int)payload.Length);
        Assert.True(stream.StartsWith((ReadOnlySpan<byte>)[0x78, 1]));
        // Inflate raw DEFLATE independently of the zlib checksum.
        using var body = new MemoryStream(payload.GetBuffer(), 2, stream.Length - 6, false);
        using var inflate = new DeflateStream(body, CompressionMode.Decompress);
        byte[] row = new byte[1 + w * (opaque ? 3 : 4)];
        ulong a = 1, b = 0;
        for (int y = 0; y < h; y++)
        {
            inflate.ReadExactly(row);
            Assert.Equal(1, row[0]);
            foreach (byte value in row) { a += value; b += a; }
            a %= 65521;
            b %= 65521;
        }
        Assert.Equal(-1, inflate.ReadByte());
        Assert.Equal((uint)(b << 16 | a), BinaryPrimitives.ReadUInt32BigEndian(stream[^4..]));
    }

    private static readonly uint[] CrcTable = Enumerable.Range(0, 256).Select(i =>
    {
        uint crc = (uint)i;
        for (int bit = 0; bit < 8; bit++)
            crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0u : 0xedb88320u);
        return crc;
    }).ToArray();

    private static Bitmap Fixture(int width, int height, string kind)
    {
        var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        if (kind is "desktop" or "solid")
        {
            using var g = Graphics.FromImage(bitmap);
            g.Clear(Color.WhiteSmoke);
            if (kind == "solid") return bitmap;
            g.FillRectangle(Brushes.MidnightBlue, 0, 0, 240, height);
            using var font = new Font("Segoe UI", 14, GraphicsUnit.Pixel);
            for (int y = 8; y < height; y += 26)
            {
                g.DrawString($"Folder {y}", font, Brushes.White, 12, y);
                if ((y / 26 & 1) == 0) g.FillRectangle(Brushes.White, 240, y, width - 240, 26);
                for (int x = 260; x < width; x += 360)
                    g.DrawString($"Screenshot {x + y}     Dec 17     Saved to history", font, Brushes.Black, x, y);
            }
            return bitmap;
        }

        var bits = bitmap.LockBits(new Rectangle(Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat);
        try
        {
            var rng = new Random(42);
            byte[] row = new byte[width * 4];
            for (int y = 0; y < height; y++)
            {
                if (kind == "noise" || (kind == "mixed" && y < height / 2)) rng.NextBytes(row);
                if (kind == "random") RandomNumberGenerator.Fill(row);
                for (int x = 0; x < width; x++)
                {
                    int i = x * 4;
                    if (kind == "textured")
                    {
                        // Same textured wallpaper and flat sidebar as DesktopTimings.
                        row[i + 2] = (byte)(x * 220 / width + rng.Next(32));
                        row[i + 1] = (byte)(y * 220 / height + rng.Next(32));
                        row[i] = (byte)((x + y) / 8 + rng.Next(32));
                        if (x < width / 4)
                            row[i] = row[i + 1] = row[i + 2] = (byte)(y % 28 < 3 && x % 100 < 75 ? 221 : 37);
                    }
                    if (kind is "gradient" or "alpha" or "fade")
                    {
                        row[i] = (byte)(x + y);
                        row[i + 1] = (byte)(3 * x - y);
                        row[i + 2] = (byte)(x * 7);
                    }
                    if (kind != "random") row[i + 3] = 255;
                    if (kind == "fade") row[i + 3] = (byte)(x - y);
                    if (kind == "alpha" && x == width - 1 && y == height - 1) row[i + 3] = 103;
                }
                Marshal.Copy(row, 0, bits.Scan0 + y * bits.Stride, row.Length);
            }
        }
        finally { bitmap.UnlockBits(bits); }
        return bitmap;
    }
}
