using System.Drawing.Imaging;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>Fixed bands at the leading and trailing edges of the scroll axis.</summary>
internal readonly record struct FixedBands(int Leading, int Trailing);

/// <summary>
/// Detects viewport chrome that stays in place while the content beneath it scrolls.
/// The detector samples pixels directly and measures each row/column independently, so
/// a small changing area (caret, spinner, timestamp) does not split an otherwise fixed band.
/// </summary>
internal static class FixedRegionDetector
{
    private const int SampleStep = 4;
    private const int ChannelTolerance = 12;
    private const double StableRatio = 0.88;
    private const double ShiftAdvantage = 0.08;
    private const int MinimumBand = 4;

    public static FixedBands DetectVertical(SD.Bitmap previous, SD.Bitmap current, int scrollOffset = 0) =>
        Detect(previous, current, horizontal: false, scrollOffset);

    public static FixedBands DetectHorizontal(SD.Bitmap previous, SD.Bitmap current, int scrollOffset = 0) =>
        Detect(previous, current, horizontal: true, scrollOffset);

    private static FixedBands Detect(SD.Bitmap previous, SD.Bitmap current, bool horizontal, int scrollOffset)
    {
        if (previous.Width != current.Width || previous.Height != current.Height)
            return default;

        int axisLength = horizontal ? current.Width : current.Height;
        int crossLength = horizontal ? current.Height : current.Width;
        if (axisLength < MinimumBand * 3 || crossLength < 2)
            return default;

        var bounds = new SD.Rectangle(0, 0, current.Width, current.Height);
        var prev = previous.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(previous));
        try
        {
            var curr = current.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(current));
            try
            {
                int leading = FindEdgeBand(prev, curr, axisLength, crossLength, horizontal, scrollOffset, false);
                int trailing = FindEdgeBand(prev, curr, axisLength, crossLength, horizontal, scrollOffset, true);
                return leading + trailing > axisLength - 24 ? default : new FixedBands(leading, trailing);
            }
            finally { current.UnlockBits(curr); }
        }
        finally { previous.UnlockBits(prev); }
    }

    // Only the outer thirds can belong to a band. Stop as soon as the gap
    // budget is exhausted. One extra line at the limit supplies the last
    // mean-luma comparison (a border counts on both sides of a transition).
    private static unsafe int FindEdgeBand(BitmapData prev, BitmapData curr, int length, int cross,
        bool horizontal, int offset, bool trailing)
    {
        int maximum = length / 3;
        int allowedGap = Math.Clamp(maximum / 20, 2, 8);
        int samples = (cross + SampleStep - 1) / SampleStep;
        int edgeThreshold = Math.Max(1, samples / 100);
        int lastAccepted = 0, gap = 0, evidence = 0, pinned = 0;
        double priorMean = 0;
        bool priorNeedsBorder = false, priorSolidEdge = false;
        int prevAxis = horizontal ? 4 : prev.Stride;
        int currAxis = horizontal ? 4 : curr.Stride;
        int prevStep = (horizontal ? prev.Stride : 4) * SampleStep;
        int currStep = (horizontal ? curr.Stride : 4) * SampleStep;

        for (int distance = 0; distance <= maximum; distance++)
        {
            int index = trailing ? length - 1 - distance : distance;
            byte* p = (byte*)prev.Scan0 + (nint)index * prevAxis;
            byte* c = (byte*)curr.Scan0 + (nint)index * currAxis;
            // At the trailing edge the old footer hides the source. Test
            // against the earlier position in the NEW frame instead.
            bool hasShift = offset > 0 && (trailing ? offset <= index : offset < length - index);
            byte* shifted = !hasShift ? null : trailing
                ? c - (nint)offset * currAxis : p + (nint)offset * prevAxis;
            int same = 0, moved = 0, edges = 0, priorLuma = -1;
            long sum = 0;
            for (int j = 0; j < samples; j++, p += prevStep, c += currStep)
            {
                if (Similar(p, c)) same++;
                if (hasShift)
                {
                    if (Similar(shifted, trailing ? p : c)) moved++;
                    shifted += trailing ? currStep : prevStep;
                }
                int luma = (c[2] * 77 + c[1] * 151 + c[0] * 28) >> 8;
                sum += luma;
                if (priorLuma >= 0 && Math.Abs(luma - priorLuma) >= 16) edges++;
                priorLuma = luma;
            }

            double mean = sum / (double)samples;
            bool border = distance > 0 && Math.Abs(mean - priorMean) >= 4;
            if (priorNeedsBorder && border)
            {
                evidence++;
                // A single border cannot distinguish near-white page
                // padding from an unlabelled bar wider than the tick.
                priorSolidEdge = distance == lastAccepted && hasShift && priorMean < 224;
            }
            if (distance == maximum) break;
            priorMean = mean;
            priorNeedsBorder = false;

            // An untextured toolbar has only one border. Accept it only
            // when every line from the edge stays put and the corresponding
            // shifted content is different across almost the entire line.
            if (distance == pinned && hasShift && same == samples && moved * 10 <= samples)
                pinned++;
            double ratio = same / (double)samples;
            // A broad fixed band can be partially covered by an animated
            // side rail. Only relax the threshold with strong shift evidence.
            bool fixedBehindRail = hasShift && ratio >= 0.75 &&
                ratio - moved / (double)samples >= 0.60;
            if (fixedBehindRail ||
                (ratio >= StableRatio && (!hasShift || ratio - moved / (double)samples >= ShiftAdvantage)))
            {
                gap = 0;
                lastAccepted = distance + 1;
                // A stable line with no shifted counterpart can extend a band
                // but cannot prove that the band stays put during a scroll.
                if (offset <= 0 || hasShift)
                {
                    if (edges >= edgeThreshold || border) evidence++;
                    else priorNeedsBorder = true;
                }
            }
            // A short first tick can land entirely inside a solid toolbar.
            // Neutral lines may lead to its inner edge but cannot prove it.
            else if (hasShift && same == samples && moved == samples && lastAccepted == 0)
                continue;
            else if (++gap > allowedGap) break;
        }
        bool solid = evidence > 0 && (pinned == lastAccepted && pinned < offset ||
            offset > 0 && lastAccepted >= offset && priorSolidEdge);
        return lastAccepted >= MinimumBand && (evidence >= 2 || solid) ? lastAccepted : 0;
    }

    private static unsafe bool Similar(byte* a, byte* b) =>
        *(uint*)a == *(uint*)b ||
        (Math.Abs(a[0] - b[0]) <= ChannelTolerance &&
         Math.Abs(a[1] - b[1]) <= ChannelTolerance &&
         Math.Abs(a[2] - b[2]) <= ChannelTolerance);
}
