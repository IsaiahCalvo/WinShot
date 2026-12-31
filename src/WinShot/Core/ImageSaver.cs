using System.Buffers.Binary;
using System.Drawing.Imaging;
using System.IO;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;
using SD = System.Drawing;

namespace WinShot.Core;

/// <summary>
/// Routes image saves by extension: .png via FastPngEncoder, .jpg via GDI+, .webp as lossless VP8L.
/// Anything unrecognized is written as PNG.
/// </summary>
public static class ImageSaver
{
    private const int JpegQuality = 90;

    public static void Save(SD.Bitmap bmp, string path) => Save(bmp, path, null);

    internal static void Save(SD.Bitmap bmp, string path, SharedPng? png)
    {
        string? dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);

        switch (Path.GetExtension(path).ToLowerInvariant())
        {
            case ".jpg":
            case ".jpeg":
                SaveJpeg(bmp, path);
                break;
            case ".webp":
                SaveWebp(bmp, path);
                break;
            default:
                SaveFastPng(bmp, path, png);
                break;
        }
    }

    // Only share across clones of one immutable capture. Whichever sink starts
    // first encodes. A failed file write does not block the other sink.
    internal sealed class SharedPng
    {
        private readonly object _gate = new();
        private MemoryStream? _bytes;

        internal void Write(SD.Bitmap bitmap, Stream output)
        {
            MemoryStream bytes;
            lock (_gate)
            {
                if (_bytes is null)
                {
                    var encoded = new MemoryStream();
                    Encode(bitmap, encoded);
                    _bytes = encoded;
                }
                bytes = _bytes;
            }
            output.Write(bytes.GetBuffer(), 0, checked((int)bytes.Length));
        }
    }

    internal static void SaveFastPng(SD.Bitmap bitmap, string path, SharedPng? png = null)
    {
        using var stream = File.Create(path);
        if (png is null) Encode(bitmap, stream);
        else png.Write(bitmap, stream);
    }

    private static void Encode(SD.Bitmap bitmap, Stream stream)
    {
        var rect = new SD.Rectangle(SD.Point.Empty, bitmap.Size);
        var bits = bitmap.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            FastPngEncoder.Write(bits, stream);
        }
        finally { bitmap.UnlockBits(bits); }
    }

    private static void SaveJpeg(SD.Bitmap source, string path)
    {
        // JPEG has no alpha channel and the GDI+ encoder does not composite: it writes the
        // RGB under a transparent pixel, which for anything GDI+ cleared is black. A window
        // capture with its rounded corners trimmed would come out with four black wedges.
        using SD.Bitmap? flattened = AlphaFlatten.OverWhite(source);
        SD.Bitmap bmp = flattened ?? source;

        ImageCodecInfo? codec = ImageCodecInfo.GetImageEncoders()
            .FirstOrDefault(c => c.FormatID == ImageFormat.Jpeg.Guid);
        if (codec is null)
        {
            bmp.Save(path, ImageFormat.Jpeg);
            return;
        }

        using var parameters = new EncoderParameters(1);
        parameters.Param[0] = new EncoderParameter(Encoder.Quality, (long)JpegQuality);
        bmp.Save(path, codec, parameters);
    }

    private static void SaveWebp(SD.Bitmap bmp, string path)
    {
        var rect = new SD.Rectangle(0, 0, bmp.Width, bmp.Height);
        // LockBits converts to BGRA on read regardless of the bitmap's native format.
        BitmapData data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            LosslessWebp.Save(data, path);
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }
}

/// <summary>
/// VP8L with one fixed set of canonical codes, no transforms and distance-one
/// runs. This keeps writes independent of optional Windows image extensions.
/// </summary>
internal static class LosslessWebp
{
    private static readonly byte[] Tables = CreateTables();
    private static readonly byte[] Reverse = Enumerable.Range(0, 256)
        .Select(i => (byte)ReverseCode(i, 8)).ToArray();

    internal static void Save(BitmapData data, string path)
    {
        if (data.Width > 16384 || data.Height > 16384)
            throw new ArgumentOutOfRangeException(nameof(data), "WebP supports up to 16384 pixels per side.");

        using var stream = File.Create(path);
        stream.Position = 25; // Fill in lengths and transparency after encoding.
        stream.Write(Tables);
        var bits = new BitWriter(stream);
        bool alpha = false;
        for (int y = 0; y < data.Height; y++)
        {
            var row = MemoryMarshal.Cast<byte, uint>(BitmapRows.Get(data, y));
            for (int x = 0; x < row.Length;)
            {
                uint p = row[x++];
                alpha |= p < 0xff000000;
                int green = (byte)(p >> 8);
                if (green < 232) bits.Put(Reverse[green], 8);
                else bits.Put(ReverseCode(green + 232, 9), 9);
                bits.Put(Reverse[(byte)(p >> 16)] | (Reverse[(byte)p] << 8) | (Reverse[p >> 24] << 16), 24);

                int start = x;
                while (x < row.Length && row[x] == p && x - start < 4096) x++;
                if (x == start) continue;
                int n = x - start - 1;
                int extra = Math.Max(0, BitOperations.Log2((uint)n) - 1);
                int prefix = (extra << 1) + (n >> extra);
                bits.Put(ReverseCode(488 + prefix, 9), 9);
                bits.Put(n & ((1 << extra) - 1), extra);
            }
        }
        bits.Finish();
        int length = checked((int)stream.Position - 20);
        if ((length & 1) != 0) stream.WriteByte(0);
        Span<byte> header = stackalloc byte[25];
        "RIFF"u8.CopyTo(header);
        BinaryPrimitives.WriteInt32LittleEndian(header[4..], (int)stream.Position - 8);
        "WEBPVP8L"u8.CopyTo(header[8..]);
        BinaryPrimitives.WriteInt32LittleEndian(header[16..], length);
        header[20] = 0x2f;
        int size = (data.Width - 1) | ((data.Height - 1) << 14) | (alpha ? 1 << 28 : 0);
        BinaryPrimitives.WriteInt32LittleEndian(header[21..], size);
        stream.Position = 0;
        stream.Write(header);
    }

    // When WIC lacks WebP support, accept only the exact coding tables we emit.
    // Arbitrary WebP files still go through the system decoders.
    internal static BitmapSource? TryRead(Stream stream)
    {
        Span<byte> header = stackalloc byte[25];
        if (stream.Length < 25 + Tables.Length) return null;
        stream.ReadExactly(header);
        if (!header.StartsWith("RIFF"u8) || !header[8..].StartsWith("WEBPVP8L"u8) || header[20] != 0x2f)
            return null;
        int length = BinaryPrimitives.ReadInt32LittleEndian(header[16..]);
        int size = BinaryPrimitives.ReadInt32LittleEndian(header[21..]);
        if ((size >>> 29) != 0 || length < 5 + Tables.Length || stream.Length != 20L + length + (length & 1)
            || BinaryPrimitives.ReadUInt32LittleEndian(header[4..]) != stream.Length - 8) return null;
        Span<byte> tables = stackalloc byte[Tables.Length];
        stream.ReadExactly(tables);
        if (!tables.SequenceEqual(Tables)) return null;

        int width = (size & 16383) + 1, height = ((size >> 14) & 16383) + 1;
        long end = 20L + length;
        if (end - stream.Position < height * 4) return null;
        var pixels = GC.AllocateUninitializedArray<uint>(width * height);
        int pending = 0, count = 0;
        int Read(int n)
        {
            while (count < n)
            {
                int b = stream.Position < end ? stream.ReadByte() : -1;
                if (b < 0)
                    throw new InvalidDataException("Truncated WebP.");
                pending |= b << count;
                count += 8;
            }
            int value = pending & ((1 << n) - 1);
            pending >>= n;
            count -= n;
            return value;
        }

        for (int i = 0; i < pixels.Length;)
        {
            int symbol = Reverse[Read(8)];
            if (symbol >= 232) symbol = (symbol << 1) + Read(1) - 232;
            if (symbol < 256)
            {
                int red = Reverse[Read(8)], blue = Reverse[Read(8)], alpha = Reverse[Read(8)];
                pixels[i++] = (uint)((alpha << 24) | (red << 16) | (symbol << 8) | blue);
                continue;
            }
            int prefix = symbol - 256;
            int extra = Math.Max(0, (prefix >> 1) - 1);
            int run = ((prefix - 2 * extra) << extra) + Read(extra) + 1;
            if (i == 0 || run > pixels.Length - i) throw new InvalidDataException("Invalid WebP run.");
            pixels.AsSpan(i, run).Fill(pixels[i - 1]);
            i += run;
        }
        var result = BitmapSource.Create(width, height, 96, 96,
            System.Windows.Media.PixelFormats.Bgra32, null, pixels, width * 4);
        result.Freeze();
        return result;
    }

    // RFC 9649 section 3.7.2. Green includes 24 length codes: 232 symbols
    // at 8 bits, then 48 at 9 bits. Red, blue and alpha use 8 bits each.
    private static byte[] CreateTables()
    {
        using var stream = new MemoryStream();
        var bits = new BitWriter(stream);
        bits.Put(0, 3); // No transform, color cache or meta codes.
        for (int channel = 0; channel < 4; channel++)
        {
            int lengths = channel == 0 ? 15 : 12; // Align the first pixel to a byte.
            bits.Put(0, 1);
            bits.Put(lengths - 4, 4);
            for (int i = 0; i < lengths; i++)
                bits.Put(i == 11 || (channel == 0 && i == 12) ? 1 : 0, 3);
            bits.Put(0, 1);
            if (channel == 0)
                for (int i = 0; i < 280; i++) bits.Put(i < 232 ? 0 : 1, 1);
        }
        bits.Put(9, 4); // Single distance symbol 1 means the pixel on the left.
        bits.Finish();
        return stream.ToArray();
    }

    private static int ReverseCode(int code, int length)
    {
        int reversed = 0;
        for (int i = 0; i < length; i++)
            reversed = (reversed << 1) | ((code >> i) & 1);
        return reversed;
    }

    private sealed class BitWriter(Stream stream)
    {
        private uint _bits;
        private int _count;

        internal void Put(int value, int count)
        {
            _bits |= (uint)value << _count;
            _count += count;
            while (_count >= 8)
            {
                stream.WriteByte((byte)_bits);
                _bits >>= 8;
                _count -= 8;
            }
        }

        internal void Finish()
        {
            if (_count != 0) stream.WriteByte((byte)_bits);
        }
    }
}
