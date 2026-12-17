using System.IO;
using System.Runtime.InteropServices;
using static WinShot.Core.NativeWinRt;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Recording;

/// <summary>
/// First-frame thumbnail for a finished recording: MP4 via Media Foundation (same
/// recipe as the video editor filmstrip), GIF via System.Drawing. Never throws —
/// falls back to a plain dark play-button card so the overlay always has a face.
/// </summary>
public static class VideoThumbnail
{
    /// <summary>
    /// The poster frame and how long the recording runs. The card prints the duration in
    /// its bottom strip and History prints it on the tile; the file is already open here,
    /// so asking again later would mean a second decoder. Duration is null
    /// when it cannot be read, which every caller renders as no duration rather than "0s".
    /// </summary>
    public static async Task<(SD.Bitmap Thumbnail, TimeSpan? Duration)> CreateWithDurationAsync(string filePath)
    {
        try
        {
            if (filePath.EndsWith(".gif", StringComparison.OrdinalIgnoreCase))
            {
                using var image = SD.Image.FromFile(filePath);
                return (new SD.Bitmap(image), GifDuration(image));
            }

            return await Task.Run(() =>
            {
                using var reader = new VideoFrameReader(Path.GetFullPath(filePath));
                int width = Math.Min(640, reader.Width);
                int height = Math.Max(1, reader.Height * width / reader.Width);
                return (reader.Frame(TimeSpan.Zero, width, height), reader.Duration);
            });
        }
        catch (Exception ex)
        {
            Log.Error($"Could not render a thumbnail for {filePath}", ex);
            return (Placeholder(), null);
        }
    }

    /// <summary>
    /// A GIF has no duration field; it is the sum of its per-frame delays, which GDI+ hands
    /// back as one array of hundredths of a second in property 0x5100.
    /// </summary>
    private static TimeSpan? GifDuration(SD.Image image)
    {
        try
        {
            const int frameDelay = 0x5100;
            if (Array.IndexOf(image.PropertyIdList, frameDelay) < 0)
                return null;

            byte[] value = image.GetPropertyItem(frameDelay)?.Value ?? Array.Empty<byte>();
            long hundredths = 0;
            for (int i = 0; i + 4 <= value.Length; i += 4)
                hundredths += BitConverter.ToInt32(value, i);
            return hundredths > 0 ? TimeSpan.FromMilliseconds(hundredths * 10) : null;
        }
        catch (Exception ex)
        {
            Log.Error("Could not read a GIF's frame delays", ex);
            return null;
        }
    }

    private static SD.Bitmap Placeholder()
    {
        var bmp = new SD.Bitmap(320, 180);
        using var g = SD.Graphics.FromImage(bmp);
        g.Clear(ThemePalette.WindowBg);
        g.SmoothingMode = SD.Drawing2D.SmoothingMode.AntiAlias;
        using var brush = new SD.SolidBrush(SD.Color.FromArgb(120, 255, 255, 255));
        g.FillPolygon(brush, new[] { new SD.Point(140, 60), new SD.Point(140, 120), new SD.Point(190, 90) });
        return bmp;
    }
}


/// <summary>One synchronous Media Foundation source reader per poster or filmstrip.
/// Use only on a worker. Seeking returns the preceding key frame for the scrub strip.</summary>
internal sealed unsafe class VideoFrameReader : IDisposable
{
    private const int Video = -4; // MF_SOURCE_READER_FIRST_VIDEO_STREAM
    private readonly ComPtr _reader;
    private int _stride;
    private int _bufferHeight;
    internal int Width { get; private set; }
    internal int Height { get; private set; }
    internal TimeSpan? Duration { get; }
    internal double FrameRate { get; private set; } = 30;

    [DllImport("mfplat.dll")] private static extern int MFStartup(int version, int flags);
    [DllImport("mfplat.dll")] private static extern int MFShutdown();
    [DllImport("mfplat.dll")] private static extern int MFCreateAttributes(out nint attributes, int size);
    [DllImport("mfplat.dll")] private static extern int MFCreateMediaType(out nint type);
    [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MFCreateSourceReaderFromURL(string path, nint attributes, out nint reader);
    [DllImport("ole32.dll")] private static extern int PropVariantClear(ref Variant value);

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct Variant
    {
        [FieldOffset(0)] public ushort Type;
        [FieldOffset(8)] public long Value;
    }

    internal VideoFrameReader(string path)
    {
        Check(MFStartup(0x20070, 0));
        try
        {
            Check(MFCreateAttributes(out var attrs, 1));
            using var options = new ComPtr(attrs);
            Guid processing = new("FB394F3D-CCF1-42EE-BBB3-F9B845D5681D");
            Check(((delegate* unmanaged[Stdcall]<nint, Guid*, int, int>)options[21])(attrs, &processing, 1));
            Check(MFCreateSourceReaderFromURL(path, attrs, out var reader));
            _reader = new(reader);
            Check(MFCreateMediaType(out var type));
            using var format = new ComPtr(type);
            SetGuid(format, new("48EBA18E-F8C9-4687-BF11-0A74C9F96A8F"), new("73646976-0000-0010-8000-00AA00389B71")); // Video
            SetGuid(format, new("F7E34C9A-42E8-4714-B74B-CB29D72C35E5"), new("00000016-0000-0010-8000-00AA00389B71")); // RGB32
            Check(((delegate* unmanaged[Stdcall]<nint, int, nint, nint, int>)_reader[7])(reader, Video, 0, type));
            ReadFormat();
            Guid durationKey = new("6C990D33-BB8E-477A-8598-0D5D96FCD88A");
            Variant duration = default;
            int hr = ((delegate* unmanaged[Stdcall]<nint, int, Guid*, Variant*, int>)_reader[12])(reader, -1, &durationKey, &duration);
            if (hr >= 0 && duration.Type == 21) Duration = TimeSpan.FromTicks(duration.Value);
            PropVariantClear(ref duration);
        }
        catch
        {
            _reader?.Dispose();
            MFShutdown();
            throw;
        }
    }

    private void ReadFormat()
    {
        using var current = _reader.Indexed(6, Video);
        Guid sizeKey = new("1652C33D-D6B2-4012-B834-72030849A37D");
        long size;
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, long*, int>)current[8])(current.Ptr, &sizeKey, &size));
        // H.264 decoders may enlarge the negotiated surface to whole
        // macroblocks after the first sample. Keep the original display area.
        int bufferWidth = (int)(size >> 32);
        _bufferHeight = (int)size;
        if (Width == 0)
        {
            Width = bufferWidth;
            Height = _bufferHeight;
        }
        if (bufferWidth < Width || _bufferHeight < Height)
            throw new InvalidDataException("Video dimensions changed.");
        Guid rateKey = new("C459A2E8-3D2C-4E44-B132-FEE5156C7BB0");
        ulong rate;
        if (((delegate* unmanaged[Stdcall]<nint, Guid*, ulong*, int>)current[8])(current.Ptr, &rateKey, &rate) >= 0 &&
            (uint)rate > 0 && (rate >> 32) > 0)
            FrameRate = (rate >> 32) / (double)(uint)rate;
        Guid strideKey = new("644B4E48-1E02-4516-B0EB-C01CA9D49AC6");
        int stride;
        int hr = ((delegate* unmanaged[Stdcall]<nint, Guid*, int*, int>)current[7])(current.Ptr, &strideKey, &stride);
        _stride = hr < 0 ? checked(-4 * bufferWidth) : stride;
        if (Width <= 0 || Height <= 0 || Math.Abs(_stride) < checked(Width * 4))
            throw new InvalidDataException("Invalid video dimensions.");
    }

    private static void SetGuid(ComPtr attributes, Guid key, Guid value) =>
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, Guid*, int>)attributes[24])(attributes.Ptr, &key, &value));

    internal SD.Bitmap Frame(TimeSpan time, int width, int height)
    {
        if (time > TimeSpan.Zero)
        {
            Guid units = default;
            var position = new Variant { Type = 20, Value = time.Ticks };
            Check(((delegate* unmanaged[Stdcall]<nint, Guid*, Variant*, int>)_reader[8])(_reader.Ptr, &units, &position));
        }
        for (int i = 0; i < 32; i++)
        {
            int flags;
            nint ptr;
            Check(((delegate* unmanaged[Stdcall]<nint, int, int, int*, int*, long*, nint*, int>)_reader[9])(
                _reader.Ptr, Video, 0, null, &flags, null, &ptr));
            using var sample = new ComPtr(ptr);
            if ((flags & 3) != 0) break; // error or end of stream
            if ((flags & 0x20) != 0) ReadFormat(); // decoder negotiated its output
            if (ptr == 0) continue;
            using var buffer = sample.Object(41); // ConvertToContiguousBuffer
            nint pixels;
            uint length;
            Check(((delegate* unmanaged[Stdcall]<nint, nint*, uint*, uint*, int>)buffer[3])(buffer.Ptr, &pixels, null, &length));
            try
            {
                if ((long)Math.Abs(_stride) * _bufferHeight > length)
                    throw new InvalidDataException("Incomplete video frame.");
                if (_stride < 0) pixels += checked((_bufferHeight - 1) * -_stride);
                using var image = new SD.Bitmap(Width, Height, _stride, SD.Imaging.PixelFormat.Format32bppRgb, pixels);
                return new SD.Bitmap(image, width, height);
            }
            finally { buffer.Call(4); } // Unlock after GDI+ copies the pixels
        }
        throw new InvalidDataException("No decoded video frame.");
    }

    public void Dispose()
    {
        _reader.Dispose();
        MFShutdown();
    }
}
