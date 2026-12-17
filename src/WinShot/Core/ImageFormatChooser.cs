using System.Drawing.Imaging;
using SD = System.Drawing;

namespace WinShot.Core;

/// <summary>
/// Turns the configured image format into the one this particular capture is saved as.
/// Everything except <see cref="Auto"/> passes straight through; "Automatic" looks at the
/// pixels and picks PNG for the flat, few-colour images screenshots usually are and JPEG for
/// the photographic ones, where PNG costs several times the bytes for no visible gain.
/// </summary>
public static class ImageFormatChooser
{
    public const string Auto = "auto";

    /// <summary>Above this share of distinct colours the image is photographic enough that
    /// PNG stops paying for itself. Screenshots of text and UI land an order of magnitude
    /// below it; a photo or a gradient-heavy render lands well above.</summary>
    private const double PhotographicColourShare = 0.18;

    /// <summary>Enough samples to characterise an image, few enough to be unnoticeable
    /// beside the encode that follows.</summary>
    private const int MaxSamples = 10_000;

    public static string Resolve(string? configured, SD.Bitmap bmp)
    {
        if (!IsAuto(configured))
            return string.IsNullOrWhiteSpace(configured) ? "png" : configured;

        try
        {
            return Choose(bmp);
        }
        catch (Exception ex)
        {
            // A format choice must never be the thing that loses a capture.
            Log.Error("Automatic image format choice failed; saving as PNG", ex);
            return "png";
        }
    }

    public static bool IsAuto(string? configured) =>
        string.Equals(configured, Auto, StringComparison.OrdinalIgnoreCase);

    [ThreadStatic] private static BitmapData? _sampleData;

    /// <summary>PNG or JPEG for one bitmap, on its content alone.</summary>
    public static unsafe string Choose(SD.Bitmap bmp)
    {
        int width = bmp.Width, height = bmp.Height;
        if (width <= 0 || height <= 0) return "png";

        long pixels = (long)width * height;
        int step = pixels <= MaxSamples ? 1 : (int)Math.Ceiling(Math.Sqrt((double)pixels / MaxSamples));
        PixelFormat format = bmp.PixelFormat;
        bool checkAlpha = SD.Image.IsAlphaPixelFormat(format);
        // Native screen captures already have a four-byte BGRX layout. Asking
        // GDI+ for an alpha conversion would copy the entire image to sample it.
        if (format != PixelFormat.Format32bppRgb) format = PixelFormat.Format32bppArgb;
        Span<uint> seen = stackalloc uint[1024]; // One bit for each RGB555 colour.
        seen.Clear();
        int sampled = 0;
        var data = bmp.LockBits(new SD.Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, format, _sampleData ??= new BitmapData());
        try
        {
            for (int y = 0; y < height; y += step)
            {
                uint* row = (uint*)((byte*)data.Scan0 + (nint)y * data.Stride);
                for (int x = 0; x < width; x += step)
                {
                    uint p = row[x];
                    if (checkAlpha && p < 0xff000000) return "png";
                    int word = (int)(((p >> 14) & 992) | ((p >> 11) & 31));
                    seen[word] |= 1u << (int)((p >> 3) & 31);
                    sampled++;
                }
            }
        }
        finally
        {
            bmp.UnlockBits(data);
            data.Scan0 = 0;
        }

        int distinct = 0;
        foreach (uint word in seen) distinct += System.Numerics.BitOperations.PopCount(word);
        return (double)distinct / sampled < PhotographicColourShare ? "png" : "jpg";
    }
}
