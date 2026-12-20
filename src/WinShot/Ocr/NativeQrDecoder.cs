using System.Buffers;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Text;
using SD = System.Drawing;
using BgraSnapshot = WinShot.Ocr.OcrService.BgraSnapshot;

namespace WinShot.Ocr;

internal readonly record struct QrDetection(string Text, SD.Rectangle Bounds);

/// <summary>Model 2 QR codes in packed, top-down BGRA screenshots.</summary>
internal static class NativeQrDecoder
{
    internal static QrDetection? DecodeFast(BgraSnapshot image) => DecodeFast(image, out _);

    internal static QrDetection? DecodeFast(BgraSnapshot image, out bool scannedAllRows)
    {
        scannedAllRows = false;
        if (!Valid(image)) return null;
        var source = new Raster(image);
        int stride = Math.Max(1, Math.Min(image.Width, image.Height) / 300);
        // The center stripe lasts six rows even on a two-pixel module.
        // Probe at twice the stride first, filling in gaps on partial hits.
        if (stride == 1)
        {
            var fullScan = Scan(source, 1, out _);
            scannedAllRows = true;
            return fullScan;
        }
        var result = Scan(source, Math.Min(stride * 2, 6), out int hits);
        return result ?? (hits > 0 ? Scan(source, Math.Min(stride, 3), out _) : null);
    }

    internal static QrDetection? DecodeDeep(BgraSnapshot image) => DecodeDeep(image, skipGlobalScan: false);

    internal static QrDetection? DecodeDeep(BgraSnapshot image, bool skipGlobalScan)
    {
        if (!Valid(image)) return null;
        var source = new Raster(image);
        if (!skipGlobalScan && Scan(source, 1, out _) is { } hit) return hit;

        int columns = (image.Width + 7) / 8, rows = (image.Height + 7) / 8;
        int area = columns * rows;
        var thresholds = ArrayPool<byte>.Shared.Rent(3 * area);
        try
        {
            // Cache block ranges so overlapping 40px windows share work.
            var minima = thresholds.AsSpan(area, area);
            var maxima = thresholds.AsSpan(2 * area, area);
            int darkest = 255, brightest = 0;
            for (int row = 0; row < rows; row++)
            for (int col = 0; col < columns; col++)
            {
                var (low, high) = BlockRange(source, col * 8, row * 8);
                minima[row * columns + col] = (byte)low;
                maxima[row * columns + col] = (byte)high;
                darkest = Math.Min(darkest, low);
                brightest = Math.Max(brightest, high);
            }
            if (brightest - darkest < 14) return null;
            for (int row = 0; row < rows; row++)
            for (int col = 0; col < columns; col++)
            {
                int low = 255, high = 0;
                for (int y = Math.Max(row - 2, 0); y <= Math.Min(rows - 1, row + 2); y++)
                for (int x = Math.Max(col - 2, 0); x <= Math.Min(columns - 1, col + 2); x++)
                {
                    low = Math.Min(low, minima[y * columns + x]);
                    high = Math.Max(high, maxima[y * columns + x]);
                }
                // Carry the threshold across flat interiors of large modules.
                int index = row * columns + col;
                thresholds[index] = high - low >= 14 ? (byte)((low + high + 1) / 2)
                    : col > 0 ? thresholds[index - 1] : row > 0 ? thresholds[index - columns] : (byte)128;
            }
            return Scan(new Raster(image, thresholds), 1, out _);
        }
        finally { ArrayPool<byte>.Shared.Return(thresholds); }
    }

    private static bool Valid(BgraSnapshot image) =>
        image.Width >= 21 && image.Height >= 21 && (long)image.Width * image.Height <= image.Pixels.Length / 4;

    private readonly struct Raster(BgraSnapshot image, byte[]? thresholds = null)
    {
        public readonly int Width = image.Width, Height = image.Height;
        public readonly byte[] Pixels = image.Pixels;
        public readonly byte[]? Thresholds = thresholds;

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public int Luma(int x, int y)
        {
            int i = (y * Width + x) * 4;
            return (15 * Pixels[i] + 75 * Pixels[i + 1] + 38 * Pixels[i + 2]) >> 7;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool Dark(int x, int y) => Luma(x, y) <
            (Thresholds == null ? 128 : Thresholds[(y >> 3) * ((Width + 7) >> 3) + (x >> 3)]);

        public bool Inside(int x, int y) => (uint)x < Width && (uint)y < Height;
    }

    private readonly record struct Finder(Vector2 Center, float Pitch, bool Dark, int Hits);

    // Sum BG and RA pairs separately, then combine to one signed comparison per pixel.
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe Vector256<int> WeightedLuma(byte* p)
    {
        var pairs = Avx2.MultiplyAddAdjacent(Avx.LoadVector256(p), Vector256.Create(0x00264B0F).AsSByte());
        return Avx2.MultiplyAddAdjacent(pairs, Vector256.Create((short)1));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe uint DarkMask(byte* p, Vector256<int> cutoff) =>
        (uint)Avx.MoveMask(Avx2.CompareGreaterThan(cutoff, WeightedLuma(p)).AsSingle());

    private static unsafe (int Low, int High) BlockRange(Raster image, int left, int top)
    {
        int right = Math.Min(left + 8, image.Width), bottom = Math.Min(top + 8, image.Height);
        if (Avx2.IsSupported && right - left == 8)
        {
            var minima = Vector256.Create(255 << 7);
            var maxima = Vector256<int>.Zero;
            fixed (byte* pixels = image.Pixels)
            for (int y = top; y < bottom; y++)
            {
                var luma = WeightedLuma(pixels + (y * image.Width + left) * 4);
                minima = Avx2.Min(minima, luma);
                maxima = Avx2.Max(maxima, luma);
            }
            // The fixed-point luma shift is monotonic, so reduce before rounding.
            var low = Sse41.Min(minima.GetLower(), minima.GetUpper());
            var high = Sse41.Max(maxima.GetLower(), maxima.GetUpper());
            low = Sse41.Min(low, Sse2.Shuffle(low, 0x4e));
            high = Sse41.Max(high, Sse2.Shuffle(high, 0x4e));
            return (Math.Min(low.ToScalar(), low.GetElement(1)) >> 7,
                Math.Max(high.ToScalar(), high.GetElement(1)) >> 7);
        }

        int darkest = 255, brightest = 0;
        for (int y = top; y < bottom; y++)
        for (int x = left; x < right; x++)
        {
            int luma = image.Luma(x, y);
            darkest = Math.Min(darkest, luma);
            brightest = Math.Max(brightest, luma);
        }
        return (darkest, brightest);
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe QrDetection? Scan(Raster image, int stride, out int count)
    {
        count = 0;
        Span<Finder> found = stackalloc Finder[64];
        var cutoff = Vector256.Create(128 << 7);
        fixed (byte* pixels = image.Pixels)
        for (int y = stride / 2; y < image.Height; y += stride)
        {
            byte* row = pixels + y * image.Width * 4;
            int a = 0, b = 0, c = 0, d = 0, e = 0;
            uint last = 0;
            int localRow = (y >> 3) * ((image.Width + 7) >> 3);
            // A transition completes a five-run window of either polarity.
            // Bits arrive in image order, with a final sentinel for cropped symbols.
            for (int x = 0; x <= image.Width;)
            {
                uint changes;
                if (Avx2.IsSupported && x <= image.Width - 32)
                {
                    byte* p = row + 4 * x;
                    uint bits;
                    if (image.Thresholds is { } local)
                    {
                        int i = localRow + (x >> 3);
                        bits = DarkMask(p, Vector256.Create(local[i] << 7)) |
                            DarkMask(p + 32, Vector256.Create(local[i + 1] << 7)) << 8 |
                            DarkMask(p + 64, Vector256.Create(local[i + 2] << 7)) << 16 |
                            DarkMask(p + 96, Vector256.Create(local[i + 3] << 7)) << 24;
                    }
                    else
                    {
                        bits = DarkMask(p, cutoff) | DarkMask(p + 32, cutoff) << 8 |
                            DarkMask(p + 64, cutoff) << 16 | DarkMask(p + 96, cutoff) << 24;
                    }
                    changes = bits ^ (bits << 1 | last);
                    last = bits >> 31;
                }
                else
                {
                    changes = 0;
                    for (int j = 0; j < 32 && x + j <= image.Width; j++)
                    {
                        uint bit = x + j == image.Width ? last ^ 1 : image.Dark(x + j, y) ? 1u : 0;
                        changes |= (last ^ bit) << j;
                        last = bit;
                    }
                }
                while (changes != 0)
                {
                    int end = x + BitOperations.TrailingZeroCount(changes);
                    changes &= changes - 1;
                    int width = end - a;
                    if (width >= 7 && Ratio(b - a, c - b, d - c, e - d, end - e, width))
                        Check(image, (c + d) / 2, y, width, found, ref count);
                    a = b; b = c; c = d; d = e; e = end;
                }
                x += 32;
            }
        }
        return count < 3 ? null : Locate(image, found[..count]);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static bool Ratio(int a, int b, int c, int d, int e, int total)
    {
        // In units of 1/7 pixel, allow +/- half a module on the four
        // narrow runs and +/- one on the core, plus rounding tolerance.
        int margin = (total >> 1) + 2;
        int lower = Math.Max(1, total - margin);
        uint range = (uint)(total + margin - lower);
        return (uint)(7 * c - 2 * total + 2) <= 2 * total + 4 &
               (uint)(7 * a - lower) <= range & (uint)(7 * b - lower) <= range &
               (uint)(7 * d - lower) <= range & (uint)(7 * e - lower) <= range;
    }

    private static bool Cross(Raster image, int x, int y, int dx, int dy, int expected, bool dark,
        out float shift, out int width)
    {
        shift = width = 0;
        if (image.Dark(x, y) != dark) return false;
        int limit = expected * 2 / 3 + 2;
        int left = 1, right = 1;
        bool At(int offset, bool color)
        {
            int xx = x + dx * offset, yy = y + dy * offset;
            return image.Inside(xx, yy) && image.Dark(xx, yy) == color;
        }
        while (left <= limit && At(-left, dark)) left++;
        while (right <= limit && At(right, dark)) right++;
        int core = left + right - 1;
        if (core * 5 < expected || core > limit) return false;
        shift = (right - left) * .5f;
        int b = 0, d = 0, a = 0, e = 0;
        while (b <= limit && At(-left - b, !dark)) b++;
        while (d <= limit && At(right + d, !dark)) d++;
        // On diagonals an adjoining data module can extend the outer border.
        int outer = dy != 0 && dx != 0 ? Math.Max(1, (b + d + 1) / 2) : limit;
        while (a < outer && At(-left - b - a, dark)) a++;
        while (e < outer && At(right + d + e, dark)) e++;
        width = a + b + core + d + e;
        return width >= expected * .55 && width <= expected * 1.65 &&
               Ratio(a, b, core, d, e, width);
    }

    private static void Check(Raster image, int x, int y, int width, Span<Finder> found, ref int count)
    {
        bool dark = image.Dark(x, y);
        if (!Cross(image, x, y, 0, 1, width, dark, out float sy, out int vertical)) return;
        float cy = y + .5f + sy;
        y = (int)cy;
        if (!Cross(image, x, y, 1, 0, vertical, dark, out float sx, out int horizontal)) return;
        float cx = x + .5f + sx;
        x = (int)cx;
        if (!Cross(image, x, y, 1, 1, width, dark, out _, out _) &&
            !Cross(image, x, y, 1, -1, width, dark, out _, out _)) return;

        var center = new Vector2(cx, cy);
        float pitch = (horizontal + vertical) / 14f;
        for (int i = 0; i < count; i++)
        {
            ref Finder f = ref found[i];
            if (f.Dark != dark || Vector2.DistanceSquared(f.Center, center) > pitch * pitch * 2) continue;
            float weight = 1f / (f.Hits + 1);
            f = new(Vector2.Lerp(f.Center, center, weight), f.Pitch + weight * (pitch - f.Pitch), dark, f.Hits + 1);
            return;
        }
        if (count < found.Length) found[count++] = new(center, pitch, dark, 1);
    }

    private readonly record struct Triangle(Finder Origin, Finder Right, Finder Down, float Score);

    private static QrDetection? Locate(Raster image, Span<Finder> found)
    {
        // Bound the work on repeated patterns, e.g. halftones and tiled icons.
        Span<Triangle> choices = stackalloc Triangle[12];
        int count = 0;
        for (int i = 0; i < found.Length; i++)
        for (int j = 0; j < found.Length; j++)
        {
            var a = found[i];
            var b = found[j];
            if (i == j || a.Dark != b.Dark || Math.Abs(a.Pitch - b.Pitch) > .55f * a.Pitch) continue;
            var u = b.Center - a.Center;
            float width = u.Length();
            if (width < 8 * a.Pitch || width > 215 * a.Pitch) continue;
            for (int k = j + 1; k < found.Length; k++)
            {
                var c = found[k];
                if (i == k || a.Dark != c.Dark || Math.Abs(a.Pitch - c.Pitch) > .55f * a.Pitch) continue;
                var v = c.Center - a.Center;
                float height = v.Length();
                if (height < width * .63f || height > width * 1.58f) continue;
                float skew = Math.Abs(Vector2.Dot(u, v)) / (width * height);
                if (skew > .38f) continue;
                float score = skew + Math.Abs(width - height) / (width + height) +
                    (Math.Abs(b.Pitch - a.Pitch) + Math.Abs(c.Pitch - a.Pitch)) / (4 * a.Pitch) +
                    .5f / Math.Min(a.Hits, Math.Min(b.Hits, c.Hits));
                int pos = count;
                while (pos > 0 && score < choices[pos - 1].Score) pos--;
                if (pos >= choices.Length) continue;
                count = Math.Min(count + 1, choices.Length);
                for (int m = count - 1; m > pos; m--) choices[m] = choices[m - 1];
                choices[pos] = Det(u, v) > 0 ? new(a, b, c, score) : new(a, c, b, score);
            }
        }
        foreach (var t in choices[..count])
        {
            Vector2 u = t.Right.Center - t.Origin.Center, v = t.Down.Center - t.Origin.Center;
            // An oblique horizontal cut through a square is longer by 1/cos(theta).
            float pitch = (t.Origin.Pitch + t.Right.Pitch + t.Down.Pitch) / 3;
            float modules = (u.Length() + v.Length()) / (2 * pitch) *
                            u.Length() / Math.Max(Math.Abs(u.X), Math.Abs(u.Y));
            int estimate = Math.Clamp((int)Math.Round((modules - 10) / 4), 1, 40);
            int radius = Math.Max(1, estimate / 8);
            for (int delta = 0; delta <= 2 * radius; delta++)
            {
                int version = estimate + ((delta & 1) == 0 ? delta / 2 : -(delta + 1) / 2);
                if (version is < 1 or > 40) continue;
                int n = version * 4 + 17;
                var grid = new Grid(t.Origin.Center, u, v, n, 0, 0);
                if (Read(image, grid, t.Origin.Dark) is { } hit) return hit;
                if (version > 1 && Align(image, grid, t.Origin.Dark) is { } adjusted &&
                    Read(image, adjusted, t.Origin.Dark) is { } refined) return refined;
            }
        }
        return null;
    }

    private static float Det(Vector2 a, Vector2 b) => a.X * b.Y - a.Y * b.X;

    // Coordinates are in modules, with (0,0) at the outside corner.
    // G and H are the projective terms in a basis formed by the finder arms.
    private readonly record struct Grid(Vector2 Origin, Vector2 U, Vector2 V, int N, float G, float H)
    {
        public Vector2 Map(float x, float y)
        {
            float s = (x - 3.5f) / (N - 7), t = (y - 3.5f) / (N - 7);
            return Origin + (U * (s * (1 + G)) + V * (t * (1 + H))) / (1 + G * s + H * t);
        }

        public SD.Rectangle Bounds(Raster image)
        {
            Vector2 a = Map(0, 0), b = Map(N, 0), c = Map(0, N), d = Map(N, N);
            var min = Vector2.Max(Vector2.Zero, Vector2.Min(Vector2.Min(a, b), Vector2.Min(c, d)));
            var max = Vector2.Min(new(image.Width, image.Height), Vector2.Max(Vector2.Max(a, b), Vector2.Max(c, d)));
            return SD.Rectangle.FromLTRB((int)Math.Floor(min.X + .001), (int)Math.Floor(min.Y + .001),
                (int)Math.Ceiling(max.X - .001), (int)Math.Ceiling(max.Y - .001));
        }
    }

    private static Grid? Align(Raster image, Grid grid, bool dark)
    {
        int span = grid.N - 7;
        float t = (span - 3f) / span;
        var predicted = grid.Map(grid.N - 6.5f, grid.N - 6.5f);
        var dx = grid.U / span;
        var dy = grid.V / span;
        float radius = Math.Clamp(span * .12f, 4, 16);
        float best = 4;
        Vector2 center = default;
        // Check the center, the four white neighbours, then the rest of both rings.
        // Refine to 1/16 module by maximizing the clear margin around those samples.
        for (float y = -radius; y <= radius; y += .5f)
        for (float x = -radius; x <= radius; x += .5f)
        {
            var p = predicted + dx * x + dy * y;
            if (!Matches(image, p, dark) || !Matches(image, p + dx, !dark) || !Matches(image, p - dx, !dark) ||
                !Matches(image, p + dy, !dark) || !Matches(image, p - dy, !dark)) continue;
            float score = .005f * (x * x + y * y);
            for (int j = -2; j <= 2 && score < best; j++)
            for (int i = -2; i <= 2; i++)
                if (!Matches(image, p + dx * i + dy * j, Math.Max(Math.Abs(i), Math.Abs(j)) == 1 ? !dark : dark))
                    score++;
            if (score < best) { best = score; center = p; }
        }
        if (best >= 4) return null;
        float Offset(Vector2 dir)
        {
            int positive = 1, negative = 1;
            while (positive < 20 && Matches(image, center + dir * (positive / 16f), dark)) positive++;
            while (negative < 20 && Matches(image, center - dir * (negative / 16f), dark)) negative++;
            return (positive - negative) / 32f;
        }
        center += dx * Offset(dx) + dy * Offset(dy);
        var r = center - grid.Origin;
        float det = Det(grid.U, grid.V);
        float a = Det(r, grid.V) / det, b = Det(grid.U, r) / det;
        float scale = (1 - 2 * t) / (t * (1 - a - b));
        float g = a * scale - 1, h = b * scale - 1;
        return Math.Abs(g) < .5 && Math.Abs(h) < .5 ? grid with { G = g, H = h } : null;
    }

    private static bool Matches(Raster image, Vector2 point, bool dark) =>
        image.Inside((int)point.X, (int)point.Y) && image.Dark((int)point.X, (int)point.Y) == dark;

    private static QrDetection? Read(Raster image, Grid grid, bool dark)
    {
        int n = grid.N;
        // Reject bad triples before sampling a whole grid.
        int misses = 0;
        for (int i = 8; i < n - 8; i++)
        {
            bool color = (i & 1) == 0 ? dark : !dark;
            if (!Matches(image, grid.Map(i + .5f, 6.5f), color)) misses++;
            if (!Matches(image, grid.Map(6.5f, i + .5f), color)) misses++;
            if (misses > (n - 16) * .55f) return null;
        }
        Span<byte> matrix = stackalloc byte[n * n];
        for (int y = 0; y < n; y++)
        for (int x = 0; x < n; x++)
        {
            var p = grid.Map(x + .5f, y + .5f);
            if (!image.Inside((int)p.X, (int)p.Y)) return null;
            matrix[y * n + x] = (byte)(image.Dark((int)p.X, (int)p.Y) == dark ? 1 : 0);
        }
        string? text = DecodeMatrix(matrix, n);
        return string.IsNullOrEmpty(text) ? null : new QrDetection(text, grid.Bounds(image));
    }

    private static int Bch(int value, int polynomial, int shift)
    {
        int word = value << shift, remainder = word;
        for (int i = BitOperations.Log2((uint)value); i >= 0; i--)
            if ((remainder & (1 << (i + shift))) != 0) remainder ^= polynomial << i;
        return word | remainder;
    }

    private static int Closest(int first, int second, bool version)
    {
        int best = 4, result = -1;
        for (int value = version ? 7 : 0; value <= (version ? 40 : 31); value++)
        {
            int word = version ? Bch(value, 0x1f25, 12) : Bch(value, 0x537, 10) ^ 0x5412;
            int distance = Math.Min(BitOperations.PopCount((uint)(first ^ word)),
                                    BitOperations.PopCount((uint)(second ^ word)));
            if (distance < best) { best = distance; result = value; }
        }
        return result;
    }

    private static string? DecodeMatrix(Span<byte> bits, int n)
    {
        int version = (n - 17) / 4;
        if (version >= 7)
        {
            int v1 = 0, v2 = 0;
            for (int i = 0; i < 18; i++)
            {
                int x = n - 11 + i % 3, y = i / 3;
                v1 |= bits[y * n + x] << i;
                v2 |= bits[x * n + y] << i;
            }
            if (Closest(v1, v2, true) != version) return null;
        }
        int f1 = 0, f2 = 0;
        for (int i = 0; i < 15; i++)
        {
            int x = i <= 7 ? 8 : i == 8 ? 7 : 14 - i;
            int y = i < 6 ? i : i == 6 ? 7 : 8;
            f1 |= bits[y * n + x] << i;
            f2 |= bits[i < 8 ? 8 * n + n - 1 - i : (n - 15 + i) * n + 8] << i;
        }
        int format = Closest(f1, f2, false);
        if (format < 0) return null;

        // Value 2 marks reserved modules. Alignment spacing rounds up to
        // an even step, with version 32 the single exception.
        Reserve(bits, n, 0, 0, 9, 9);
        Reserve(bits, n, n - 8, 0, 8, 9);
        Reserve(bits, n, 0, n - 8, 9, 8);
        Reserve(bits, n, 6, 0, 1, n);
        Reserve(bits, n, 0, 6, n, 1);
        if (version >= 7)
        {
            Reserve(bits, n, n - 11, 0, 3, 6);
            Reserve(bits, n, 0, n - 11, 6, 3);
        }
        if (version > 1)
        {
            int count = version / 7 + 2;
            int step = version == 32 ? 26 : 2 * ((n - 13 + 2 * count - 3) / (2 * count - 2));
            for (int row = 0; row < count; row++)
            for (int col = 0; col < count; col++)
            {
                if ((row == 0 && (col == 0 || col == count - 1)) || (col == 0 && row == count - 1)) continue;
                int x = col == 0 ? 6 : n - 7 - (count - 1 - col) * step;
                int y = row == 0 ? 6 : n - 7 - (count - 1 - row) * step;
                Reserve(bits, n, x - 2, y - 2, 5, 5);
            }
        }

        Span<byte> words = stackalloc byte[n * n / 8];
        int length = 0, buffer = 0, pending = 0;
        bool up = true;
        for (int right = n - 1; right > 0; right -= 2)
        {
            if (right == 6) right--;
            for (int row = 0; row < n; row++)
            for (int x = right; x >= right - 1; x--)
            {
                int y = up ? n - 1 - row : row;
                int bit = bits[y * n + x];
                if (bit == 2) continue;
                bool flip = (format & 7) switch
                {
                    0 => (x + y) % 2 == 0,
                    1 => y % 2 == 0,
                    2 => x % 3 == 0,
                    3 => (x + y) % 3 == 0,
                    4 => (y / 2 + x / 3) % 2 == 0,
                    5 => x * y % 6 == 0,
                    6 => (x * y % 2 + x * y % 3) % 2 == 0,
                    _ => ((x + y) % 2 + x * y % 3) % 2 == 0
                };
                buffer = (buffer << 1) | (flip ? bit ^ 1 : bit);
                if (++pending == 8)
                {
                    words[length++] = (byte)buffer;
                    pending = 0;
                }
            }
            up = !up;
        }
        return Unpack(words[..length], version, (format >> 3) ^ 1);
    }

    private static void Reserve(Span<byte> bits, int n, int x, int y, int width, int height)
    {
        for (int i = 0; i < height; i++) bits.Slice((y + i) * n + x, width).Fill(2);
    }

    // ISO/IEC 18004 block parameters, one row per level (L, M, Q, H), versions 1..40.
    // Short and long block lengths follow from the total usable module count.
    private static ReadOnlySpan<byte> Parity => [
        7,10,15,20,26,18,20,24,30,18,20,24,26,30,22,24,28,30,28,28,28,28,30,30,26,28,30,30,30,30,30,30,30,30,30,30,30,30,30,30,
        10,16,26,18,24,16,18,22,22,26,30,22,22,24,24,28,28,26,26,26,26,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,28,
        13,22,18,26,18,24,18,22,20,24,28,26,24,20,30,24,28,28,26,30,28,30,30,30,30,28,30,30,30,30,30,30,30,30,30,30,30,30,30,30,
        17,28,22,16,22,28,26,26,24,28,24,28,22,24,24,30,28,28,26,28,30,24,30,30,30,30,30,30,30,30,30,30,30,30,30,30,30,30,30,30
    ];
    private static ReadOnlySpan<byte> Blocks => [
        1,1,1,1,1,2,2,2,2,4,4,4,4,4,6,6,6,6,7,8,8,9,9,10,12,12,12,13,14,15,16,17,18,19,19,20,21,22,24,25,
        1,1,1,2,2,4,4,4,5,5,5,8,9,9,10,10,11,13,14,16,17,17,18,20,21,23,25,26,28,29,31,33,35,37,38,40,43,45,47,49,
        1,1,2,2,4,4,6,6,8,8,8,10,12,16,12,17,16,18,21,20,23,23,25,27,29,34,34,35,38,40,43,45,48,51,53,56,59,62,65,68,
        1,1,2,4,4,4,5,6,8,8,11,11,16,16,18,16,19,21,25,25,25,34,30,32,35,37,40,42,45,48,51,54,57,60,63,66,70,74,77,81
    ];

    private static string? Unpack(ReadOnlySpan<byte> words, int version, int level)
    {
        int index = level * 40 + version - 1;
        int parity = Parity[index], blocks = Blocks[index];
        int length = words.Length - parity * blocks;
        int common = length / blocks, shortBlocks = blocks - length % blocks;
        Span<byte> block = stackalloc byte[common + 1 + parity];
        Span<byte> data = stackalloc byte[length];
        int cursor = 0;
        for (int i = 0; i < blocks; i++)
        {
            for (int j = 0; j < common; j++) block[j] = words[j * blocks + i];
            int size = common;
            if (i >= shortBlocks) block[size++] = words[common * blocks + i - shortBlocks];
            for (int j = 0; j < parity; j++) block[size + j] = words[length + j * blocks + i];
            if (!Correct(block[..(size + parity)], parity)) return null;
            block[..size].CopyTo(data[cursor..]);
            cursor += size;
        }
        return Segments(data, version);
    }

    private static class Field
    {
        public static readonly byte[] Exp = new byte[512], Log = new byte[256];

        static Field()
        {
            int x = 1;
            for (int i = 0; i < 255; i++)
            {
                Exp[i] = (byte)x;
                Log[x] = (byte)i;
                x <<= 1;
                if (x >= 256) x ^= 0x11d;
            }
            for (int i = 255; i < Exp.Length; i++) Exp[i] = Exp[i - 255];
        }
    }

    private static byte Mul(byte a, byte b) =>
        a == 0 || b == 0 ? (byte)0 : Field.Exp[Field.Log[a] + Field.Log[b]];

    private static byte Divide(byte a, byte b) =>
        a == 0 ? (byte)0 : Field.Exp[Field.Log[a] + 255 - Field.Log[b]];

    private static bool Clean(ReadOnlySpan<byte> block, Span<byte> syndromes)
    {
        int errors = 0;
        for (int i = 0; i < syndromes.Length; i++)
        {
            byte s = 0;
            foreach (byte value in block)
                s = (byte)((s == 0 ? 0 : Field.Exp[Field.Log[s] + i]) ^ value);
            syndromes[i] = s;
            errors |= s;
        }
        return errors == 0;
    }

    private static byte Evaluate(ReadOnlySpan<byte> poly, byte x)
    {
        byte value = 0;
        for (int i = poly.Length - 1; i >= 0; i--) value = (byte)(Mul(value, x) ^ poly[i]);
        return value;
    }

    private static bool Correct(Span<byte> block, int parity)
    {
        Span<byte> syndromes = stackalloc byte[parity];
        if (Clean(block, syndromes)) return true;

        // Berlekamp-Massey, coefficients in ascending order.
        Span<byte> locator = stackalloc byte[parity + 1];
        Span<byte> previous = stackalloc byte[parity + 1];
        Span<byte> saved = stackalloc byte[parity + 1];
        locator.Clear();
        previous.Clear();
        locator[0] = previous[0] = 1;
        int degree = 0, shift = 1;
        byte scale = 1;
        for (int i = 0; i < parity; i++, shift++)
        {
            byte delta = syndromes[i];
            for (int j = 1; j <= degree; j++) delta ^= Mul(locator[j], syndromes[i - j]);
            if (delta == 0) continue;
            locator.CopyTo(saved);
            byte factor = Divide(delta, scale);
            for (int j = shift; j <= parity; j++) locator[j] ^= Mul(factor, previous[j - shift]);
            if (2 * degree <= i)
            {
                degree = i + 1 - degree;
                if (degree * 2 > parity) return false;
                saved.CopyTo(previous);
                scale = delta;
                shift = 0;
            }
        }

        // Omega = S * locator modulo z^parity. In characteristic two only
        // odd coefficients survive the formal derivative.
        Span<byte> omega = stackalloc byte[degree];
        omega.Clear();
        for (int i = 0; i < degree; i++)
        for (int j = 0; j <= i; j++) omega[i] ^= Mul(syndromes[i - j], locator[j]);

        int roots = 0;
        for (int pos = 0; pos < block.Length; pos++)
        {
            byte x = Field.Exp[255 - pos];
            if (Evaluate(locator[..(degree + 1)], x) != 0) continue; // Chien search
            byte derivative = 0;
            for (int j = degree; j > 0; j--)
                derivative = (byte)(Mul(derivative, x) ^ ((j & 1) == 1 ? locator[j] : 0));
            if (derivative == 0) return false;
            block[^(pos + 1)] ^= Divide(Evaluate(omega, x), Mul(x, derivative)); // Forney, first root 0
            roots++;
        }
        return roots == degree && Clean(block, syndromes);
    }

    private ref struct Reader(ReadOnlySpan<byte> data)
    {
        private readonly ReadOnlySpan<byte> bytes = data;
        private int offset;
        public int Remaining => bytes.Length * 8 - offset;
        public int Take(int count)
        {
            if (count > Remaining) return -1;
            int value = 0;
            for (int i = 0; i < count; i++, offset++)
                value = (value << 1) | ((bytes[offset / 8] >> (7 - offset % 8)) & 1);
            return value;
        }
    }

    private static readonly Encoding Utf8 = new UTF8Encoding(false, true);

    private static Encoding? Charset(int eci)
    {
        int codePage = eci switch
        {
            0 or 2 => 437,
            1 or 3 => 28591,
            >= 4 and <= 13 => 28588 + eci,
            15 => 28603, 16 => 28604, 17 => 28605, 18 => 28606,
            20 => 932, 21 => 1250, 22 => 1251, 23 => 1252, 24 => 1256,
            25 => 1201, 26 => 65001, 27 or 170 => 20127, 28 => 950, 29 => 54936, 30 => 51949,
            _ => -1
        };
        if (codePage < 0) return null;
        if (codePage == 65001) return Utf8;
        if (codePage == 28591) return Encoding.Latin1;
        if (codePage == 1201) return Encoding.BigEndianUnicode;
        if (codePage == 20127) return Encoding.ASCII;
        return CodePagesEncodingProvider.Instance.GetEncoding(codePage);
    }

    internal static string? Segments(ReadOnlySpan<byte> data, int version)
    {
        const string Alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";
        var reader = new Reader(data);
        var text = new StringBuilder();
        int tier = version < 10 ? 0 : version < 27 ? 1 : 2;
        Encoding? encoding = null;
        bool fnc = false;
        Span<byte> buffer = stackalloc byte[data.Length * 2];
        while (reader.Remaining >= 4)
        {
            int mode = reader.Take(4);
            if (mode == 0) break;
            if (mode is 5 or 9)
            {
                if (mode == 9 && reader.Take(8) < 0) return null;
                fnc = true;
                continue;
            }
            if (mode == 7)
            {
                int header = reader.Take(8);
                if (header is < 0 or >= 224) return null;
                int extra = header < 128 ? 0 : header < 192 ? 8 : 16;
                int tail = reader.Take(extra);
                if (tail < 0) return null;
                int assignment = ((header & (extra == 0 ? 127 : extra == 8 ? 63 : 31)) << extra) | tail;
                encoding = Charset(assignment);
                if (encoding == null) return null;
                continue;
            }
            int width = mode switch
            {
                1 => 10 + 2 * tier,
                2 => 9 + 2 * tier,
                4 => tier == 0 ? 8 : 16,
                8 => 8 + 2 * tier,
                _ => 0
            };
            if (width == 0) return null;
            int count = reader.Take(width);
            if (count <= 0) return null;
            if (mode == 1)
            {
                while (count > 0)
                {
                    int digits = Math.Min(3, count);
                    int value = reader.Take(digits == 3 ? 10 : digits == 2 ? 7 : 4);
                    if (value < 0 || value >= (digits == 3 ? 1000 : digits == 2 ? 100 : 10)) return null;
                    if (digits == 3) text.Append((char)('0' + value / 100));
                    if (digits >= 2) text.Append((char)('0' + value / 10 % 10));
                    text.Append((char)('0' + value % 10));
                    count -= digits;
                }
            }
            else if (mode == 2)
            {
                int start = text.Length;
                while (count > 0)
                {
                    int pair = reader.Take(count == 1 ? 6 : 11);
                    if (pair < 0 || pair >= (count == 1 ? 45 : 45 * 45)) return null;
                    if (count > 1) text.Append(Alphabet[pair / 45]);
                    text.Append(Alphabet[pair % 45]);
                    count -= 2;
                }
                if (fnc)
                {
                    int end = start;
                    for (int j = start; j < text.Length; j++)
                    {
                        char ch = text[j];
                        if (ch == '%')
                        {
                            if (j + 1 < text.Length && text[j + 1] == '%') j++;
                            else ch = '\u001d';
                        }
                        text[end++] = ch;
                    }
                    text.Length = end;
                }
            }
            else if (mode == 8)
            {
                if (count * 13 > reader.Remaining || Charset(20) is not { } sjis) return null;
                for (int i = 0; i < count; i++)
                {
                    int value = reader.Take(13);
                    int code = (value / 192 << 8) | (value % 192);
                    code += code < 0x1f00 ? 0x8140 : 0xc140;
                    buffer[2 * i] = (byte)(code >> 8);
                    buffer[2 * i + 1] = (byte)code;
                }
                text.Append(sjis.GetString(buffer[..(2 * count)]));
            }
            else
            {
                if (count * 8 > reader.Remaining) return null;
                for (int i = 0; i < count; i++) buffer[i] = (byte)reader.Take(8);
                try { text.Append((encoding ?? Utf8).GetString(buffer[..count])); }
                catch (DecoderFallbackException)
                {
                    if (encoding != null) return null;
                    text.Append(Encoding.Latin1.GetString(buffer[..count]));
                }
            }
        }
        return text.ToString();
    }
}
