using System.Buffers.Binary;
using System.Drawing;
using System.Windows.Media;
using System.IO;
using System.Windows.Media.Imaging;
using WinShot.Core;

namespace WinShot.History;

internal static class HistoryImageLoader
{
    // The drag preview also uses this path. Preserve aspect ratio and never
    // upscale small files or decode a scrolling screenshot to an unbounded height.
    internal static BitmapImage? TryLoadThumbnail(string path, int width, int height)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var (w, h) = ReadDimensions(stream);
            double scale = Math.Min(1, Math.Min((double)width / w, (double)height / h));
            stream.Position = 0;
            var bitmap = new BitmapImage();
            bitmap.BeginInit();
            bitmap.StreamSource = stream;
            bitmap.DecodePixelWidth = Math.Max(1, (int)Math.Round(w * scale));
            bitmap.DecodePixelHeight = Math.Max(1, (int)Math.Round(h * scale));
            bitmap.CacheOption = BitmapCacheOption.OnLoad;
            bitmap.EndInit();
            bitmap.Freeze();
            return bitmap;
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to load thumbnail for {path}", ex);
            return null;
        }
    }

    private static (int Width, int Height) ReadDimensions(FileStream stream)
    {
        // PNG always starts with the signature and the IHDR chunk. Read only
        // the dimensions here and leave validation and decoding to BitmapImage.
        Span<byte> header = stackalloc byte[24];
        if (stream.ReadAtLeast(header, header.Length, throwOnEndOfStream: false) == header.Length &&
            header[..8].SequenceEqual(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }) &&
            header[12..16].SequenceEqual("IHDR"u8))
        {
            int w = BinaryPrimitives.ReadInt32BigEndian(header[16..]);
            int h = BinaryPrimitives.ReadInt32BigEndian(header[20..]);
            if (w > 0 && h > 0) return (w, h);
        }

        stream.Position = 0;
        var metadata = BitmapDecoder.Create(stream, BitmapCreateOptions.None, BitmapCacheOption.None).Frames[0];
        return (metadata.PixelWidth, metadata.PixelHeight);
    }

    /// <summary>
    /// Stream screenshot pixels straight into the detached bitmap. Other codecs
    /// keep their original GDI+ conversion and color handling.
    /// </summary>
    public static Bitmap LoadDetachedBitmap(string path)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (Path.GetExtension(path).Equals(".png", StringComparison.OrdinalIgnoreCase))
        {
            BitmapFrame frame = BitmapDecoder.Create(stream,
                BitmapCreateOptions.PreservePixelFormat | BitmapCreateOptions.IgnoreColorProfile,
                BitmapCacheOption.None).Frames[0];
            if (frame.Format == PixelFormats.Bgr24 || frame.Format == PixelFormats.Bgra32)
                return CaptureService.CopyToDetachedArgb(frame);
            stream.Position = 0;
        }

        using var decoded = new Bitmap(stream);
        return new Bitmap(decoded);
    }
}

// HistoryItem is the cache. Drop the actual binding when a card leaves the
// viewport and its neighbouring rows, including on filter changes and close.
internal sealed class HistoryThumbnailCache
{
    internal const int Capacity = 96;
    private HashSet<HistoryItem> _retained = new();

    public bool Retain(IEnumerable<HistoryItem> items)
    {
        var next = items.Take(Capacity).ToHashSet();
        if (_retained.SetEquals(next)) return false;
        foreach (var old in _retained)
        {
            if (next.Contains(old)) continue;
            old.ThumbnailInRange = false;
            if (old.Thumbnail is not null)
            {
                old.ThumbnailTried = old.VideoFrameTried = false;
                old.Thumbnail = null;
            }
            old.SourceAppIcon = null;
        }
        foreach (var item in next) item.ThumbnailInRange = true;
        _retained = next;
        return true;
    }

    public void Clear() => Retain([]);
}
