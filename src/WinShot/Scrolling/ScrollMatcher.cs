using System.Drawing.Imaging;
using System.Runtime.Intrinsics;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>
/// Per-frame signature used by the scroll matcher: one exact FNV hash, one mean-luma
/// value and one vertical-gradient-energy value per row (each also split into three
/// column strips for consensus voting). Computed in a single LockBits pass so the
/// capture loop hashes every frame exactly once and reuses the result when the frame
/// becomes "previous".
/// </summary>
public sealed class FrameSignature
{
    public const int Strips = 3;

    public int Width { get; }
    public int Height { get; }
    /// <summary>Exact FNV-1a hash per row over the side-trimmed span (scrollbars excluded).</summary>
    public ulong[] RowHash { get; }
    /// <summary>Mean luma per row (side-trimmed). AA/ClearType noise averages out here.</summary>
    public float[] Mean { get; }
    /// <summary>Per-pixel-normalized vertical gradient energy per row: mean |L(x,y)-L(x,y-1)|.
    /// Text/edges dominate; AA perturbations are low-amplitude. ~0 on whitespace, which makes
    /// this double as the "does this row carry information" weight.</summary>
    public float[] Energy { get; }
    /// <summary>Same as <see cref="Mean"/>/<see cref="Energy"/> but per column strip (thirds
    /// of the trimmed span), for the multi-strip consensus vote.</summary>
    public float[][] StripMean { get; }
    public float[][] StripEnergy { get; }
    /// <summary>Exact FNV-1a hash per row per strip. Lets the matcher spot a strip that is
    /// byte-identical IN PLACE between two frames (a stationary sidebar) — the one signal
    /// that cleanly separates "this pane moved" from "this pane never moves".</summary>
    public ulong[][] StripHash { get; }

    private FrameSignature(int width, int height, ulong[] rowHash, float[] mean, float[] energy,
        float[][] stripMean, float[][] stripEnergy, ulong[][] stripHash)
    {
        Width = width;
        Height = height;
        RowHash = rowHash;
        Mean = mean;
        Energy = energy;
        StripMean = stripMean;
        StripEnergy = stripEnergy;
        StripHash = stripHash;
    }

    /// <summary>
    /// Side margin excluded from all row math. 5% of the width covers a scrollbar on a normal
    /// region, but a flat 5% is thinner than a ~17px scrollbar once the region is narrow, so
    /// the floor is 50px — capped at a third of the width so a very narrow region still has a
    /// middle left to compare.
    /// </summary>
    public static int SideMargin(int width) => Math.Min(Math.Max(50, width / 20), width / 3);

    public static FrameSignature Build(SD.Bitmap bmp) => Build(bmp, 0, 0);

    /// <summary>
    /// Builds a signature while excluding confirmed viewport-fixed side regions. The normal
    /// scrollbar margin is still respected. This keeps a stationary inspector/sidebar from
    /// dominating vertical motion matching without changing the full-width stitched pixels.
    /// </summary>
    public static unsafe FrameSignature Build(SD.Bitmap bmp, int leftInset, int rightInset)
    {
        int width = bmp.Width, height = bmp.Height;
        int margin = SideMargin(width);
        int startX = Math.Max(margin, Math.Clamp(leftInset, 0, width));
        int endX = Math.Min(width - margin, width - Math.Clamp(rightInset, 0, width));
        if (endX <= startX) { startX = 0; endX = width; }
        int span = endX - startX;
        int stripLen = Math.Max(1, span / Strips);

        var rowHash = new ulong[height];
        var mean = new float[height];
        var energy = new float[height];
        var stripMean = new float[Strips][];
        var stripEnergy = new float[Strips][];
        var stripHash = new ulong[Strips][];
        for (int s = 0; s < Strips; s++)
        {
            stripMean[s] = new float[height];
            stripEnergy[s] = new float[height];
            stripHash[s] = new ulong[height];
        }

        var data = bmp.LockBits(new SD.Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(bmp));
        try
        {
            int workers = Math.Min(height, Math.Min(Math.Clamp(Environment.ProcessorCount, 1, 8),
                (int)Math.Clamp((long)span * height / 65536, 1, 8)));
            int stride = data.Stride;
            nint first = data.Scan0 + startX * 4;
            void ProcessRows(int worker)
            {
                int begin = worker * height / workers, end = (worker + 1) * height / workers;
                for (int y = begin; y < end; y++)
                {
                    byte* row = (byte*)first + (nint)y * stride;
                    byte* previous = y == 0 ? row : row - stride;
                    ulong hash = ImageStitcher.FnvOffsetBasis;
                    long totalSum = 0, totalGrad = 0;
                    for (int s = 0; s < Strips; s++)
                    {
                        int left = Math.Min(span, s * stripLen);
                        int right = s == Strips - 1 ? span : Math.Min(span, left + stripLen);
                        int len = Math.Max(1, right - left);
                        var strip = MeasureStrip(row, previous, left, right, ref hash);
                        stripHash[s][y] = strip.Hash;
                        stripMean[s][y] = strip.Sum / (float)len;
                        stripEnergy[s][y] = strip.Gradient / (float)len;
                        totalSum += strip.Sum;
                        totalGrad += strip.Gradient;
                    }
                    rowHash[y] = hash;
                    mean[y] = totalSum / (float)span;
                    energy[y] = totalGrad / (float)span;
                }
            }
            if (workers == 1) ProcessRows(0);
            else Parallel.For(0, workers, ProcessRows);
        }
        finally
        {
            bmp.UnlockBits(data);
        }
        return new FrameSignature(width, height, rowHash, mean, energy, stripMean, stripEnergy, stripHash);
    }

    private static unsafe (ulong Hash, long Sum, long Gradient) MeasureStrip(
        byte* row, byte* previous, int left, int right, ref ulong rowHash)
    {
        // Row hashes include alpha. Strip hashes intentionally only include BGR.
        ulong hash = rowHash, strip = ImageStitcher.FnvOffsetBasis;
        const ulong prime = ImageStitcher.FnvPrime;
        for (int i = left * 4; i < right * 4; i += 4)
        {
            hash = (hash ^ row[i]) * prime;
            strip = (strip ^ row[i]) * prime;
            hash = (hash ^ row[i + 1]) * prime;
            strip = (strip ^ row[i + 1]) * prime;
            hash = (hash ^ row[i + 2]) * prime;
            strip = (strip ^ row[i + 2]) * prime;
            hash = (hash ^ row[i + 3]) * prime;
        }
        rowHash = hash;

        int x = left;
        long sum = 0, gradient = 0;
        if (Vector256.IsHardwareAccelerated)
        {
            var sums = Vector256<int>.Zero;
            var gradients = Vector256<int>.Zero;
            for (; x <= right - 8; x += 8)
            {
                var current = Luma(Vector256.Load((uint*)row + x));
                var above = Luma(Vector256.Load((uint*)previous + x));
                sums += current;
                gradients += Vector256.Abs(current - above);
            }
            sum = Vector256.Sum(sums);
            gradient = Vector256.Sum(gradients);
        }
        for (; x < right; x++)
        {
            int i = x * 4;
            int l = (row[i + 2] * 77 + row[i + 1] * 151 + row[i] * 28) >> 8;
            int above = (previous[i + 2] * 77 + previous[i + 1] * 151 + previous[i] * 28) >> 8;
            sum += l;
            gradient += Math.Abs(l - above);
        }
        return (strip, sum, gradient);
    }

    private static Vector256<int> Luma(Vector256<uint> pixels)
    {
        var mask = Vector256.Create(255u);
        return (((pixels & mask) * 28u + ((pixels >> 8) & mask) * 151u +
            ((pixels >> 16) & mask) * 77u) >> 8).AsInt32();
    }
}

/// <summary>
/// Growable 1-D profile of the whole stitched canvas (mean + energy per row, per strip),
/// appended in lockstep with the stitched bitmap. Lets the matcher re-locate a live frame
/// anywhere in the capture ("scroll back up to continue") without keeping bitmap copies —
/// a 32000-row canvas costs ~1 MB of floats.
/// </summary>
public sealed class CanvasProfile
{
    private ulong[] _rowHash = new ulong[4096];
    private float[] _mean = new float[4096];
    private float[] _energy = new float[4096];
    private readonly float[][] _stripMean;
    private readonly float[][] _stripEnergy;

    public int Height { get; private set; }
    public ulong[] RowHash => _rowHash;
    public float[] Mean => _mean;
    public float[] Energy => _energy;
    public float[][] StripMean => _stripMean;
    public float[][] StripEnergy => _stripEnergy;

    public CanvasProfile()
    {
        _stripMean = new float[FrameSignature.Strips][];
        _stripEnergy = new float[FrameSignature.Strips][];
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            _stripMean[s] = new float[4096];
            _stripEnergy[s] = new float[4096];
        }
    }

    /// <summary>Drops the bottom rows, mirroring a stitch retraction (newly detected footer).</summary>
    public void Retract(int rows) => Height = Math.Max(0, Height - rows);

    /// <summary>Overwrites profile rows [destStart, destStart+count) with rows
    /// [srcStart, srcStart+count) of <paramref name="sig"/> — keeps the profile in lockstep
    /// with a stitch whose seam zone was overwritten (floating-chrome healing).</summary>
    public void Overwrite(FrameSignature sig, int srcStart, int count, int destStart)
    {
        if (count <= 0 || destStart < 0 || destStart + count > Height)
            return;
        Array.Copy(sig.RowHash, srcStart, _rowHash, destStart, count);
        Array.Copy(sig.Mean, srcStart, _mean, destStart, count);
        Array.Copy(sig.Energy, srcStart, _energy, destStart, count);
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            Array.Copy(sig.StripMean[s], srcStart, _stripMean[s], destStart, count);
            Array.Copy(sig.StripEnergy[s], srcStart, _stripEnergy[s], destStart, count);
        }
    }

    /// <summary>Appends rows [start, start+count) of <paramref name="sig"/>'s profiles.</summary>
    public void Append(FrameSignature sig, int start, int count)
    {
        EnsureCapacity(Height + count);
        Array.Copy(sig.RowHash, start, _rowHash, Height, count);
        Array.Copy(sig.Mean, start, _mean, Height, count);
        Array.Copy(sig.Energy, start, _energy, Height, count);
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            Array.Copy(sig.StripMean[s], start, _stripMean[s], Height, count);
            Array.Copy(sig.StripEnergy[s], start, _stripEnergy[s], Height, count);
        }
        Height += count;
    }

    private void EnsureCapacity(int needed)
    {
        if (needed <= _mean.Length) return;
        int cap = Math.Max(needed, _mean.Length * 2);
        Array.Resize(ref _rowHash, cap);
        Array.Resize(ref _mean, cap);
        Array.Resize(ref _energy, cap);
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            Array.Resize(ref _stripMean[s], cap);
            Array.Resize(ref _stripEnergy[s], cap);
        }
    }
}

/// <summary>
/// Result of locating a live frame inside the stitched canvas: <see cref="Position"/> is the
/// canvas row where the frame's row 0 aligns; <see cref="NewRows"/> is how many frame rows
/// extend past the canvas bottom (0 = the frame is entirely over already-captured content).
/// </summary>
public readonly record struct CanvasLock(int Position, int NewRows);

/// <summary>
/// Scroll alignment with two tiers plus verification gates. Tier 1 is the exact FNV
/// longest-distinctive-run matcher (byte-perfect for native apps that blit on scroll).
/// Tier 2 handles browsers/WPF apps that re-rasterize text at each scroll position
/// (sub-pixel AA — rows are never byte-identical): zero-mean normalized cross-correlation
/// of the per-row gradient-energy profiles, accepted only if it passes ALL gates —
/// information floor (enough non-blank rows in the overlap), unique peak (rejects
/// repetitive content), mean-luma confirmation, and 2-of-3 column-strip consensus
/// (rejects offsets carried by one region, e.g. a sticky sidebar). Tolerance only ever
/// CONFIRMS an offset found by correlation; it never searches — that inversion is what
/// sank the previous "tolerant matching" attempt.
/// </summary>
public static class ScrollMatcher
{
    /// <summary>Minimum NCC score for an acceptable offset.</summary>
    private const float MinScore = 0.60f;
    /// <summary>Best peak must beat the runner-up outside the exclusion zone by this margin.</summary>
    private const float PeakMargin = 0.05f;
    /// <summary>Rows around the best offset treated as the SAME peak (its shoulders), not a
    /// rival. Gradient profiles of text decorrelate within a few rows, so ±4 covers the peak
    /// width; repetitive content (table rows etc.) repeats at larger periods and still lands
    /// outside the zone, where it correctly kills the match.</summary>
    private const int PeakExclusionZone = 4;
    /// <summary>A row is informative when its normalized gradient energy exceeds this
    /// (plain AA noise floor is well below 1 luma unit/px).</summary>
    private const float EnergyFloor = 1.5f;
    /// <summary>Minimum informative rows required in the compared overlap.</summary>
    private const int MinInformativeRows = 8;
    /// <summary>Mean-luma profiles at the chosen offset must agree within this per row.</summary>
    private const float MeanConfirmTolerance = 3.0f;
    /// <summary>Strips voting for the offset (NCC score ≥ 0.5) required, among informative strips.</summary>
    private const int MinStripVotes = 2;
    private const float StripVoteScore = 0.50f;

    /// <summary>
    /// How many pixels the content moved up between <paramref name="previous"/> and
    /// <paramref name="current"/>; 0 when no verifiable movement was found. The bottom
    /// <paramref name="bottomBand"/> rows (fixed footer) are excluded from all comparisons.
    /// Runs the exact tier first, then the correlation tier.
    /// </summary>
    public static int FindOffset(FrameSignature previous, FrameSignature current, int bottomBand = 0)
        => FindOffset(previous, current, 0, bottomBand);

    /// <summary>
    /// Fractional part of the last correlation peak (parabolic fit over the three NCC
    /// scores around the winner). Near 0 = the content sat on an integer row boundary;
    /// above ~0.2 = the frame was grabbed MID smooth-scroll animation and stitching it
    /// would tear the join by a sub-pixel drift. Exact-tier matches always reset it to 0.
    /// The capture loop is single-threaded per capture; thread-static keeps tests isolated.
    /// </summary>
    [ThreadStatic] public static float LastPeakFraction;

    /// <summary>Band-aware overload that excludes fixed chrome at both viewport edges.
    /// <paramref name="expectedOffset"/> (0 = none) is a calibration prior: when the
    /// unique-peak gate would refuse because repetitive content produced rival peaks, a
    /// winner within a few px of the prediction is accepted anyway — the prior only ever
    /// DISAMBIGUATES between found peaks, it never searches (the tolerant-matching lesson).</summary>
    public static int FindOffset(FrameSignature previous, FrameSignature current, int topBand, int bottomBand,
        int expectedOffset = 0)
    {
        LastPeakFraction = 0f;
        if (previous.Height != current.Height || previous.Width != current.Width)
            return 0;

        int exact = ImageStitcher.FindScrollOffsetFromHashes(previous.RowHash, current.RowHash, topBand, bottomBand);
        if (exact > 0)
            return exact;

        return FindOffsetByCorrelation(previous, current, topBand, bottomBand, expectedOffset);
    }

    // The exact column matcher cannot track subpixel color changes. Rotate
    // private copies only on a miss so both axes share the same noise gates.
    internal static int FindHorizontalOffset(SD.Bitmap before, SD.Bitmap after, int left, int right)
    {
        using var a = (SD.Bitmap)before.Clone();
        using var b = (SD.Bitmap)after.Clone();
        a.RotateFlip(SD.RotateFlipType.Rotate90FlipNone);
        b.RotateFlip(SD.RotateFlipType.Rotate90FlipNone);
        var previous = FrameSignature.Build(a);
        var current = FrameSignature.Build(b);
        int forward = FindOffset(previous, current, left, right);
        int backward = FindOffset(current, previous, left, right);
        return forward > 0 && backward > 0 ? 0 : forward - backward;
    }

    private static int FindOffsetByCorrelation(FrameSignature prev, FrameSignature curr, int topBand, int bottomBand,
        int expectedOffset = 0)
    {
        int height = curr.Height;
        int start = Math.Clamp(topBand, 0, height / 2);
        int end = height - Math.Clamp(bottomBand, 0, height / 2);
        if (end - start < MinInformativeRows * 2)
            return 0;
        // Candidate d: current row y aligns with previous row y+d.
        int maxOffset = end - start - MinInformativeRows * 2;
        if (maxOffset < 1)
            return 0;

        // A strip that is byte-identical IN PLACE between the two frames is a stationary
        // region (sidebar, inspector pane). Its autocorrelation peaks at tiny lags and it
        // actively vetoes the true offset in the mean gate — so when at least one strip
        // moved, search and confirm on the moving strips only.
        Span<bool> stripStatic = stackalloc bool[FrameSignature.Strips];
        int staticStrips = 0;
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            if (StripIsStatic(prev, curr, s, start, end))
            {
                stripStatic[s] = true;
                staticStrips++;
            }
        }
        float[] currEnergy = curr.Energy, prevEnergy = prev.Energy;
        float[] currMean = curr.Mean, prevMean = prev.Mean;
        if (staticStrips > 0 && staticStrips < FrameSignature.Strips)
        {
            currEnergy = CombineMovingStrips(curr.StripEnergy, stripStatic, height);
            prevEnergy = CombineMovingStrips(prev.StripEnergy, stripStatic, height);
            currMean = CombineMovingStrips(curr.StripMean, stripStatic, height);
            prevMean = CombineMovingStrips(prev.StripMean, stripStatic, height);
        }
        else if (staticStrips == FrameSignature.Strips)
        {
            return 0; // nothing in the region moved
        }

        float bestScore = float.MinValue, secondScore = float.MinValue;
        int bestOffset = 0;
        int currentInformative = CountInformative(currEnergy, start, end - start);
        int previousInformative = CountInformative(prevEnergy, start, end - start);
        for (int d = 1; d < maxOffset; d++)
        {
            int overlap = end - start - d;
            // Each additional offset removes one row from each overlap.
            if (currEnergy[end - d] > EnergyFloor) currentInformative--;
            if (prevEnergy[start + d - 1] > EnergyFloor) previousInformative--;
            if (currentInformative < MinInformativeRows || previousInformative < MinInformativeRows)
                break;

            float score = Ncc(currEnergy, start, prevEnergy, start + d, overlap);
            if (score > bestScore)
            {
                if (Math.Abs(d - bestOffset) > PeakExclusionZone)
                    secondScore = bestScore;
                bestScore = score;
                bestOffset = d;
            }
            else if (Math.Abs(d - bestOffset) > PeakExclusionZone && score > secondScore)
            {
                secondScore = score;
            }
        }

        if (bestOffset == 0 || bestScore < MinScore)
            return 0;
        if (secondScore > float.MinValue && bestScore - secondScore < PeakMargin &&
            (expectedOffset <= 0 || Math.Abs(bestOffset - expectedOffset) > 8))
        {
            // Repetitive content: several offsets look alike — refuse to guess, UNLESS the
            // winner agrees with the wheel calibration prediction (we injected a known
            // number of notches); the prior breaks the tie but never overrides the gates.
            return 0;
        }

        int overlapLen = end - start - bestOffset;
        if (!MeanConfirms(currMean, start, prevMean, start + bestOffset, overlapLen))
            return 0;
        if (!StripsAgree(curr, prev, stripStatic, start, bestOffset, overlapLen))
            return 0;

        // Sub-pixel peak fit (3-point parabola): a large fractional part means the frame
        // was grabbed mid smooth-scroll animation — the caller can re-grab instead of
        // stitching a torn join.
        if (bestOffset > 1 && bestOffset < maxOffset - 1)
        {
            int overlapM = end - start - (bestOffset - 1);
            int overlapP = end - start - (bestOffset + 1);
            float sm = Ncc(currEnergy, start, prevEnergy, start + bestOffset - 1, overlapM);
            float sp = Ncc(currEnergy, start, prevEnergy, start + bestOffset + 1, overlapP);
            float denom = sm - 2f * bestScore + sp;
            if (Math.Abs(denom) > 1e-6f)
                LastPeakFraction = Math.Abs(0.5f * (sm - sp) / denom);
        }
        return bestOffset;
    }

    /// <summary>Ratio of rows in [start, end) that must be byte-identical in place for a strip
    /// to count as stationary. Below 100% so a blinking caret or spinner can't hide a truly
    /// static pane.</summary>
    private const float StaticStripRatio = 0.95f;

    private static bool StripIsStatic(FrameSignature prev, FrameSignature curr, int strip, int start, int end)
    {
        int len = end - start;
        if (len <= 0)
            return false;
        int same = 0;
        ulong[] a = prev.StripHash[strip], b = curr.StripHash[strip];
        for (int y = start; y < end; y++)
        {
            if (a[y] == b[y])
                same++;
        }
        return same >= (int)(len * StaticStripRatio);
    }

    /// <summary>Averages the per-strip profiles of the non-static strips into one profile.
    /// Strips are equal width (the last one within a pixel or two), so a plain average is a
    /// faithful stand-in for recomputing the profile over the moving span.</summary>
    private static float[] CombineMovingStrips(float[][] strips, ReadOnlySpan<bool> stripStatic, int height)
    {
        var combined = new float[height];
        int moving = 0;
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            if (stripStatic[s])
                continue;
            moving++;
            float[] src = strips[s];
            for (int y = 0; y < height; y++)
                combined[y] += src[y];
        }
        if (moving > 1)
        {
            for (int y = 0; y < height; y++)
                combined[y] /= moving;
        }
        return combined;
    }

    /// <summary>
    /// Locates <paramref name="frame"/> inside the stitched canvas (bottom
    /// <paramref name="searchWindow"/> rows; pass int.MaxValue to search everything).
    /// Used to re-lock after a too-fast scroll ("scroll back up") and to recognize
    /// already-captured content so scrolling back never duplicates rows. Returns null
    /// unless a verified unique alignment exists. The frame's bottom
    /// <paramref name="bottomBand"/> rows are ignored (fixed footer).
    /// </summary>
    public static CanvasLock? LocateInCanvas(CanvasProfile canvas, FrameSignature frame,
        int searchWindow = int.MaxValue, int bottomBand = 0)
        => LocateInCanvas(canvas, frame, searchWindow, 0, bottomBand);

    /// <summary>Band-aware canvas lookup that ignores fixed leading and trailing chrome.</summary>
    public static CanvasLock? LocateInCanvas(CanvasProfile canvas, FrameSignature frame,
        int searchWindow, int topBand, int bottomBand)
    {
        int top = Math.Clamp(topBand, 0, frame.Height / 2);
        int bottom = Math.Clamp(bottomBand, 0, frame.Height / 2);
        int frameRows = frame.Height - top - bottom;
        if (canvas.Height < MinInformativeRows * 2 || frameRows < MinInformativeRows * 2)
            return null;

        int windowStart = Math.Max(0, canvas.Height - Math.Min(searchWindow, canvas.Height));
        // p = canvas row where frame row 0 sits. The frame may overhang the canvas bottom by
        // up to frameRows - MinInformativeRows*2 rows (we still need a meaningful overlap).
        int pMax = canvas.Height - top - MinInformativeRows * 2;

        // Native/GDI content often preserves exact rows. Use that strongest evidence first;
        // it also makes recovery immune to a stationary sidebar once both profiles use the
        // same side crop. Repetitive exact matches remain ambiguous and fall through to NCC.
        int exactBestPosition = -1, exactBestRun = 0, exactSecondRun = 0;
        for (int p = windowStart; p <= pMax; p++)
        {
            int canvasStart = p + top;
            int overlap = Math.Min(frameRows, canvas.Height - canvasStart);
            int run = 0, longest = 0;
            for (int i = 0; i < overlap; i++)
            {
                if (frame.RowHash[top + i] == canvas.RowHash[canvasStart + i])
                {
                    run++;
                    longest = Math.Max(longest, run);
                }
                else
                {
                    run = 0;
                }
            }
            if (longest > exactBestRun)
            {
                exactSecondRun = exactBestRun;
                exactBestRun = longest;
                exactBestPosition = p;
            }
            else if (longest > exactSecondRun)
            {
                exactSecondRun = longest;
            }
        }
        if (exactBestPosition >= 0 && exactBestRun >= MinInformativeRows &&
            exactBestRun - exactSecondRun >= 2)
        {
            int exactNewRows = Math.Max(0,
                exactBestPosition + top + frameRows - canvas.Height);
            return new CanvasLock(exactBestPosition, exactNewRows);
        }

        float bestScore = float.MinValue, secondScore = float.MinValue;
        int bestPos = -1;
        for (int p = windowStart; p <= pMax; p++)
        {
            int canvasStart = p + top;
            int overlap = Math.Min(frameRows, canvas.Height - canvasStart);
            if (CountInformative(frame.Energy, top, overlap) < MinInformativeRows ||
                CountInformative(canvas.Energy, canvasStart, overlap) < MinInformativeRows)
                continue;

            float score = Ncc(frame.Energy, top, canvas.Energy, canvasStart, overlap);
            if (score > bestScore)
            {
                if (bestPos >= 0 && Math.Abs(p - bestPos) > PeakExclusionZone)
                    secondScore = bestScore;
                bestScore = score;
                bestPos = p;
            }
            else if (bestPos >= 0 && Math.Abs(p - bestPos) > PeakExclusionZone && score > secondScore)
            {
                secondScore = score;
            }
        }

        if (bestPos < 0 || bestScore < MinScore)
            return null;
        if (secondScore > float.MinValue && bestScore - secondScore < PeakMargin)
            return null;

        int overlapLen = Math.Min(frameRows, canvas.Height - (bestPos + top));
        if (!MeanConfirms(frame.Mean, top, canvas.Mean, bestPos + top, overlapLen))
            return null;

        int newRows = Math.Max(0, bestPos + top + frameRows - canvas.Height);
        return new CanvasLock(bestPos, newRows);
    }

    /// <summary>True when every row hash matches — the "user paused / nothing changed" test.</summary>
    public static bool Identical(FrameSignature a, FrameSignature b)
    {
        if (a.Height != b.Height) return false;
        for (int y = 0; y < a.Height; y++)
        {
            if (a.RowHash[y] != b.RowHash[y])
                return false;
        }
        return true;
    }

    /// <summary>
    /// Cheap paused-frame pre-check: hashes 16 evenly spaced rows of <paramref name="bmp"/>
    /// (side-trimmed like the full signature) so a manual-mode poll can skip the full
    /// signature build while nothing moves. Any real scroll changes sampled rows, so a
    /// sparse match is safe to treat as "no movement" — content changing ONLY between the
    /// sampled rows (a blinking caret, a spinner) is exactly what we want to ignore anyway.
    /// </summary>
    public static unsafe ulong SparseProbe(SD.Bitmap bmp)
    {
        int width = bmp.Width, height = bmp.Height;
        int margin = FrameSignature.SideMargin(width);
        int startX = margin, endX = width - margin;
        if (endX <= startX) { startX = 0; endX = width; }

        var data = bmp.LockBits(new SD.Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(bmp));
        try
        {
            ulong hash = ImageStitcher.FnvOffsetBasis;
            int step = Math.Max(1, height / 16);
            for (int y = step / 2; y < height; y += step)
            {
                byte* row = (byte*)data.Scan0 + (nint)y * data.Stride;
                // A red-on-black table can move without changing its blue channel.
                for (int x = startX; x < endX; x++)
                    hash = (hash ^ (((uint*)row)[x] & 0x00ffffffu)) * ImageStitcher.FnvPrime;
                hash = (hash ^ (ulong)y) * ImageStitcher.FnvPrime;
            }
            return hash;
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }

    /// <summary>True when the frame carries almost no visual information (a blank viewport —
    /// e.g. scrolling through a whitespace gap). Alignment is impossible on such frames.</summary>
    public static bool IsLowInformation(FrameSignature sig) =>
        CountInformative(sig.Energy, 0, sig.Height) < MinInformativeRows;

    private static int CountInformative(float[] energy, int start, int count)
    {
        int n = 0;
        int end = start + count;
        for (int y = start; y < end; y++)
        {
            if (energy[y] > EnergyFloor)
                n++;
        }
        return n;
    }

    /// <summary>Zero-mean normalized cross-correlation of a[ao..ao+len) vs b[bo..bo+len).</summary>
    private static float Ncc(float[] a, int ao, float[] b, int bo, int len)
    {
        float ma = 0, mb = 0;
        for (int i = 0; i < len; i++) { ma += a[ao + i]; mb += b[bo + i]; }
        ma /= len; mb /= len;

        float dot = 0, na = 0, nb = 0;
        for (int i = 0; i < len; i++)
        {
            float da = a[ao + i] - ma, db = b[bo + i] - mb;
            dot += da * db;
            na += da * da;
            nb += db * db;
        }
        if (na < 1e-6f || nb < 1e-6f)
            return -1f; // flat signal — no information to correlate
        return dot / MathF.Sqrt(na * nb);
    }

    private static bool MeanConfirms(float[] a, int ao, float[] b, int bo, int len)
    {
        // Tolerant check that only CONFIRMS the already-chosen offset: average absolute
        // mean-luma disagreement across the overlap must be small. AA re-rasterization
        // barely moves a row's mean; a wrong offset misplaces whole rows and blows past this.
        float sum = 0;
        for (int i = 0; i < len; i++)
            sum += Math.Abs(a[ao + i] - b[bo + i]);
        return sum / len <= MeanConfirmTolerance;
    }

    private static bool StripsAgree(FrameSignature curr, FrameSignature prev,
        ReadOnlySpan<bool> stripStatic, int start, int offset, int len)
    {
        int votes = 0, informative = 0;
        bool anyStatic = false;
        for (int s = 0; s < FrameSignature.Strips; s++)
        {
            if (stripStatic[s])
            {
                // A stationary strip is not evidence for ANY offset — it must neither vote
                // nor count as informative, or it drags the consensus toward lag 0.
                anyStatic = true;
                continue;
            }
            if (CountInformative(curr.StripEnergy[s], start, len) < MinInformativeRows)
                continue; // blank strip abstains
            informative++;
            if (Ncc(curr.StripEnergy[s], start, prev.StripEnergy[s], start + offset, len) >= StripVoteScore)
                votes++;
        }
        if (informative == 0)
        {
            // With no static strip, sparse content already passed the full-span gates and the
            // strip vote has nothing to add. But when a static strip exists and NO moving
            // strip is informative, the full-span score was carried by the static strip alone
            // — the exact hole that admitted sidebar micro-offsets. Refuse.
            return !anyStatic;
        }
        if (informative == 1)
            return votes >= 1;
        return votes >= Math.Min(MinStripVotes, informative);
    }
}
