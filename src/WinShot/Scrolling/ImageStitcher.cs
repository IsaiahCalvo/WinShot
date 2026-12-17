using System.Drawing.Imaging;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>
/// Pure pixel math for scrolling capture: detects how far the content of a
/// fixed screen region scrolled between two frames, and grows the stitched
/// image with newly revealed rows. No UI dependencies; unit-testable.
/// </summary>
public static class ImageStitcher
{
    internal const ulong FnvOffsetBasis = 14695981039346656037UL;
    internal const ulong FnvPrime = 1099511628211UL;

    /// <summary>Minimum absolute number of matching rows required to accept an offset.</summary>
    private const int MinMatchedRows = 24;

    /// <summary>
    /// Returns how many pixels the content moved UP between <paramref name="previous"/> and
    /// <paramref name="current"/> (0 = no movement detected). Rows are compared via 64-bit
    /// hashes. The longest contiguous match must have at least 24 rows and include
    /// a row unique to the current window. Side margins exclude scrollbars.
    /// </summary>
    public static int FindScrollOffset(SD.Bitmap previous, SD.Bitmap current)
        => FindScrollOffset(previous, current, 0, 0);

    /// <summary>
    /// Band-aware overload of <see cref="FindScrollOffset(SD.Bitmap, SD.Bitmap)"/>. The top
    /// <paramref name="topBand"/> rows and bottom <paramref name="bottomBand"/> rows are
    /// EXCLUDED from the comparison window so a sticky header/footer (which never moves
    /// between frames) cannot inflate the match count for a wrong offset. Pass 0/0 for the
    /// classic behavior.
    /// </summary>
    public static int FindScrollOffset(SD.Bitmap previous, SD.Bitmap current, int topBand, int bottomBand)
    {
        if (previous.Width != current.Width || previous.Height != current.Height)
            return 0;

        if (previous.Height < 2 || previous.Width < 1)
            return 0;

        return FindScrollOffsetFromHashes(ComputeRowHashes(previous), ComputeRowHashes(current), topBand, bottomBand);
    }

    /// <summary>
    /// Core of <see cref="FindScrollOffset(SD.Bitmap, SD.Bitmap, int, int)"/> operating on
    /// precomputed row hashes, so callers that cache a <see cref="FrameSignature"/> per frame
    /// never hash the same bitmap twice.
    /// </summary>
    public static int FindScrollOffsetFromHashes(ulong[] prevHashes, ulong[] currHashes, int topBand, int bottomBand)
    {
        if (prevHashes.Length != currHashes.Length)
            return 0;

        int height = currHashes.Length;
        if (height < 2)
            return 0;

        // The scrollable content lives between the sticky bands. Clamp defensively.
        int top = Math.Clamp(topBand, 0, height);
        int bottom = Math.Clamp(bottomBand, 0, height - top);
        int contentStart = top;
        int contentEnd = height - bottom; // exclusive
        int count = contentEnd - contentStart;
        if (count <= MinMatchedRows ||
            prevHashes.AsSpan(contentStart, count).SequenceEqual(currHashes.AsSpan(contentStart, count)))
            return 0;

        // Every eligible run contains a hash unique in the current window.
        // Index those anchors, then visit only offsets that actually match one.
        var anchors = new Dictionary<ulong, int>(count);
        for (int y = contentStart; y < contentEnd; y++)
            if (!anchors.TryAdd(currHashes[y], y))
                anchors[currHashes[y]] = -1;

        int bestRun = MinMatchedRows - 1, bestOffset = 0;
        var visitedUntil = new int[count];
        for (int py = contentStart + 1; py < contentEnd; py++)
        {
            if (!anchors.TryGetValue(prevHashes[py], out int y) || y < 0 || y >= py)
                continue;
            int offset = py - y;
            if (py < visitedUntil[offset] || count - offset < bestRun)
                continue;

            int left = y, right = y + 1;
            while (left > contentStart && prevHashes[left - 1 + offset] == currHashes[left - 1])
                left--;
            while (right < contentEnd - offset && prevHashes[right + offset] == currHashes[right])
                right++;
            visitedUntil[offset] = right + offset;
            int run = right - left;
            // Original search visited offsets in ascending order.
            if (run > bestRun || (run == bestRun && offset < bestOffset))
            {
                bestRun = run;
                bestOffset = offset;
            }
        }
        return bestOffset;
    }

    /// <summary>
    /// True when two same-size frames are byte-identical across the hashed (middle-90%) region
    /// of every row — used to decide a captured frame has STABILIZED (no animation / lazy-load
    /// still settling) before measuring a scroll offset. Differently-sized frames are never
    /// considered identical.
    /// </summary>
    public static unsafe bool FramesIdentical(SD.Bitmap a, SD.Bitmap b)
    {
        if (ReferenceEquals(a, b)) return true;
        int width = a.Width, height = a.Height;
        if (width != b.Width || height != b.Height) return false;
        int margin = FrameSignature.SideMargin(width);
        int bytes = (width - 2 * margin) * 4;
        var bounds = new SD.Rectangle(0, 0, width, height);
        var first = a.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var second = b.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                // SequenceEqual vectorizes contiguous bytes and stops at the first change.
                for (int y = 0; y < height; y++)
                {
                    byte* p = (byte*)first.Scan0 + (nint)y * first.Stride + margin * 4;
                    byte* q = (byte*)second.Scan0 + (nint)y * second.Stride + margin * 4;
                    if (!new ReadOnlySpan<byte>(p, bytes).SequenceEqual(new ReadOnlySpan<byte>(q, bytes)))
                        return false;
                }
                return true;
            }
            finally { b.UnlockBits(second); }
        }
        finally { a.UnlockBits(first); }
    }

    /// <summary>
    /// Height (in rows) of the constant BOTTOM band shared by two frames: rows that are
    /// byte-identical from the bottom up to the first divergence (a sticky footer or any
    /// pinned bottom chrome). Returns 0 when the bottom-most row already differs.
    /// </summary>
    public static int DetectConstantBottomBandFromHashes(ulong[] prev, ulong[] curr)
    {
        if (prev.Length != curr.Length)
            return 0;

        int height = prev.Length;
        int band = 0;
        while (band < height && prev[height - 1 - band] == curr[height - 1 - band])
            band++;
        return band >= height ? 0 : band;
    }

    /// <summary>
    /// Horizontal counterpart of <see cref="FindScrollOffset"/>: returns how many pixels
    /// the content moved LEFT between <paramref name="previous"/> and <paramref name="current"/>
    /// (0 = no movement detected). Uses the same longest-distinctive-run selection as the
    /// vertical matcher (the old scattered-total-matches rule let gridline-periodic content —
    /// spreadsheets, tables — lock onto a wrong offset). The top and bottom margins of each
    /// column (same clamp formula as rows, min 50px) are excluded from the hash, where
    /// horizontal scrollbars live.
    /// </summary>
    public static int FindScrollOffsetHorizontal(SD.Bitmap previous, SD.Bitmap current)
        => FindScrollOffsetHorizontal(previous, current, 0, 0);

    /// <summary>Horizontal matcher that excludes fixed left/right viewport bands.</summary>
    public static int FindScrollOffsetHorizontal(SD.Bitmap previous, SD.Bitmap current, int leftBand, int rightBand)
    {
        if (previous.Width != current.Width || previous.Height != current.Height)
            return 0;

        if (previous.Width < 2 || previous.Height < 1)
            return 0;

        ulong[] prevHashes = ComputeColumnHashes(previous);
        ulong[] currHashes = ComputeColumnHashes(current);
        // Same run-based selection as vertical; columns play the role of rows.
        return FindScrollOffsetFromHashes(prevHashes, currHashes, leftBand, rightBand);
    }

    /// <summary>
    /// Returns a NEW bitmap consisting of <paramref name="stitched"/> with the bottom
    /// <paramref name="newRows"/> rows of <paramref name="current"/> appended below it.
    /// Neither input is disposed — that is the caller's responsibility.
    /// </summary>
    public static SD.Bitmap AppendBelow(SD.Bitmap stitched, SD.Bitmap current, int newRows)
    {
        if (stitched.Width != current.Width)
            throw new ArgumentException("Bitmaps must have the same width.", nameof(current));

        newRows = Math.Clamp(newRows, 0, current.Height);
        var result = new SD.Bitmap(stitched.Width, stitched.Height + newRows, PixelFormat.Format32bppArgb);
        CopyRows(stitched, 0, stitched.Height, result, 0);
        CopyRows(current, current.Height - newRows, newRows, result, stitched.Height);
        return result;
    }

    /// <summary>
    /// Returns a NEW bitmap consisting of <paramref name="stitched"/> with the rightmost
    /// <paramref name="newCols"/> columns of <paramref name="current"/> appended to its right.
    /// Neither input is disposed — that is the caller's responsibility.
    /// </summary>
    public static SD.Bitmap AppendRight(SD.Bitmap stitched, SD.Bitmap current, int newCols)
    {
        if (stitched.Height != current.Height)
            throw new ArgumentException("Bitmaps must have the same height.", nameof(current));

        newCols = Math.Clamp(newCols, 0, current.Width);
        var result = new SD.Bitmap(stitched.Width + newCols, stitched.Height, PixelFormat.Format32bppArgb);
        CopyColumns(stitched, 0, stitched.Width, result, 0);
        CopyColumns(current, current.Width - newCols, newCols, result, stitched.Width);
        return result;
    }

    // FNV is serial within each line. Independent lines can run concurrently
    // without changing a single byte of the input order or the resulting hash.
    private static int Workers(int width, int height) =>
        Math.Min(Math.Clamp(Environment.ProcessorCount, 1, 8),
            (int)Math.Clamp((long)width * height / 65536, 1, 8));

    internal static unsafe ulong[] ComputeRowHashes(SD.Bitmap bmp)
    {
        int width = bmp.Width, height = bmp.Height;
        int margin = FrameSignature.SideMargin(width);
        int bytes = (width - 2 * margin) * 4;
        var data = bmp.LockBits(new SD.Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var hashes = new ulong[height];
            int workers = Math.Min(height, Workers(width, height));
            void Rows(int worker)
            {
                int begin = height * worker / workers, end = height * (worker + 1) / workers;
                int y = begin;
                // Interleave four independent byte streams so each multiply
                // can execute while the previous stream's hash is pending.
                for (; y + 3 < end; y += 4)
                {
                    byte* a = (byte*)data.Scan0 + (nint)y * data.Stride + margin * 4;
                    byte* b = a + data.Stride;
                    byte* c = b + data.Stride;
                    byte* d = c + data.Stride;
                    ulong h0 = FnvOffsetBasis, h1 = FnvOffsetBasis, h2 = FnvOffsetBasis, h3 = FnvOffsetBasis;
                    for (int i = 0; i < bytes; i++)
                    {
                        h0 = (h0 ^ a[i]) * FnvPrime;
                        h1 = (h1 ^ b[i]) * FnvPrime;
                        h2 = (h2 ^ c[i]) * FnvPrime;
                        h3 = (h3 ^ d[i]) * FnvPrime;
                    }
                    hashes[y] = h0;
                    hashes[y + 1] = h1;
                    hashes[y + 2] = h2;
                    hashes[y + 3] = h3;
                }
                for (; y < end; y++)
                {
                    byte* row = (byte*)data.Scan0 + (nint)y * data.Stride + margin * 4;
                    ulong hash = FnvOffsetBasis;
                    for (int i = 0; i < bytes; i++)
                        hash = (hash ^ row[i]) * FnvPrime;
                    hashes[y] = hash;
                }
            }
            if (workers == 1) Rows(0);
            else Parallel.For(0, workers, Rows);
            return hashes;
        }
        finally { bmp.UnlockBits(data); }
    }

    internal static unsafe ulong[] ComputeColumnHashes(SD.Bitmap bmp)
    {
        int width = bmp.Width, height = bmp.Height;
        int margin = FrameSignature.SideMargin(height);
        var data = bmp.LockBits(new SD.Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var hashes = new ulong[width];
            Array.Fill(hashes, FnvOffsetBasis);
            int workers = Math.Min(width, Workers(width, height));
            void Columns(int worker)
            {
                int begin = width * worker / workers, end = width * (worker + 1) / workers;
                for (int y = margin; y < height - margin; y++)
                {
                    byte* row = (byte*)data.Scan0 + (nint)y * data.Stride;
                    for (int x = begin; x < end; x++)
                    {
                        int i = x * 4;
                        ulong hash = (hashes[x] ^ row[i]) * FnvPrime;
                        hash = (hash ^ row[i + 1]) * FnvPrime;
                        hash = (hash ^ row[i + 2]) * FnvPrime;
                        hashes[x] = (hash ^ row[i + 3]) * FnvPrime;
                    }
                }
            }
            if (workers == 1) Columns(0);
            else Parallel.For(0, workers, Columns);
            return hashes;
        }
        finally { bmp.UnlockBits(data); }
    }

    /// <summary>Row blit exposed for the capture service's amortized stitch buffer.</summary>
    internal static void CopyRowsInto(SD.Bitmap source, int sourceY, int rowCount, SD.Bitmap dest, int destY)
        => CopyRows(source, sourceY, rowCount, dest, destY);

    /// <summary>Column blit exposed for the capture service's amortized horizontal buffer.</summary>
    internal static void CopyColumnsInto(SD.Bitmap source, int sourceX, int columnCount, SD.Bitmap dest, int destX)
        => CopyColumns(source, sourceX, columnCount, dest, destX);

    private static void CopyRows(SD.Bitmap source, int sourceY, int rowCount, SD.Bitmap dest, int destY)
    {
        if (rowCount > 0)
            CopyRegion(source, new SD.Rectangle(0, sourceY, source.Width, rowCount), dest, new SD.Point(0, destY));
    }

    private static void CopyColumns(SD.Bitmap source, int sourceX, int colCount, SD.Bitmap dest, int destX)
    {
        if (colCount > 0)
            CopyRegion(source, new SD.Rectangle(sourceX, 0, colCount, source.Height), dest, new SD.Point(destX, 0));
    }

    private static unsafe void CopyRegion(SD.Bitmap source, SD.Rectangle area, SD.Bitmap dest, SD.Point target)
    {
        var src = source.LockBits(area, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var dst = dest.LockBits(new SD.Rectangle(target, area.Size),
                ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
            try
            {
                long bytes = area.Width * 4L;
                int rows = area.Height;
                if (src.Stride == bytes && dst.Stride == bytes)
                {
                    bytes *= rows;
                    rows = 1;
                }
                for (int y = 0; y < rows; y++)
                    Buffer.MemoryCopy((byte*)src.Scan0 + (nint)y * src.Stride,
                        (byte*)dst.Scan0 + (nint)y * dst.Stride, bytes, bytes);
            }
            finally { dest.UnlockBits(dst); }
        }
        finally { source.UnlockBits(src); }
    }
}
