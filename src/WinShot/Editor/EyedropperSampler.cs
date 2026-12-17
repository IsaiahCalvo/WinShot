using System.Drawing.Imaging;
using System.Windows;
using System.Windows.Media;
using SD = System.Drawing;

namespace WinShot.Editor;

public readonly record struct EyedropperPreview(
    bool Visible,
    Color Color,
    string Hex,
    double Scale,
    double Left,
    double Top);

public static class EyedropperSampler
{
    private const double Offset = 16;
    private const double PreviewWidth = 96;
    private const double PreviewHeight = 28;

    public static Color SampleClamped(SD.Bitmap source, Point point)
    {
        int x = Math.Clamp((int)Math.Floor(point.X), 0, source.Width - 1);
        int y = Math.Clamp((int)Math.Floor(point.Y), 0, source.Height - 1);
        SD.Color pixel = ReadPixel(source, x, y);
        return Color.FromRgb(pixel.R, pixel.G, pixel.B);
    }

    /// <summary>The pixel at a bitmap offset, clamped inside it. GDI-native, for the capture
    /// selector, which works in System.Drawing colours rather than WPF ones.</summary>
    public static SD.Color SampleAt(SD.Bitmap source, SD.Point point)
    {
        ArgumentNullException.ThrowIfNull(source);
        int x = Math.Clamp(point.X, 0, source.Width - 1);
        int y = Math.Clamp(point.Y, 0, source.Height - 1);
        return ReadPixel(source, x, y);
    }

    // Mouse moves can sample thousands of times. Reuse the descriptor on
    // this thread, never a locked bitmap or a pointer into the previous frame.
    [ThreadStatic] private static BitmapData? _pixelData;

    private static unsafe SD.Color ReadPixel(SD.Bitmap source, int x, int y)
    {
        var data = source.LockBits(new SD.Rectangle(x, y, 1, 1),
            ImageLockMode.ReadOnly, SD.Imaging.PixelFormat.Format32bppArgb, _pixelData ??= new BitmapData());
        try { return SD.Color.FromArgb(*(int*)data.Scan0); }
        finally
        {
            source.UnlockBits(data);
            data.Scan0 = 0;
        }
    }

    /// <summary>
    /// The mean colour of a region — what a designer wants off a gradient, a photo or an
    /// antialiased logo, where any single pixel is the wrong answer. Averaged in linear steps
    /// over the raw channel values, which is what a colour picker reports.
    /// </summary>
    public static unsafe SD.Color Average(SD.Bitmap source, SD.Rectangle region)
    {
        ArgumentNullException.ThrowIfNull(source);
        SD.Rectangle clipped = SD.Rectangle.Intersect(region, new SD.Rectangle(0, 0, source.Width, source.Height));
        if (clipped.Width < 1 || clipped.Height < 1)
            return SampleAt(source, new SD.Point(region.X, region.Y));

        // Keep the same sampling grid regardless of the pixel format.
        const int MaxSamples = 64;
        int stepX = Math.Max(1, clipped.Width / MaxSamples);
        int stepY = Math.Max(1, clipped.Height / MaxSamples);
        long r = 0, g = 0, b = 0, count = 0;
        var format = source.PixelFormat == SD.Imaging.PixelFormat.Format32bppRgb
            ? SD.Imaging.PixelFormat.Format32bppRgb : SD.Imaging.PixelFormat.Format32bppArgb;
        var data = source.LockBits(clipped, ImageLockMode.ReadOnly, format);
        try
        {
            for (int y = 0; y < clipped.Height; y += stepY)
            {
                byte* row = (byte*)data.Scan0 + (nint)y * data.Stride;
                for (int x = 0; x < clipped.Width; x += stepX)
                {
                    byte* p = row + x * 4;
                    r += p[2];
                    g += p[1];
                    b += p[0];
                    count++;
                }
            }
        }
        finally { source.UnlockBits(data); }
        return SD.Color.FromArgb((int)(r / count), (int)(g / count), (int)(b / count));
    }

    /// <summary>
    /// The darkest pixel in a box around a point — the text colour of a line of type, without
    /// having to land the pointer on a glyph stroke. Darkness is measured by luminance, not by
    /// channel sum, so a saturated blue does not beat a mid grey.
    /// </summary>
    public static unsafe SD.Color Darkest(SD.Bitmap source, SD.Point centre, int box)
    {
        ArgumentNullException.ThrowIfNull(source);
        int half = Math.Max(1, box) / 2;
        SD.Rectangle region = SD.Rectangle.Intersect(
            new SD.Rectangle(centre.X - half, centre.Y - half, Math.Max(1, box), Math.Max(1, box)),
            new SD.Rectangle(0, 0, source.Width, source.Height));
        if (region.Width < 1 || region.Height < 1)
            return SampleAt(source, centre);

        var data = source.LockBits(region, ImageLockMode.ReadOnly, SD.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            int darkest = 0;
            double best = double.PositiveInfinity;
            for (int y = 0; y < region.Height; y++)
            {
                byte* p = (byte*)data.Scan0 + (nint)y * data.Stride;
                for (int x = 0; x < region.Width; x++, p += 4)
                {
                    double luminance = (0.2126 * p[2]) + (0.7152 * p[1]) + (0.0722 * p[0]);
                    if (luminance < best)
                    {
                        best = luminance;
                        darkest = *(int*)p;
                    }
                }
            }
            return SD.Color.FromArgb(darkest);
        }
        finally { source.UnlockBits(data); }
    }

    public static EyedropperPreview Preview(SD.Bitmap source, Point point, double zoom)
    {
        int x = (int)Math.Floor(point.X);
        int y = (int)Math.Floor(point.Y);
        double scale = PreviewScale(zoom);

        if (x < 0 || y < 0 || x >= source.Width || y >= source.Height)
            return new EyedropperPreview(false, default, string.Empty, scale, 0, 0);

        Color color = SampleClamped(source, point);
        double width = PreviewWidth * scale;
        double height = PreviewHeight * scale;
        double offset = Offset * scale;
        double left = point.X + offset;
        double top = point.Y + offset;

        if (left + width > source.Width)
        {
            double flippedLeft = point.X - offset - width;
            left = flippedLeft < 0 ? source.Width - width : flippedLeft;
        }
        if (top + height > source.Height)
        {
            double flippedTop = point.Y - offset - height;
            top = flippedTop < 0 ? source.Height - height : flippedTop;
        }

        left = Math.Clamp(left, 0, Math.Max(0, source.Width - width));
        top = Math.Clamp(top, 0, Math.Max(0, source.Height - height));

        return new EyedropperPreview(true, color, ToHex(color), scale, left, top);
    }

    private static double PreviewScale(double zoom) =>
        double.IsFinite(zoom) && zoom > 0 ? 1 / zoom : 1;

    private static string ToHex(Color color) => ToHex(color.R, color.G, color.B);

    internal static string ToHex(SD.Color color) => ToHex(color.R, color.G, color.B);

    private static string ToHex(byte red, byte green, byte blue) => $"#{red:X2}{green:X2}{blue:X2}";
}
