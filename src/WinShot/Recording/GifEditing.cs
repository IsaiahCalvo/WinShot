using System.Drawing.Imaging;
using System.IO;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Recording;

/// <summary>What a recorded GIF is made of, as the trim editor needs to see it.</summary>
public readonly record struct GifInfo(int Width, int Height, int FrameCount, int DelayCentiseconds)
{
    internal int[]? VariableDelays { get; init; }
    internal double AverageDelay => VariableDelays?.Average() ?? Math.Max(1, DelayCentiseconds);
    public double FrameSeconds => AverageDelay / 100.0;

    public double DurationSeconds => FrameCount * FrameSeconds;

    /// <summary>Frames per second, rounded to something the encoder will accept.</summary>
    public int Fps => Math.Clamp((int)Math.Round(100.0 / AverageDelay), 1, 50);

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
    int Fps = 0, double Speed = 1, bool Loop = true, bool PingPong = false, ushort Repeats = 0)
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

    internal int FrameCount(int count) => PingPong && count > 1 ? checked(count * 2 - 2) : count;

    internal int FrameAt(int first, int last, int offset) =>
        offset <= last - first ? first + offset : last - (offset - (last - first));

    internal double Delay(GifInfo info, int index) => Math.Clamp(
        (Fps > 0 ? 100d / Fps : info.VariableDelays?[index] ?? info.DelayCentiseconds) / Speed, 2, ushort.MaxValue);

    internal double Duration(GifInfo info, int first, int last)
    {
        int count = FrameCount(last - first + 1);
        if (Fps > 0 || info.VariableDelays is null) return count * Delay(info, first);
        double total = 0;
        for (int i = 0; i < count; i++) total += Delay(info, FrameAt(first, last, i));
        return total;
    }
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
        int count = options.FrameCount(last - first + 1);
        string temp = Path.Combine(Path.GetDirectoryName(destinationPath)!, $".winshot-{Guid.NewGuid():N}.tmp");
        using var frame = new SD.Bitmap(size.Width, size.Height);
        using var graphics = SD.Graphics.FromImage(frame);
        graphics.CompositingMode = SD.Drawing2D.CompositingMode.SourceCopy;
        graphics.InterpolationMode = SD.Drawing2D.InterpolationMode.HighQualityBicubic;
        var output = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        try
        {
            using (output)
            using (var encoder = new GifEncoder(output, size.Width, size.Height, info.Fps,
                       repeats: options.Loop ? options.Repeats : null))
            {
                for (int offset = 0; offset < count; offset++)
                {
                    token.ThrowIfCancellationRequested();
                    int index = options.FrameAt(first, last, offset);
                    image.SelectActiveFrame(dimension, index);
                    graphics.DrawImage(image, new SD.Rectangle(SD.Point.Empty, size), crop, SD.GraphicsUnit.Pixel);
                    token.ThrowIfCancellationRequested();
                    encoder.AddFrame(frame, options.Delay(info, index));
                    progress?.Invoke(offset + 1);
                }
                encoder.Finish();
            }
            token.ThrowIfCancellationRequested();
            File.Move(temp, destinationPath); // never replace another save or the original
            return count;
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
        try
        {
            PropertyItem? item = image.PropertyItems.FirstOrDefault(p => p.Id == FrameDelayPropertyId);
            if (frames > 0 && item?.Value is { } bytes && bytes.Length / 4 >= frames)
            {
                var delays = new int[frames];
                for (int i = 0; i < frames; i++)
                {
                    int delay = BitConverter.ToInt32(bytes, i * 4);
                    delays[i] = delay > 0 ? delay : 10;
                }
                return new GifInfo(image.Width, image.Height, frames, delays[0])
                {
                    VariableDelays = delays.Any(d => d != delays[0]) ? delays : null
                };
            }
        }
        catch (Exception ex) { Log.Error("Failed to read GIF delays; assuming 10 fps", ex); }
        return new GifInfo(image.Width, image.Height, frames, 10);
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
