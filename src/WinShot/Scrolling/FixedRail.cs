using System.Drawing.Imaging;
using SD = System.Drawing;

namespace WinShot.Scrolling;

// A stationary pane perpendicular to the scroll axis. Bound it by the first
// changing pixel across all accepted pairs. A blank margin or a horizontal
// rule alone must never erase content.
internal sealed class FixedRail(bool farEdge)
{
    private int _extent = int.MaxValue;
    private int _observations;
    private bool _shiftDisagrees;

    public unsafe void Observe(SD.Bitmap previous, SD.Bitmap current, bool horizontal, int offset)
    {
        if (_extent == 0 || previous.Size != current.Size) return;
        int length = horizontal ? current.Width : current.Height;
        int cross = horizontal ? current.Height : current.Width;
        int limit = Math.Min(_extent, cross * 45 / 100);
        var bounds = new SD.Rectangle(SD.Point.Empty, current.Size);
        var a = previous.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(previous));
        try
        {
            var b = current.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(current));
            try
            {
                int structured = 0, misaligned = 0;
                int step = horizontal ? 4 : a.Stride;
                int extent = 0, boundary = 0;
                int margin = length / 5;
                int across = (farEdge ? -1 : 1) * (horizontal ? a.Stride : 4);
                for (; extent < limit; extent++)
                {
                    int at = farEdge ? cross - 1 - extent : extent;
                    byte* first = (byte*)a.Scan0 + at * (horizontal ? a.Stride : 4);
                    byte* second = (byte*)b.Scan0 + at * (horizontal ? b.Stride : 4);
                    first += margin * step;
                    second += margin * (horizontal ? 4 : b.Stride);
                    int edges = 0, differences = 0, border = 0, i = margin;
                    uint prior = *(uint*)first;
                    for (; i < length - margin; i++)
                    {
                        uint pixel = *(uint*)first;
                        if (pixel != *(uint*)second) break;
                        if (pixel != *(uint*)(first + across)) border++;
                        if (i + offset < length - margin && pixel != *(uint*)(first + offset * step)) differences++;
                        if (prior != pixel) edges++;
                        prior = pixel;
                        first += step;
                        second += horizontal ? 4 : b.Stride;
                    }
                    if (i != length - margin) break;
                    if (border > (length - 2 * margin) / 2) boundary = extent + 1;
                    if (edges >= 4)
                    {
                        structured++;
                        if (differences >= 4) misaligned++;
                    }
                }
                // The stationary prefix can include the first blank rows
                // of a scrolling table. Stop at the nearby panel divider.
                if (boundary > 0 && extent - boundary <= 24) extent = boundary;
                _extent = extent >= 64 && structured >= 24 ? extent : 0;
                _shiftDisagrees |= misaligned >= 24;
                _observations++;
            }
            finally { current.UnlockBits(b); }
        }
        finally { previous.UnlockBits(a); }
    }

    public int Extent => _observations >= 2 && _shiftDisagrees ? _extent : 0;
}
