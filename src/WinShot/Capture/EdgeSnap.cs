// -----------------------------------------------------------------------------------------
// Ported from Microsoft PowerToys — src/modules/MeasureTool/MeasureToolCore/EdgeDetection.cpp
// and BGRATextureView.h (https://github.com/microsoft/PowerToys).
//
// Copyright (c) Microsoft Corporation.
// Licensed under the MIT License.
//
// The full MIT permission notice travels with this port in THIRD_PARTY_NOTICES.md at the
// repository root, which ships alongside the binary.
// -----------------------------------------------------------------------------------------

using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using SD = System.Drawing;
using SDI = System.Drawing.Imaging;

namespace WinShot.Capture;

/// <summary>
/// Four independent colour-delta rays cast from one pixel of a frozen bitmap: left and right
/// walk that pixel's scanline, top and bottom walk its column, and each stops at the first
/// pixel that is no longer close to the <em>fixed</em> starting pixel. That makes it a
/// contiguous-run walk rather than a gradient detector — and it is why hovering an empty gap
/// measures the gap for free, the same as hovering an object measures the object.
///
/// The bitmap is locked for the life of the instance and read stride-indexed, because a
/// row's pitch is not width * 4 and <c>Bitmap.GetPixel</c> would re-enter GDI+ per pixel.
/// Keep that life short: GDI+ refuses to DRAW a bitmap whose bits are locked, and the
/// selector blits the frozen snapshot on every frame. One lock per read pass, not per session.
/// </summary>
public sealed class EdgeSnap : IDisposable
{
    /// <summary>PowerToys' tuned default for the summed-L1 metric.</summary>
    public const byte DefaultTolerance = 30;

    private readonly SD.Bitmap _bitmap;
    private SDI.BitmapData? _data;
    private IntPtr _scan0;
    private int _stride;

    private EdgeSnap(SD.Bitmap bitmap)
    {
        _bitmap = bitmap;
        Width = bitmap.Width;
        Height = bitmap.Height;
        // Ask for the format the bitmap already is where that is a 32-bit one: a mismatch
        // makes LockBits convert the WHOLE bitmap into a scratch buffer, which on a
        // virtual-desktop snapshot is tens of megabytes per read pass. The three 32-bit
        // layouts differ only in what the top byte means, and the metric below reads all
        // four bytes as a distance, so a constant alpha contributes a constant zero.
        _data = bitmap.LockBits(
            new SD.Rectangle(0, 0, Width, Height),
            SDI.ImageLockMode.ReadOnly,
            LockFormat(bitmap));
        _scan0 = _data.Scan0;
        _stride = _data.Stride;
    }

    private static SDI.PixelFormat LockFormat(SD.Bitmap bitmap) => bitmap.PixelFormat switch
    {
        SDI.PixelFormat.Format32bppArgb or
        SDI.PixelFormat.Format32bppRgb or
        SDI.PixelFormat.Format32bppPArgb => bitmap.PixelFormat,
        _ => SDI.PixelFormat.Format32bppArgb,
    };

    public int Width { get; }

    public int Height { get; }

    /// <summary>Locks <paramref name="frozen"/> for reading until the returned instance is
    /// disposed. The caller must not dispose the bitmap first.</summary>
    public static EdgeSnap Lock(SD.Bitmap frozen)
    {
        ArgumentNullException.ThrowIfNull(frozen);
        return new EdgeSnap(frozen);
    }

    /// <summary>The 32-bit pixel at (x, y); undefined outside the bitmap.</summary>
    public unsafe uint PixelAt(int x, int y)
    {
        if (_data is null || x < 0 || y < 0 || x >= Width || y >= Height)
            return 0;
        return *(uint*)((byte*)_scan0 + (nint)y * _stride + x * 4);
    }

    public SD.Color ColorAt(int x, int y)
    {
        uint px = PixelAt(x, y);
        return SD.Color.FromArgb((int)((px >> 16) & 0xFF), (int)((px >> 8) & 0xFF), (int)(px & 0xFF));
    }

    /// <summary>
    /// The contiguous run around <paramref name="cursor"/>, as an ordinary rectangle: the four
    /// rays return the LAST similar coordinate on each side, so the run is inclusive on both
    /// ends and <c>Width = right - left + 1</c>. Getting that +1 wrong is the classic off-by-one
    /// in this feature — every measurement would read one pixel short.
    /// </summary>
    public unsafe SD.Rectangle DetectEdges(SD.Point cursor, byte tolerance, bool perChannel = false)
    {
        // The walk clamps the cursor to [1, dim-2] so it can never read out of bounds; a
        // bitmap thinner than three pixels has no room for that and is simply all one run.
        if (_data is null || Width < 3 || Height < 3 || tolerance == byte.MaxValue)
            return new SD.Rectangle(0, 0, Width, Height);

        int x = Math.Clamp(cursor.X, 1, Width - 2);
        int y = Math.Clamp(cursor.Y, 1, Height - 2);
        byte* origin = (byte*)_scan0 + (nint)y * _stride + x * 4;
        uint start = *(uint*)origin;
        return SD.Rectangle.FromLTRB(
            x - Walk(origin, start, -4, x, tolerance, perChannel),
            y - Walk(origin, start, -_stride, y, tolerance, perChannel),
            x + 1 + Walk(origin, start, 4, Width - x - 1, tolerance, perChannel),
            y + 1 + Walk(origin, start, _stride, Height - y - 1, tolerance, perChannel));
    }

    // Each ray is bounded by its distance to the last valid pixel. Always compare
    // against the original color, even after skipping an entire matching block.
    private static unsafe int Walk(byte* pixel, uint start, int step, int count, byte tolerance, bool perChannel)
    {
        int matched = 0;
        if (Avx2.IsSupported && (step == 4 || step == -4))
        {
            var reference = Vector256.Create(start).AsByte();
            while (count - matched >= 8)
            {
                var block = Vector256.Load(pixel + (step < 0 ? -32 : 4));
                if (block != reference)
                {
                    var delta = Avx2.SubtractSaturate(block, reference) | Avx2.SubtractSaturate(reference, block);
                    if (perChannel)
                    {
                        if (Avx2.SubtractSaturate(delta, Vector256.Create(tolerance)) != Vector256<byte>.Zero)
                            break;
                    }
                    else
                    {
                        var pairs = Avx2.MultiplyAddAdjacent(delta, Vector256.Create((sbyte)1));
                        var sums = Avx2.MultiplyAddAdjacent(pairs, Vector256.Create((short)1));
                        if (Vector256.GreaterThanAny(sums, Vector256.Create((int)tolerance)))
                            break;
                    }
                }
                matched += 8;
                pixel += step * 8;
            }
        }
        // Columns are strided. This also resolves the first partial/mismatched
        // block in ray order and handles machines without AVX2.
        while (matched < count)
        {
            pixel += step;
            uint next = *(uint*)pixel;
            if (next != start && !PixelsClose(start, next, tolerance, perChannel))
                break;
            matched++;
        }
        return matched;
    }

    /// <summary>
    /// PowerToys' two metrics over the four bytes of a pixel. Per-channel is strict: every
    /// channel must be within tolerance. The default is summed L1.
    ///
    /// ONE DELIBERATE DEVIATION FROM THE PORT. The original masks <c>_mm_sad_epu8</c>'s
    /// result with <c>uint8_t</c>'s max, so a summed distance past 255 wraps: a blue button
    /// on a white card scores 224 + 192 + 112 = 528, wraps to 16, and reads as the SAME
    /// COLOUR at any sane tolerance — the ruler walks straight through the edge it exists to
    /// find. This clamps instead of wrapping. Below 256 the two are identical, which is the
    /// entire range the tuned default of 30 lives in, so the tuning is untouched; above it,
    /// pairs that were accidentally "close" are now correctly far apart.
    /// </summary>
    internal static bool PixelsClose(uint pixel1, uint pixel2, byte tolerance, bool perChannel)
    {
        int d0 = Math.Abs((int)(pixel1 & 0xFF) - (int)(pixel2 & 0xFF));
        int d1 = Math.Abs((int)((pixel1 >> 8) & 0xFF) - (int)((pixel2 >> 8) & 0xFF));
        int d2 = Math.Abs((int)((pixel1 >> 16) & 0xFF) - (int)((pixel2 >> 16) & 0xFF));
        int d3 = Math.Abs((int)((pixel1 >> 24) & 0xFF) - (int)((pixel2 >> 24) & 0xFF));

        if (perChannel)
            return Math.Max(Math.Max(d0, d1), Math.Max(d2, d3)) <= tolerance;

        return Math.Min(d0 + d1 + d2 + d3, 255) <= tolerance;
    }

    public void Dispose()
    {
        var data = _data;
        _data = null;
        _scan0 = IntPtr.Zero;
        _stride = 0;
        if (data is null)
            return;
        try { _bitmap.UnlockBits(data); }
        catch (Exception) { /* the bitmap was already disposed by someone else */ }
    }
}
