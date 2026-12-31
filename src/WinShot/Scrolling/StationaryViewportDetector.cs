using System.Buffers;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>Stationary regions that are not necessarily full-width header/footer bands.</summary>
internal readonly record struct StationaryViewportRegions(
    int LeftSide,
    int RightSide,
    int BottomOverlay,
    int LeftMatchInset,
    int RightMatchInset);

/// <summary>
/// Separates viewport-fixed pixels from vertically moving document pixels. A region is only
/// confirmed when it matches at the same viewport coordinate and clearly does not match at
/// the measured scroll displacement. That distinction rejects ordinary page content.
/// </summary>
internal static class StationaryViewportDetector
{
    private const int Step = 4;
    private const int SideBlockWidth = 8;
    private const int TileWidth = 8;
    private const int TileHeight = 8;
    // A tile can include part of the body and the overlay adds one
    // sampling step of padding. Prefer a precise edge within that span.
    internal static int FooterExtent(int edge, int overlay) =>
        edge > 0 && overlay <= edge + TileHeight + Step ? edge : Math.Max(edge, overlay);

    private const int Tolerance = 12;
    private const double StableRatio = 0.86;
    private const double ShiftAdvantage = 0.04;

    public static unsafe StationaryViewportRegions Detect(SD.Bitmap previous, SD.Bitmap current, int scrollOffset = 0)
    {
        if (previous.Width != current.Width || previous.Height != current.Height ||
            previous.Width < 64 || previous.Height < 64)
            return default;

        int width = current.Width, height = current.Height;
        int sideCount = (width + SideBlockWidth - 1) / SideBlockWidth;
        int tileColumns = (width + TileWidth - 1) / TileWidth;
        int tileRows = (height + TileHeight - 1) / TileHeight;
        var side = new Evidence[sideCount];
        var priorLuma = new int[(width + Step - 1) / Step];
        Array.Fill(priorLuma, -1);

        var prevData = previous.LockBits(new SD.Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(previous));
        BitmapData? currData = null;
        Evidence[]? rented = null;
        try
        {
            currData = current.LockBits(new SD.Rectangle(0, 0, width, height),
                ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(current));
            rented = ArrayPool<Evidence>.Shared.Rent(tileColumns * tileRows);
            var tiles = rented.AsSpan(0, tileColumns * tileRows);
            tiles.Clear();
            int firstOverlayRow = (int)(tileRows * 0.60) * TileHeight;
            for (int y = 0; y < height; y += Step)
            {
                byte* p = (byte*)prevData.Scan0 + (nint)y * prevData.Stride;
                byte* c = (byte*)currData.Scan0 + (nint)y * currData.Stride;
                bool forwardShift = scrollOffset > 0 && y + scrollOffset < height;
                bool backwardShift = !forwardShift && scrollOffset > 0 && y - scrollOffset >= 0;
                bool hasShift = forwardShift || backwardShift;
                byte* shifted = forwardShift ? p + (nint)scrollOffset * prevData.Stride
                    : backwardShift ? c - (nint)scrollOffset * currData.Stride : null;
                var tileRow = y < firstOverlayRow ? Span<Evidence>.Empty :
                    tiles.Slice(y / TileHeight * tileColumns, tileColumns);

                int previousHorizontalLuma = -1;
                for (int x = 0; x < width; x += Step)
                {
                    int i = x * 4;
                    bool same = Similar(p + i, c + i);
                    bool shiftSame = forwardShift
                        ? Similar(shifted + i, c + i)
                        : backwardShift && Similar(p + i, shifted + i);
                    int luma = (c[i + 2] * 77 + c[i + 1] * 151 + c[i] * 28) >> 8;
                    int sampleX = x / Step;
                    bool structured = (previousHorizontalLuma >= 0 && Math.Abs(luma - previousHorizontalLuma) >= 14) ||
                        (priorLuma[sampleX] >= 0 && Math.Abs(luma - priorLuma[sampleX]) >= 14);
                    previousHorizontalLuma = luma;
                    priorLuma[sampleX] = luma;

                    int sideIndex = x / SideBlockWidth;
                    side[sideIndex].Add(same, shiftSame, hasShift, structured);
                    if (!tileRow.IsEmpty) tileRow[x / TileWidth].Add(same, shiftSame, hasShift, structured);
                }
            }

            bool confirmed = scrollOffset > 0;
            SideRegion left = FindSide(side, width, fromLeft: true, confirmed);
            SideRegion right = FindSide(side, width, fromLeft: false, confirmed);
            int bottom = FindBottomOverlay(tiles, tileColumns, tileRows, width, height,
                left.Exact, right.Exact, confirmed);
            return new StationaryViewportRegions(left.Exact, right.Exact, bottom,
                left.MatchInset, right.MatchInset);
        }
        finally
        {
            if (rented is not null) ArrayPool<Evidence>.Shared.Return(rented);
            previous.UnlockBits(prevData);
            if (currData is not null) current.UnlockBits(currData);
        }
    }

    private static SideRegion FindSide(Evidence[] evidence, int width, bool fromLeft, bool confirmed)
    {
        int outerBlocks = Math.Max(1, (int)Math.Ceiling(evidence.Length * 0.42));
        int first = fromLeft ? 0 : evidence.Length - outerBlocks;
        int last = fromLeft ? outerBlocks : evidence.Length;
        var matches = new List<int>();
        for (int i = first; i < last; i++)
        {
            if (IsFixed(evidence[i], confirmed, strongStructure: false))
                matches.Add(i);
        }

        // A real fixed sidebar has evidence spread across several columns. A lone fixed
        // button near an edge must not crop a large part of the document.
        if (matches.Count < 4 || (matches[^1] - matches[0] + 1) * SideBlockWidth < 24)
            return default;

        // Confirmed structured pixels prove that this edge owns a stationary component.
        // Expand through same-position-stable background blocks to find its real boundary.
        // The RENDER width must stop at the last STRUCTURED stationary block: a blank gutter
        // or the document's empty margin is same-in-place too, and extending the painted
        // sidebar through it blanks real content (observed live: the compositor cropped the
        // chat text's right edge). Matching may crop the stable background freely — excluding
        // blank columns from row hashing loses nothing.
        int lastStable = fromLeft ? -1 : evidence.Length;
        int lastStructured = fromLeft ? -1 : evidence.Length;
        int unstableRun = 0;
        for (int distance = 0; distance < outerBlocks; distance++)
        {
            int i = fromLeft ? distance : evidence.Length - 1 - distance;
            bool stableAtViewport = evidence[i].Samples > 0 &&
                evidence[i].Same / (double)evidence[i].Samples >= StableRatio;
            if (stableAtViewport)
            {
                lastStable = i;
                if (IsFixed(evidence[i], confirmed, strongStructure: false))
                    lastStructured = i;
                unstableRun = 0;
            }
            else if (++unstableRun >= 2)
            {
                break;
            }
        }
        if (lastStable < 0 || lastStable >= evidence.Length ||
            lastStructured < 0 || lastStructured >= evidence.Length)
            return default;

        // Three blocks of padding past the structured boundary cover the panel border and
        // detection landing a block or two short when a scroll offset happens to align the
        // sidebar's repeating items; any stable blank columns beyond that repeat invisibly
        // (background over background).
        int exact = fromLeft
            ? Math.Min(lastStructured + 4, lastStable + 1) * SideBlockWidth
            : width - Math.Max(lastStructured - 3, lastStable) * SideBlockWidth;
        exact = Math.Min(exact, (int)(width * 0.45));
        int stableEdge = fromLeft
            ? (lastStable + 1) * SideBlockWidth
            : width - lastStable * SideBlockWidth;
        int matchInset = Math.Min((int)(width * 0.45),
            Math.Max(exact, stableEdge) + SideBlockWidth * 2);
        return new SideRegion(exact, matchInset);
    }

    private static int FindBottomOverlay(ReadOnlySpan<Evidence> evidence, int columns, int rows,
        int width, int height, int leftSide, int rightSide, bool confirmed)
    {
        int startRow = (int)(rows * 0.60);
        int bottomReach = Math.Max(2, (72 + TileHeight - 1) / TileHeight);
        var fixedTile = new bool[evidence.Length];
        for (int ty = startRow; ty < rows; ty++)
        {
            for (int tx = 0; tx < columns; tx++)
            {
                int x = tx * TileWidth;
                if (x < leftSide || x >= width - rightSide)
                    continue;
                fixedTile[ty * columns + tx] = IsFixed(evidence[ty * columns + tx], confirmed,
                    strongStructure: true);
            }
        }

        int top = height;
        var seen = new bool[fixedTile.Length];
        for (int ty = startRow; ty < rows; ty++)
        {
            for (int tx = 0; tx < columns; tx++)
            {
                int root = ty * columns + tx;
                if (!fixedTile[root] || seen[root])
                    continue;

                int count = 0, componentTop = ty, componentBottom = ty;
                var queue = new Queue<(int X, int Y)>();
                queue.Enqueue((tx, ty));
                seen[root] = true;
                while (queue.Count > 0)
                {
                    var (x, y) = queue.Dequeue();
                    count++;
                    componentTop = Math.Min(componentTop, y);
                    componentBottom = Math.Max(componentBottom, y);
                    for (int dy = -1; dy <= 1; dy++)
                    for (int dx = -1; dx <= 1; dx++)
                    {
                        int nx = x + dx, ny = y + dy;
                        if (nx < 0 || nx >= columns || ny < startRow || ny >= rows)
                            continue;
                        int ni = ny * columns + nx;
                        if (!seen[ni] && fixedTile[ni])
                        {
                            seen[ni] = true;
                            queue.Enqueue((nx, ny));
                        }
                    }
                }

                if (count >= 2 && rows - 1 - componentBottom <= bottomReach)
                    top = Math.Min(top, componentTop * TileHeight);
            }
        }

        if (top == height)
            return 0;
        return Math.Min(height / 3, height - Math.Max(0, top - Step));
    }

    private static bool IsFixed(Evidence value, bool confirmed, bool strongStructure)
    {
        if (value.Samples == 0)
            return false;
        double same = value.Same / (double)value.Samples;
        double shifted = value.ShiftedSamples == 0 ? -1 : value.Shifted / (double)value.ShiftedSamples;
        int requiredStructure = strongStructure
            ? 1
            : Math.Max(1, value.Samples / 80);
        double requiredStableRatio = strongStructure ? 0.50 : StableRatio;
        double requiredShiftAdvantage = strongStructure ? 0.25 : ShiftAdvantage;
        if (value.Structured < requiredStructure || same < requiredStableRatio)
            return false;
        return !confirmed || shifted >= 0 && same - shifted >= requiredShiftAdvantage;
    }

    private static unsafe bool Similar(byte* a, byte* b) =>
        *(uint*)a == *(uint*)b ||
        (Math.Abs(a[0] - b[0]) <= Tolerance &&
         Math.Abs(a[1] - b[1]) <= Tolerance &&
         Math.Abs(a[2] - b[2]) <= Tolerance);

    private struct Evidence
    {
        public int Same;
        public int Shifted;
        public int ShiftedSamples;
        public int Samples;
        public int Structured;

        public void Add(bool same, bool shifted, bool hasShift, bool structured)
        {
            Samples++;
            if (same) Same++;
            if (hasShift)
            {
                ShiftedSamples++;
                if (shifted) Shifted++;
            }
            if (structured) Structured++;
        }
    }

    private readonly record struct SideRegion(int Exact, int MatchInset);
}

/// <summary>Removes repeated copies of a fixed sidebar below its first viewport instance.</summary>
internal static class StationaryViewportCompositor
{
    /// <summary>
    /// Row-level rail cleanup: within the band's columns, a stitched row BELOW the first
    /// viewport is erased only when its band pixels are a REPEAT — the same band-row hash
    /// occurs at three or more stitch rows. Stamps of a static rail repeat by construction
    /// (every append re-copies the same viewport rows); real content rows are unique, so a
    /// chat line crossing an over-wide band survives. Blank rows repeat massively and get
    /// filled with the band's dominant color — background over background. Returns the
    /// number of rows erased.
    /// </summary>
    public static int EraseRepeatedBandRows(SD.Bitmap stitched, int bandX, int bandWidth, int firstViewportHeight)
    {
        int height = stitched.Height;
        var hashes = new ulong[height];
        var data = stitched.LockBits(new SD.Rectangle(bandX, 0, bandWidth, height),
            System.Drawing.Imaging.ImageLockMode.ReadOnly,
            System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            var row = new byte[bandWidth * 4];
            for (int y = 0; y < height; y++)
            {
                Marshal.Copy(data.Scan0 + y * data.Stride, row, 0, row.Length);
                ulong h = 14695981039346656037UL;
                for (int i = 0; i < row.Length; i += 4)
                {
                    h = (h ^ row[i]) * 1099511628211UL;
                    h = (h ^ row[i + 1]) * 1099511628211UL;
                    h = (h ^ row[i + 2]) * 1099511628211UL;
                }
                hashes[y] = h;
            }
        }
        finally
        {
            stitched.UnlockBits(data);
        }

        var counts = new Dictionary<ulong, int>(height);
        foreach (ulong h in hashes)
            counts[h] = counts.GetValueOrDefault(h) + 1;

        using var band = stitched.Clone(
            new SD.Rectangle(bandX, 0, bandWidth, Math.Min(firstViewportHeight, height)),
            System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        SD.Color fill = DominantColor(band);
        int erased = 0;
        using var graphics = SD.Graphics.FromImage(stitched);
        graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
        using var brush = new SD.SolidBrush(fill);
        int runStart = -1;
        for (int y = firstViewportHeight; y <= height; y++)
        {
            bool erase = y < height && counts[hashes[y]] >= 3;
            if (erase && runStart < 0)
                runStart = y;
            if (!erase && runStart >= 0)
            {
                graphics.FillRectangle(brush, bandX, runStart, bandWidth, y - runStart);
                erased += y - runStart;
                runStart = -1;
            }
        }
        return erased;
    }

    public static void RemoveRepeatedSidebars(SD.Bitmap stitched, SD.Bitmap? leftSidebar,
        SD.Bitmap? rightSidebar, int firstViewportHeight)
    {
        if (leftSidebar is null && rightSidebar is null)
            return;
        using var graphics = SD.Graphics.FromImage(stitched);
        graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
        int fillStart = Math.Min(firstViewportHeight, stitched.Height);
        if (leftSidebar is not null)
        {
            using var brush = new SD.SolidBrush(DominantColor(leftSidebar));
            graphics.FillRectangle(brush, 0, fillStart, leftSidebar.Width,
                stitched.Height - fillStart);
            DrawSidebarOnce(graphics, leftSidebar, 0, stitched.Height);
        }
        if (rightSidebar is not null)
        {
            int x = Math.Max(0, stitched.Width - rightSidebar.Width);
            using var brush = new SD.SolidBrush(DominantColor(rightSidebar));
            graphics.FillRectangle(brush, x, fillStart, rightSidebar.Width,
                stitched.Height - fillStart);
            DrawSidebarOnce(graphics, rightSidebar, x, stitched.Height);
        }
    }

    private static void DrawSidebarOnce(SD.Graphics graphics, SD.Bitmap sidebar, int x, int canvasHeight)
    {
        int height = Math.Min(sidebar.Height, canvasHeight);
        graphics.DrawImage(sidebar,
            new SD.Rectangle(x, 0, sidebar.Width, height),
            new SD.Rectangle(0, 0, sidebar.Width, height),
            SD.GraphicsUnit.Pixel);
    }

    internal static unsafe SD.Color DominantColor(SD.Bitmap bitmap, bool sourcePixel = false)
    {
        int width = bitmap.Width, height = bitmap.Height;
        // Preserve first-seen order for ties, just like Dictionary.MaxBy.
        const int bins = 1 << 15;
        int[] scratch = ArrayPool<int>.Shared.Rent(bins * 2);
        int winner = 0;
        uint sample = 0;
        try
        {
            Array.Clear(scratch, 0, bins);
            int end = bins;
            var format = bitmap.PixelFormat == PixelFormat.Format32bppRgb
                ? PixelFormat.Format32bppRgb : PixelFormat.Format32bppArgb;
            var data = bitmap.LockBits(new SD.Rectangle(0, 0, width, height),
                ImageLockMode.ReadOnly, format);
            try
            {
                for (int y = 0; y < height; y += 4)
                {
                    uint* row = (uint*)((byte*)data.Scan0 + (nint)y * data.Stride);
                    for (int x = 0; x < width; x += 4)
                    {
                        uint p = row[x];
                        int key = (int)(((p >> 9) & 0x7c00) | ((p >> 6) & 0x3e0) | ((p >> 3) & 31));
                        if (scratch[key]++ == 0) scratch[end++] = key;
                        if (sourcePixel && (key == winner || scratch[key] > scratch[winner]))
                        {
                            winner = key;
                            sample = p;
                        }
                    }
                }
            }
            finally { bitmap.UnlockBits(data); }

            if (sourcePixel) return SD.Color.FromArgb(unchecked((int)(sample | 0xff000000)));
            winner = scratch[bins];
            for (int i = bins + 1; i < end; i++)
                if (scratch[scratch[i]] > scratch[winner]) winner = scratch[i];
        }
        finally { ArrayPool<int>.Shared.Return(scratch); }
        return SD.Color.FromArgb(255,
            ((winner >> 10) & 31) * 8 + 4,
            ((winner >> 5) & 31) * 8 + 4,
            (winner & 31) * 8 + 4);
    }
}
