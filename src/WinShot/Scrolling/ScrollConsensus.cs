using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using SD = System.Drawing;

namespace WinShot.Scrolling;

internal readonly record struct SeamMatch(int Offset, int Votes, int Candidates, bool Ambiguous)
{
    public double Confidence => Votes / (double)Math.Max(1, Candidates);
}

/// <summary>
/// Sample narrow disjoint lanes on either axis. Only distinctive patches that
/// reappear elsewhere get a vote. A fixed panel matches at zero, an animated
/// tile has no counterpart, and a repeated motif has multiple counterparts.
/// None of those patches enters the displacement histogram.
/// </summary>
internal static class ScrollConsensus
{
    // A capture loop can reuse these buffers across frames and band refinements.
    internal sealed class Workspace(int length)
    {
        internal readonly int[] Votes = new int[length + 1];
        internal readonly ulong[] First = new ulong[length];
        internal readonly ulong[] Second = new ulong[length];
        internal readonly Dictionary<ulong, int> Anchors = new(length);
        internal readonly int[] Counts = new int[length];
    }

    internal static SeamMatch Measure(SD.Bitmap before, SD.Bitmap after, bool horizontal,
        int leading, int trailing, Workspace? workspace = null)
    {
        return MeasureLanes(before, after, horizontal, leading, trailing, workspace, wide: false);
    }

    private static SeamMatch MeasureLanes(SD.Bitmap before, SD.Bitmap after, bool horizontal,
        int leading, int trailing, Workspace? workspace, bool wide)
    {
        int length = horizontal ? before.Width : before.Height;
        int cross = horizontal ? before.Height : before.Width;
        int start = Math.Clamp(leading, 0, length);
        int end = length - Math.Clamp(trailing, 0, length - start);
        if (end - start <= 24 || cross < 3 || before.Size != after.Size || ReferenceEquals(before, after))
            return default;

        int lanes = wide ? 3 : Math.Clamp(cross / 64, 3, 24);
        SeamMatch result;
        var bounds = new SD.Rectangle(SD.Point.Empty, before.Size);
        var a = before.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(before));
        try
        {
            var b = after.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(after));
            try
            {
                if (workspace is null || workspace.First.Length < length)
                    workspace = new Workspace(length);
                var votes = workspace.Votes;
                Array.Clear(votes, 0, length + 1);
                int candidates = 0;
                var first = workspace.First;
                var second = workspace.Second;
                var anchors = workspace.Anchors;
                var counts = workspace.Counts;
                for (int lane = 0; lane < lanes; lane++)
                {
                    int x0 = cross * lane / lanes, x1 = cross * (lane + 1) / lanes;
                    Sample(a, horizontal, x0, x1, start, end, first, wide);
                    Sample(b, horizontal, x0, x1, start, end, second, wide);
                    if (first.AsSpan(start, end - start).SequenceEqual(second.AsSpan(start, end - start)))
                        continue;

                    // A five-line neighbourhood distinguishes glyphs even where
                    // several individual scan lines are identical.
                    anchors.Clear();
                    for (int y = start + 4; y < end; y++)
                    {
                        ref int anchor = ref CollectionsMarshal.GetValueRefOrAddDefault(anchors, Patch(second, y), out bool exists);
                        anchor = exists ? -1 : y;
                    }
                    Array.Clear(counts, 0, length);
                    int best = 0, totalVotes = 0;
                    for (int y = start + 4; y < end; y++)
                    {
                        if (!anchors.TryGetValue(Patch(first, y), out int at) || at < 0 || at >= y)
                            continue;
                        int d = y - at;
                        if (end - start - d < 24) continue;
                        totalVotes++;
                        if (++counts[d] > counts[best]) best = d;
                    }
                    if (counts[best] < 6) continue;
                    int run = 0, longest = 0, matches = 0;
                    for (int y = start; y < end - best; y++)
                    {
                        if (first[y + best] == second[y])
                        {
                            matches++;
                            longest = Math.Max(longest, ++run);
                        }
                        else run = 0;
                    }
                    if (longest < 24 || matches * 2 < end - start - best) continue;
                    candidates++;
                    if (counts[best] > 2 * (totalVotes - counts[best]))
                        votes[best]++;
                }

                int winner = 0;
                for (int d = 1; d < length; d++)
                    if (votes[d] > votes[winner]) winner = d;
                int support = winner == 0 ? 0 : votes[winner - 1] + votes[winner] + votes[winner + 1];
                result = support < 2 || support * 2 <= candidates
                    ? new(0, support, candidates, candidates > 0)
                    : new(winner, support, candidates, false);
            }
            finally { after.UnlockBits(b); }
        }
        finally { before.UnlockBits(a); }
        // At a short overlap each narrow lane may see only repeated glyphs.
        // Retry across thirds, still requiring two independent votes.
        if (!wide && result.Offset == 0 && lanes > 3)
        {
            var wider = MeasureLanes(before, after, horizontal, leading, trailing, workspace, wide: true);
            if (wider.Offset > 0) return wider;
        }
        return result;
    }

    private static ulong Patch(ulong[] rows, int y) =>
        (rows[y] * ImageStitcher.FnvPrime ^ rows[y - 2]) * ImageStitcher.FnvPrime ^ rows[y - 4];

    private static unsafe void Sample(BitmapData image, bool horizontal, int x0, int x1,
        int start, int end, ulong[] rows, bool wide)
    {
        int step = Math.Max(1, (x1 - x0) / (wide ? 96 : 20));
        int along = horizontal ? 4 : image.Stride;
        int across = horizontal ? image.Stride : 4;
        for (int y = start; y < end; y++)
        {
            byte* line = (byte*)image.Scan0 + (nint)y * along;
            ulong hash = ImageStitcher.FnvOffsetBasis;
            for (int x = x0; x < x1; x += step)
                hash = (hash ^ *(uint*)(line + (nint)x * across)) * ImageStitcher.FnvPrime;
            rows[y] = hash;
        }
    }
}
