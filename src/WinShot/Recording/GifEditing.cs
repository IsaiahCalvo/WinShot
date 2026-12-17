using System.Drawing.Imaging;
using System.IO;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Recording;

/// <summary>What a recorded GIF is made of, as the trim editor needs to see it.</summary>
public readonly record struct GifInfo(int Width, int Height, int FrameCount, int DelayCentiseconds)
{
    public double FrameSeconds => Math.Max(0.01, DelayCentiseconds / 100.0);

    public double DurationSeconds => FrameCount * FrameSeconds;

    /// <summary>Frames per second, rounded to something the encoder will accept.</summary>
    public int Fps => Math.Clamp((int)Math.Round(100.0 / Math.Max(1, DelayCentiseconds)), 1, 50);

    public bool IsUsable => Width > 0 && Height > 0 && FrameCount > 0;
}

/// <summary>
/// The frame arithmetic behind trimming a GIF. Pure, because "which frames survive" is the
/// whole edit and off-by-one there silently drops the last frame of every take.
/// </summary>
public static class GifTrim
{
    public static int FrameCount((int First, int Last) range) => Math.Max(0, range.Last - range.First + 1);
}

/// <summary>One set of dimensions and frame timing for both preview and export.</summary>
internal readonly record struct GifEditOptions(double Aspect = 0, double Scale = 1,
    int Fps = 0, double Speed = 1, bool Loop = true)
{
    public GifEditOptions() : this(0, 1, 0, 1, true) { }

    internal SD.Rectangle Crop(GifInfo info)
    {
        int w = info.Width, h = info.Height;
        if (Aspect > 0)
        {
            if (w > h * Aspect) w = Math.Max(1, (int)Math.Round(h * Aspect));
            else h = Math.Max(1, (int)Math.Round(w / Aspect));
        }
        return new((info.Width - w) / 2, (info.Height - h) / 2, w, h);
    }

    internal SD.Size Size(GifInfo info)
    {
        var crop = Crop(info);
        return new(Math.Max(1, (int)Math.Round(crop.Width * Scale)),
            Math.Max(1, (int)Math.Round(crop.Height * Scale)));
    }

    internal int Delay(GifInfo info) => (int)Math.Clamp(
        Math.Round((Fps > 0 ? 100d / Fps : info.DelayCentiseconds) / Speed), 2, ushort.MaxValue);
}

/// <summary>
/// Reads and re-writes recorded GIFs with what is already in the box: System.Drawing decodes
/// the frames (the format <see cref="GifEncoder"/> writes), and <see cref="GifEncoder"/> writes
/// them back out. No new dependency, and no attempt to make MediaElement swallow a GIF.
/// </summary>
public static class GifEditing
{
    // PropertyTagFrameDelay: one 32-bit delay per frame, in centiseconds.
    private const int FrameDelayPropertyId = 0x5100;

    public static GifInfo Read(string path)
    {
        using SD.Image image = SD.Image.FromFile(path);
        return Describe(image);
    }

    /// <summary>Decodes one frame as an owned bitmap. Callers dispose it.</summary>
    public static SD.Bitmap? ReadFrame(string path, int frameIndex)
    {
        try
        {
            using SD.Image image = SD.Image.FromFile(path);
            var dimension = new FrameDimension(image.FrameDimensionsList[0]);
            int count = image.GetFrameCount(dimension);
            if (count <= 0)
                return null;
            image.SelectActiveFrame(dimension, Math.Clamp(frameIndex, 0, count - 1));
            return new SD.Bitmap(image);
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to decode frame {frameIndex} of {path}", ex);
            return null;
        }
    }

    /// <summary>
    /// Writes the frames in [first, last] to <paramref name="destinationPath"/> through the
    /// app's own encoder. Returns the number of frames written; zero means nothing was
    /// written and the destination was cleaned up.
    /// </summary>
    public static int Trim(string sourcePath, string destinationPath, int firstFrame, int lastFrame)
    {
        try
        {
            return Export(sourcePath, destinationPath, firstFrame, lastFrame, new(), CancellationToken.None);
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to trim {sourcePath}", ex);
            return 0;
        }
    }

    internal static int Export(string sourcePath, string destinationPath, int firstFrame, int lastFrame,
        GifEditOptions options, CancellationToken token, Action<int>? progress = null)
    {
        token.ThrowIfCancellationRequested();
        using SD.Image image = SD.Image.FromFile(sourcePath);
        GifInfo info = Describe(image);
        if (!info.IsUsable) throw new InvalidDataException("The GIF has no frames.");
        var dimension = new FrameDimension(image.FrameDimensionsList[0]);
        int first = Math.Clamp(firstFrame, 0, info.FrameCount - 1);
        int last = Math.Clamp(lastFrame, first, info.FrameCount - 1);
        var crop = options.Crop(info);
        var size = options.Size(info);
        int delay = options.Delay(info);
        int fps = Math.Max(1, (int)Math.Round(100d / delay));
        bool patchDelay = Math.Max(2, (int)Math.Round(100d / fps)) != delay;
        string temp = Path.Combine(Path.GetDirectoryName(destinationPath)!, $".winshot-{Guid.NewGuid():N}.tmp");
        using var frame = new SD.Bitmap(size.Width, size.Height);
        using var graphics = SD.Graphics.FromImage(frame);
        graphics.CompositingMode = SD.Drawing2D.CompositingMode.SourceCopy;
        graphics.InterpolationMode = SD.Drawing2D.InterpolationMode.HighQualityBicubic;
        var output = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        try
        {
            using (output)
            using (var encoder = new GifEncoder(output, size.Width, size.Height, fps))
            {
                // GifEncoder writes a 13-byte GIF89a header then the 19-byte infinite
                // loop extension. Omit that extension entirely for a single play.
                if (!options.Loop)
                {
                    if (output.Position != 32) throw new InvalidDataException("Unexpected GIF header.");
                    output.SetLength(13);
                    output.Position = 13;
                }
                for (int i = first; i <= last; i++)
                {
                    token.ThrowIfCancellationRequested();
                    image.SelectActiveFrame(dimension, i);
                    graphics.DrawImage(image, new SD.Rectangle(SD.Point.Empty, size), crop, SD.GraphicsUnit.Pixel);
                    token.ThrowIfCancellationRequested();
                    long control = output.Position;
                    encoder.AddFrame(frame);
                    // Integer FPS cannot represent all GIF delays. Each AddFrame starts
                    // with the GIF graphic control extension, delay at bytes 4 and 5.
                    if (patchDelay)
                    {
                        long end = output.Position;
                        output.Position = control + 4;
                        output.WriteByte((byte)delay);
                        output.WriteByte((byte)(delay >> 8));
                        output.Position = end;
                    }
                    progress?.Invoke(i - first + 1);
                }
                encoder.Finish();
            }
            token.ThrowIfCancellationRequested();
            File.Move(temp, destinationPath); // never replace another save or the original
            return last - first + 1;
        }
        finally
        {
            TryDelete(temp);
        }
    }

    internal static GifInfo Describe(SD.Image image)
    {
        var dimension = new FrameDimension(image.FrameDimensionsList[0]);
        int frames = image.GetFrameCount(dimension);
        return new GifInfo(image.Width, image.Height, frames, ReadDelayCentiseconds(image));
    }

    /// <summary>
    /// The per-frame delay, taken from the first frame. WinShot writes one uniform delay for
    /// the whole file, so reading frame 0 describes every frame; a GIF from elsewhere with
    /// varying delays is re-timed to its first, which is the honest limit of a re-encode
    /// through a fixed-fps encoder.
    /// </summary>
    private static int ReadDelayCentiseconds(SD.Image image)
    {
        try
        {
            PropertyItem? item = image.PropertyItems.FirstOrDefault(p => p.Id == FrameDelayPropertyId);
            if (item?.Value is { Length: >= 4 } value)
            {
                int delay = BitConverter.ToInt32(value, 0);
                if (delay > 0)
                    return delay;
            }
        }
        catch (Exception ex)
        {
            Log.Error("Failed to read GIF frame delay; assuming 10 fps", ex);
        }

        return 10; // GIF default when nothing says otherwise
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
                File.Delete(path);
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to remove the partial trimmed GIF {path}", ex);
        }
    }
}
