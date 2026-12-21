using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Editor;

/// <summary>
/// How a redaction hides what is under it. Stored in <c>AnnotationData.Style</c>, so a
/// redaction can be restyled long after it was drawn.
/// </summary>
internal enum RedactStyle
{
    /// <summary>Randomized mosaic. Jittered per cell to obscure detail.</summary>
    Pixelate,

    /// <summary>Mosaic first, then smoothed to further obscure detail.</summary>
    BlurSecure,

    /// <summary>A plain blur. The gentle look; readable shapes survive, so it is not a redaction of last resort.</summary>
    BlurSmooth,

    /// <summary>Flat black. Nothing is left to recover, and strength means nothing.</summary>
    BlackOut,
    Erase,
}

/// <summary>
/// The pixels behind a redaction annotation. The mark itself stays a live, movable,
/// re-styleable object on the canvas — this only produces the picture it is filled with,
/// recomputed whenever the mark moves, resizes, or changes style or strength, and baked
/// into the export by the normal Flatten() render.
/// </summary>
internal static class Redaction
{
    public const int MinStrength = 1;
    public const int MaxStrength = 100;
    public const int DefaultStrength = 45;

    public static int ClampStrength(int strength) => Math.Clamp(strength, MinStrength, MaxStrength);

    /// <summary>Mosaic cell size (px) — 2 at the low end, 30 at the high end.</summary>
    public static int CellFor(int strength) => 2 + (int)Math.Round(ClampStrength(strength) * 0.28);

    /// <summary>Box-blur radius (px) — 1 at the low end, 25 at the high end.</summary>
    public static int RadiusFor(int strength) => 1 + (int)Math.Round(ClampStrength(strength) * 0.24);

    /// <summary>
    /// Whether the strength slider means anything for this style. Black Out has no
    /// strength, so the slider HIDES rather than greying out and the toolbar shrinks.
    /// </summary>
    public static readonly int[] Degrees = [4, 8, 12, 16, 25, 32, 48, 64];

    public static bool UsesStrength(RedactStyle style) => style is not (RedactStyle.BlackOut or RedactStyle.Erase);

    public static RedactStyle Parse(string? name) => name == "Blur" ? RedactStyle.BlurSmooth :
        Enum.TryParse(name, out RedactStyle style) && Enum.IsDefined(style) ? style : RedactStyle.Pixelate;

    internal static RedactStyle Mode(AnnotationData mark) => Parse(mark.Effect ?? mark.Style);

    internal static int Degree(AnnotationData mark) => Mode(mark) == RedactStyle.Pixelate
        ? Math.Clamp(mark.PixelateSize ?? CellFor(mark.Strength ?? DefaultStrength), 2, 64)
        : Math.Clamp(mark.BlurRadius ?? RadiusFor(mark.Strength ?? DefaultStrength), 1, 64);

    internal static void SetMode(AnnotationData mark, RedactStyle mode, bool textOnly)
    {
        mark.TextOnly = textOnly ? true : null;
        mark.Effect = mode == RedactStyle.BlurSecure && !textOnly ? null : mode switch
        {
            RedactStyle.BlurSecure or RedactStyle.BlurSmooth => "Blur",
            _ => mode.ToString(),
        };
        mark.Style = textOnly || mode == RedactStyle.Erase ? "BlackOut" : mode.ToString();
    }

    internal static SD.Rectangle[] Masks(AnnotationData mark, SD.Rectangle region, bool pendingBlackout = false)
    {
        if (mark.TextOnly != true || (pendingBlackout && mark.TextRects is null)) return [region];
        return (mark.TextRects ?? []).Where(r => r is { Length: 4 } && r[2] > 0 && r[3] > 0)
            .Select(r => SD.Rectangle.FromLTRB(
                (int)Math.Clamp(r[0], 0L, region.Width) + region.X,
                (int)Math.Clamp(r[1], 0L, region.Height) + region.Y,
                (int)Math.Clamp((long)r[0] + r[2], 0L, region.Width) + region.X,
                (int)Math.Clamp((long)r[1] + r[3], 0L, region.Height) + region.Y))
            .Where(r => r.Width > 0 && r.Height > 0).ToArray();
    }

    internal static SD.Bitmap? Render(SD.Bitmap source, SD.Rectangle region, AnnotationData mark,
        IReadOnlyList<SD.Rectangle>? eraseMasks = null, IReadOnlyList<SD.Rectangle>? opaqueMasks = null)
    {
        var mode = Mode(mark);
        if (region.Width < 1 || region.Height < 1) return null;
        if (mark.TextOnly != true && mode != RedactStyle.Erase)
            return Render(source, region, mode, mark.Strength ?? DefaultStrength, mark.Seed ?? 0,
                mark.BlurRadius, mark.PixelateSize, opaqueMasks);
        if (mark.TextOnly == true && mark.TextRects is null) return null;

        var imageBounds = new SD.Rectangle(0, 0, source.Width, source.Height);
        var masks = Masks(mark, region).Select(r => SD.Rectangle.Intersect(r, imageBounds))
            .Where(r => r.Width > 0 && r.Height > 0).ToArray();
        var output = new byte[checked(region.Width * region.Height * 4)];
        if (mode == RedactStyle.Erase && masks.Length > 0)
        {
            var sample = SD.Rectangle.Intersect(SD.Rectangle.Inflate(region, 3, 3), imageBounds);
            using var crop = Crop(source, sample);
            var pixels = ReadPixels(crop);
            SD.Rectangle Local(SD.Rectangle r) => new(r.X - sample.X, r.Y - sample.Y, r.Width, r.Height);
            var exclusions = masks.Concat(eraseMasks ?? []).Concat(opaqueMasks ?? [])
                .Where(r => r.IntersectsWith(sample)).Select(Local).ToArray();
            foreach (var box in masks)
                BackgroundFill.Fill(pixels, sample.Width, sample.Height, Local(box), exclusions, output, Local(region));
        }
        else
        {
            foreach (var box in masks)
            {
                using var crop = Render(source, box, mode, mark.Strength ?? DefaultStrength, mark.Seed ?? 0,
                    mark.BlurRadius, mark.PixelateSize, opaqueMasks);
                var pixels = crop is null ? null : ReadPixels(crop);
                for (int y = 0; y < box.Height; y++)
                {
                    int at = ((box.Y - region.Y + y) * region.Width + box.X - region.X) * 4;
                    pixels?.AsSpan(y * box.Width * 4, box.Width * 4).CopyTo(output.AsSpan(at));
                    for (int x = 0; x < box.Width; x++) output[at + x * 4 + 3] = 255;
                }
            }
        }
        var tile = new SD.Bitmap(region.Width, region.Height, SD.Imaging.PixelFormat.Format32bppArgb);
        CopyPixels(tile, output, write: true);
        return tile;
    }

    internal static SD.Bitmap Crop(SD.Bitmap source, SD.Rectangle region)
    {
        var crop = new SD.Bitmap(region.Width, region.Height, SD.Imaging.PixelFormat.Format32bppArgb);
        lock (source)
        {
            using var graphics = SD.Graphics.FromImage(crop);
            graphics.CompositingMode = SD.Drawing2D.CompositingMode.SourceCopy;
            graphics.DrawImage(source, new SD.Rectangle(0, 0, region.Width, region.Height), region, SD.GraphicsUnit.Pixel);
        }
        return crop;
    }

    private static byte[] ReadPixels(SD.Bitmap image)
    {
        var pixels = new byte[checked(image.Width * image.Height * 4)];
        CopyPixels(image, pixels, write: false);
        return pixels;
    }

    private static void CopyPixels(SD.Bitmap image, byte[] pixels, bool write)
    {
        int stride = image.Width * 4;
        var data = image.LockBits(new SD.Rectangle(0, 0, image.Width, image.Height),
            write ? SD.Imaging.ImageLockMode.WriteOnly : SD.Imaging.ImageLockMode.ReadOnly, image.PixelFormat);
        try
        {
            for (int y = 0; y < image.Height; y++)
            {
                nint row = data.Scan0 + y * data.Stride;
                if (write) System.Runtime.InteropServices.Marshal.Copy(pixels, y * stride, row, stride);
                else System.Runtime.InteropServices.Marshal.Copy(row, pixels, y * stride, stride);
            }
        }
        finally { image.UnlockBits(data); }
    }

    /// <summary>
    /// The image that fills a redaction covering <paramref name="region"/> of
    /// <paramref name="source"/>, in source pixels. The bitmap is always exactly
    /// <paramref name="region"/>'s size: any part of the region hanging off the image is
    /// left black, so dragging a redaction half off the canvas keeps covering what it
    /// covered instead of stretching the remaining pixels across the whole mark.
    /// Returns null for a degenerate region; the caller paints flat black.
    /// </summary>
    public static SD.Bitmap? Render(
        SD.Bitmap source, SD.Rectangle region, RedactStyle style, int strength, int seed,
        int? blurRadius = null, int? pixelateSize = null, IReadOnlyList<SD.Rectangle>? opaqueMasks = null)
    {
        if (region.Width < 1 || region.Height < 1) return null;
        if (style == RedactStyle.BlackOut) return null;

        SD.Rectangle inside = SD.Rectangle.Intersect(
            region, new SD.Rectangle(0, 0, source.Width, source.Height));
        if (inside.Width < 1 || inside.Height < 1) return null;

        // Store the mask in an opaque format. Resampling at a mosaic tile edge
        // can introduce alpha even when every source pixel is opaque.
        var crop = new SD.Bitmap(inside.Width, inside.Height, SD.Imaging.PixelFormat.Format32bppRgb);
        try
        {
            var whole = new SD.Rectangle(0, 0, crop.Width, crop.Height);
            // A partially transparent effect would let the original canvas show
            // through the mask. Composite the sample on black before filtering.
            lock (source)
            {
                using var graphics = SD.Graphics.FromImage(crop);
                graphics.Clear(SD.Color.Black);
                graphics.DrawImage(source, whole, inside, SD.GraphicsUnit.Pixel);
                foreach (var mask in opaqueMasks ?? [])
                {
                    var overlap = SD.Rectangle.Intersect(mask, inside);
                    if (overlap.Width > 0 && overlap.Height > 0)
                        graphics.FillRectangle(SD.Brushes.Black, overlap.X - inside.X, overlap.Y - inside.Y,
                            overlap.Width, overlap.Height);
                }
            }
            switch (style)
            {
                case RedactStyle.Pixelate:
                    if (pixelateSize is int cell) BitmapEffects.Pixelate(crop, whole, Math.Clamp(cell, 2, 64));
                    else BitmapEffects.PixelateRandomized(crop, whole, seed, CellFor(strength));
                    break;
                case RedactStyle.BlurSmooth:
                    BitmapEffects.Blur(crop, whole, Math.Clamp(blurRadius ?? RadiusFor(strength), 1, 64));
                    break;
                case RedactStyle.BlurSecure:
                    // Reduce spatial detail first, then smooth the mosaic so it
                    // reads as a blur rather than a grid of squares.
                    BitmapEffects.PixelateRandomized(crop, whole, seed, Math.Max(3, CellFor(strength)));
                    BitmapEffects.Blur(crop, whole, Math.Clamp(blurRadius ?? Math.Max(2, RadiusFor(strength) / 2), 1, 64));
                    break;
            }

            if (inside == region)
                return crop;

            // Part of the mark hangs off the image: compose onto a black tile of the mark's
            // own size so the covered pixels stay 1:1 under it.
            var tile = new SD.Bitmap(region.Width, region.Height, SD.Imaging.PixelFormat.Format32bppRgb);
            try
            {
                using (var g = SD.Graphics.FromImage(tile))
                {
                    g.Clear(SD.Color.Black);
                    g.DrawImageUnscaled(crop, inside.X - region.X, inside.Y - region.Y);
                }
            }
            catch
            {
                tile.Dispose();
                throw;
            }
            crop.Dispose();
            return tile;
        }
        catch
        {
            crop.Dispose();
            throw;
        }
    }
}
