using System.Buffers;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using WinShot.Core;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using D2 = System.Drawing.Drawing2D;
using SD = System.Drawing;

namespace WinShot.Editor;

public static class BitmapEffects
{
    internal static unsafe void Pixelate(SD.Bitmap bitmap, SD.Rectangle region, int size)
    {
        var data = bitmap.LockBits(region, SD.Imaging.ImageLockMode.ReadWrite, SD.Imaging.PixelFormat.Format32bppRgb);
        try
        {
            for (int y = 0; y < region.Height; y += size)
            for (int x = 0; x < region.Width; x += size)
            {
                int h = Math.Min(size, region.Height - y), w = Math.Min(size, region.Width - x);
                int b = 0, g = 0, r = 0;
                for (int j = 0; j < h; j++)
                for (int i = 0; i < w; i++)
                {
                    byte* pixel = (byte*)data.Scan0 + (y + j) * data.Stride + (x + i) * 4;
                    b += pixel[0]; g += pixel[1]; r += pixel[2];
                }
                int count = w * h;
                for (int j = 0; j < h; j++)
                for (int i = 0; i < w; i++)
                {
                    byte* pixel = (byte*)data.Scan0 + (y + j) * data.Stride + (x + i) * 4;
                    pixel[0] = (byte)(count == 1 ? 0 : b / count);
                    pixel[1] = (byte)(count == 1 ? 0 : g / count);
                    pixel[2] = (byte)(count == 1 ? 0 : r / count);
                }
            }
        }
        finally { bitmap.UnlockBits(data); }
    }

    /// <summary>
    /// Pixelates a region of the bitmap in place using roughly cellSize-pixel blocks,
    /// where every mosaic cell additionally gets random brightness/channel jitter so
    /// the original text cannot be reconstructed by averaging attacks. The jitter
    /// sequence is derived from <paramref name="seed"/>, which makes one apply
    /// deterministic so undo/redo replays the exact same pixels; callers draw the
    /// seed from a per-application random source.
    /// </summary>
    public static unsafe void PixelateRandomized(SD.Bitmap bmp, SD.Rectangle region, int seed, int cellSize = 12)
    {
        region.Intersect(new SD.Rectangle(0, 0, bmp.Width, bmp.Height));
        if (region.Width < 2 || region.Height < 2) return;

        int sw = Math.Max(1, (int)Math.Round(region.Width / (double)cellSize));
        int sh = Math.Max(1, (int)Math.Round(region.Height / (double)cellSize));

        using var small = new SD.Bitmap(sw, sh, SD.Imaging.PixelFormat.Format32bppArgb);
        using (var gs = SD.Graphics.FromImage(small))
        {
            gs.InterpolationMode = D2.InterpolationMode.HighQualityBilinear;
            gs.PixelOffsetMode = D2.PixelOffsetMode.Half;
            gs.DrawImage(bmp, new SD.Rectangle(0, 0, sw, sh), region, SD.GraphicsUnit.Pixel);
        }

        var rng = new Random(seed);
        var data = small.LockBits(new SD.Rectangle(0, 0, sw, sh),
            SD.Imaging.ImageLockMode.ReadWrite, SD.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < sh; y++)
            {
                byte* p = (byte*)data.Scan0 + (nint)y * data.Stride;
                for (int x = 0; x < sw; x++, p += 4)
                {
                    int shift = rng.Next(-26, 27);
                    // Keep the seeded draws in R, G, B order despite BGRA storage.
                    p[2] = (byte)Math.Clamp(p[2] + shift + rng.Next(-12, 13), 0, 255);
                    p[1] = (byte)Math.Clamp(p[1] + shift + rng.Next(-12, 13), 0, 255);
                    p[0] = (byte)Math.Clamp(p[0] + shift + rng.Next(-12, 13), 0, 255);
                }
            }
        }
        finally { small.UnlockBits(data); }

        using var gd = SD.Graphics.FromImage(bmp);
        gd.InterpolationMode = D2.InterpolationMode.NearestNeighbor;
        gd.PixelOffsetMode = D2.PixelOffsetMode.Half;
        gd.CompositingMode = D2.CompositingMode.SourceCopy;
        gd.DrawImage(small, region, new SD.Rectangle(0, 0, sw, sh), SD.GraphicsUnit.Pixel);
    }

    /// <summary>
    /// Blurs a region of the bitmap in place. Three passes of a clamped running-sum
    /// box blur approximate a Gaussian, giving a smooth blur (distinct from the
    /// hard-edged mosaic produced by <see cref="PixelateRandomized"/>).
    /// </summary>
    public static unsafe void Blur(SD.Bitmap bmp, SD.Rectangle region, int radius = 6)
    {
        region.Intersect(new SD.Rectangle(0, 0, bmp.Width, bmp.Height));
        int w = region.Width, h = region.Height;
        if (w < 2 || h < 2 || radius < 1) return;

        int bytes = checked(w * h * 4);
        int workers = Math.Min(Math.Clamp(Environment.ProcessorCount, 1, 8),
            Math.Min(h, Math.Min(w, Math.Max(1, bytes / (256 * 1024)))));
        var data = bmp.LockBits(region, SD.Imaging.ImageLockMode.ReadWrite, SD.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            byte[] scratch = ArrayPool<byte>.Shared.Rent(bytes);
            try
            {
                fixed (byte* buffer = scratch)
                {
                    nint temp = (nint)buffer;
                    nint pixels = data.Scan0;
                    int stride = data.Stride;
                    // Each phase owns disjoint rows or columns. All workers finish
                    // reading the input before the next phase writes back to it.
                    void Horizontal(int i) => BlurRows((byte*)pixels, stride, (byte*)temp, w,
                        i * h / workers, (i + 1) * h / workers, Math.Min(radius, w - 1));
                    void Vertical(int i) => BlurColumns((byte*)temp, (byte*)pixels, stride, w, h,
                        i * w / workers, (i + 1) * w / workers, Math.Min(radius, h - 1));

                    for (int pass = 0; pass < 3; pass++)
                    {
                        if (workers == 1) { Horizontal(0); Vertical(0); }
                        else
                        {
                            Parallel.For(0, workers, Horizontal);
                            Parallel.For(0, workers, Vertical);
                        }
                    }
                }
            }
            finally { ArrayPool<byte>.Shared.Return(scratch); }
        }
        finally { bmp.UnlockBits(data); }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe Vector128<int> Channels(byte* p) =>
        Sse41.IsSupported ? Sse41.ConvertToVector128Int32(p) :
        Vector128.Create((int)p[0], p[1], p[2], p[3]);

    // ceil(2^24 / n) rounds up by less than one unit. For n <= 256,
    // 255*n*n < 2^24, so the error cannot carry even a remainder of n-1
    // into the next integer. Products fit in 32 unsigned bits.
    private static uint Reciprocal(int n) => n <= 256 ? ((1u << 24) + (uint)n - 1) / (uint)n : 0;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe void StoreMean(byte* dst, Vector128<int> sum, int count, uint scale)
    {
        if (scale == 0)
        {
            // Large custom radii use a wider reciprocal. The maximum sum fits
            // in an int for GDI+ bitmap dimensions.
            ulong reciprocal = ((1UL << 48) + (uint)count - 1) / (uint)count;
            for (int c = 0; c < 4; c++)
                dst[c] = (byte)(((ulong)sum[c] * reciprocal) >> 48);
            return;
        }

        var average = ((sum.AsUInt32() * scale) >> 24).AsInt32();
        if (Sse2.IsSupported)
        {
            var words = Sse2.PackSignedSaturate(average, average);
            *(uint*)dst = Sse2.PackUnsignedSaturate(words, words).AsUInt32().ToScalar();
        }
        else
        {
            for (int c = 0; c < 4; c++) dst[c] = (byte)average[c];
        }
    }

    private static unsafe void BlurRows(byte* source, int stride, byte* scratch,
        int w, int start, int end, int r)
    {
        uint interior = Reciprocal(2 * r + 1);
        for (int y = start; y < end; y++)
        {
            byte* row = source + (nint)y * stride;
            byte* dst = scratch + y * w * 4;
            var sum = Vector128<int>.Zero;
            for (int k = 0; k <= r; k++) sum += Channels(row + k * 4);
            int count = r + 1;
            for (int x = 0; x < w; x++)
            {
                StoreMean(dst + x * 4, sum, count, count == 2 * r + 1 ? interior : Reciprocal(count));
                if (x + r + 1 < w) { sum += Channels(row + (x + r + 1) * 4); count++; }
                if (x >= r) { sum -= Channels(row + (x - r) * 4); count--; }
            }
        }
    }

    private static unsafe void BlurColumns(byte* scratch, byte* target, int stride, int w, int h,
        int start, int end, int r)
    {
        int width = end - start;
        var sums = ArrayPool<Vector128<int>>.Shared.Rent(width);
        try
        {
            Array.Clear(sums, 0, width);
            scratch += start * 4;
            for (int k = 0; k <= r; k++)
                for (int x = 0; x < width; x++)
                    sums[x] += Channels(scratch + (k * w + x) * 4);

            int count = r + 1;
            for (int y = 0; y < h; y++)
            {
                byte* dst = target + (nint)y * stride + start * 4;
                byte* add = y + r + 1 < h ? scratch + (y + r + 1) * w * 4 : null;
                byte* remove = y >= r ? scratch + (y - r) * w * 4 : null;
                uint scale = Reciprocal(count);
                for (int x = 0; x < width; x++)
                {
                    var sum = sums[x];
                    StoreMean(dst + x * 4, sum, count, scale);
                    if (add != null) sum += Channels(add + x * 4);
                    if (remove != null) sum -= Channels(remove + x * 4);
                    sums[x] = sum;
                }
                if (add != null) count++;
                if (remove != null) count--;
            }
        }
        finally { ArrayPool<Vector128<int>>.Shared.Return(sums); }
    }

    /// <summary>Returns a new bitmap resampled to the given pixel size (high-quality bicubic).</summary>
    public static SD.Bitmap Resize(SD.Bitmap source, int width, int height)
    {
        var dst = new SD.Bitmap(width, height, SD.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            using var g = SD.Graphics.FromImage(dst);
            g.InterpolationMode = D2.InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = D2.PixelOffsetMode.Half;
            g.SmoothingMode = D2.SmoothingMode.HighQuality;
            g.CompositingMode = D2.CompositingMode.SourceCopy;
            g.DrawImage(source,
                new SD.Rectangle(0, 0, width, height),
                new SD.Rectangle(0, 0, source.Width, source.Height),
                SD.GraphicsUnit.Pixel);
            return dst;
        }
        catch
        {
            dst.Dispose();
            throw;
        }
    }

    /// <summary>Copies a previously cloned region back into the bitmap (blur undo).</summary>
    public static void RestoreRegion(SD.Bitmap bmp, SD.Bitmap backup, SD.Rectangle region)
    {
        using var g = SD.Graphics.FromImage(bmp);
        g.CompositingMode = D2.CompositingMode.SourceCopy;
        g.DrawImage(backup, region, new SD.Rectangle(0, 0, backup.Width, backup.Height), SD.GraphicsUnit.Pixel);
    }

    /// <summary>
    /// Renders a visual at an explicit pixel size and converts the result to a
    /// GDI bitmap. A VisualBrush is used so the visual's layout offset and any
    /// ancestor transforms (e.g. the editor's zoom/pan view transform) do not
    /// leak into the output, and rendering at the bitmap's pixel size keeps the
    /// export resolution identical to the source regardless of monitor DPI.
    /// </summary>
    public static SD.Bitmap RenderVisual(Visual visual, int pixelWidth, int pixelHeight)
        => RenderVisual(visual, new Rect(0, 0, pixelWidth, pixelHeight));

    internal static SD.Bitmap RenderVisual(Visual visual, Rect region, Rect? screenshot = null)
        => CopyRenderedPixels(RenderTarget(visual, region, screenshot), Int32Rect.Empty);

    internal static RenderTargetBitmap RenderTarget(Visual visual, Rect region, Rect? screenshot = null,
        RenderTargetBitmap? reuse = null, IReadOnlyList<BitmapSource>? sourceTiles = null)
    {
        int pixelWidth = (int)region.Width, pixelHeight = (int)region.Height;
        var brush = new VisualBrush(visual)
        {
            // Absolute viewbox pins the mapping 1:1 even if the visual's
            // content bounds ever differ from its layout size.
            ViewboxUnits = BrushMappingMode.Absolute,
            Viewbox = region,
        };
        var dv = new DrawingVisual();
        using (var dc = dv.RenderOpen())
        {
            var output = new Rect(0, 0, pixelWidth, pixelHeight);
            // CanvasHost paints its own clipped padding in the VisualBrush.
            // Extend only an explicit host background. Hidden padding must stay clear.
            if (screenshot is Rect source && !source.Contains(region) &&
                visual is System.Windows.Controls.Panel { Background: { } background })
            {
                source.Offset(-region.X, -region.Y);
                dc.DrawGeometry(background, null, new CombinedGeometry(GeometryCombineMode.Exclude,
                    new RectangleGeometry(output), new RectangleGeometry(source)));
            }
            if (sourceTiles is not null)
            {
                // The editor's Image elements snap to monitor pixels. Draw their
                // bitmap sources directly on the export pixel grid instead.
                double top = -region.Y;
                foreach (BitmapSource tile in sourceTiles)
                {
                    var placement = new Rect(-region.X, top, tile.PixelWidth, tile.PixelHeight);
                    if (output.IntersectsWith(placement)) dc.DrawImage(tile, placement);
                    top += tile.PixelHeight;
                }
            }
            dc.DrawRectangle(brush, null, output);
        }

        reuse?.Clear();
        var rtb = reuse ?? new RenderTargetBitmap(pixelWidth, pixelHeight, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(dv);
        return rtb;
    }

    internal static unsafe SD.Bitmap CopyRenderedPixels(RenderTargetBitmap target, Int32Rect crop)
    {
        int width = crop.IsEmpty ? target.PixelWidth : crop.Width;
        int height = crop.IsEmpty ? target.PixelHeight : crop.Height;
        var result = new SD.Bitmap(width, height, SD.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            var data = result.LockBits(new SD.Rectangle(0, 0, width, height),
                SD.Imaging.ImageLockMode.WriteOnly, result.PixelFormat);
            try
            {
                target.CopyPixels(crop, data.Scan0, checked(data.Stride * height), data.Stride);
                // Skip already opaque and fully zero pixels. Explicitly zero RGB
                // whenever alpha is zero before handing straight ARGB to encoders.
                for (int y = 0; y < height; y++)
                {
                    var row = new Span<uint>((byte*)data.Scan0 + y * data.Stride, width);
                    int first = row.IndexOfAnyInRange(1u, 0xfeffffffu);
                    if (first < 0) continue;
                    var table = StraightChannel.Value;
                    for (int x = first; x < width; x++)
                    {
                        uint pixel = row[x];
                        if (pixel == 0 || pixel >= 0xff000000u) continue;
                        if (pixel < 0x01000000u)
                        {
                            row[x] = 0;
                            continue;
                        }
                        uint a = (pixel >> 24) << 8;
                        row[x] = (pixel & 0xff000000u) | table[a | (pixel & 255)] |
                            ((uint)table[a | ((pixel >> 8) & 255)] << 8) |
                            ((uint)table[a | ((pixel >> 16) & 255)] << 16);
                    }
                }
            }
            finally { result.UnlockBits(data); }
            return result;
        }
        catch
        {
            result.Dispose();
            throw;
        }
    }

    // WIC unpremultiplication followed by the GDI+ detached copy has its own
    // rounding, especially at low alpha. Evaluate all channel/alpha pairs once
    // instead of converting and redrawing a second full bitmap on every export.
    private static readonly Lazy<byte[]> StraightChannel = new(() =>
    {
        var samples = new uint[256 * 256];
        for (uint a = 0; a <= 255; a++)
            for (uint c = 0; c <= 255; c++)
                samples[a * 256 + c] = (a << 24) | Math.Min(a, c) * 0x010101u;
        var source = BitmapSource.Create(256, 256, 96, 96, PixelFormats.Pbgra32, null, samples, 1024);
        using var converted = CaptureService.CopyToDetachedArgb(source);
        CaptureService.ToBitmapSource(converted).CopyPixels(samples, 1024, 0);
        return Array.ConvertAll(samples, pixel => (byte)pixel);
    });
}
