using System.Drawing.Imaging;
using SD = System.Drawing;

namespace WinShot.Scrolling;

internal static class ViewportContent
{
    // Look for an incomplete entry in a repeated list: several regularly
    // spaced text lines have a second field, one has only a short label.
    // Restrict the scan to the document, ignoring side rails and full rules.
    // This is a visual hint for a bounded recheck, never a basis for moving pixels.
    internal static unsafe bool HasPendingEntry(SD.Bitmap frame)
    {
        int w = frame.Width, h = frame.Height;
        if (w < 160 || h < 160) return false;
        var data = frame.LockBits(new SD.Rectangle(0, 0, w, h), ImageLockMode.ReadOnly,
            ImageStitcher.ReadFormat(frame));
        try
        {
            var lines = new List<(int Y, int Width)>();
            int top = -1, last = -1, right = 0;
            int step = Math.Max(1, w / 500);
            for (int y = 0; y < h; y += 2)
            {
                uint* row = (uint*)((byte*)data.Scan0 + (nint)y * data.Stride);
                int edges = 0, extent = 0;
                int prior = (int)(row[0] >> 8 & 255);
                for (int x = step; x < w * 3 / 4; x += step)
                {
                    int level = (int)(row[x] >> 8 & 255);
                    if (Math.Abs(level - prior) >= 48)
                    {
                        edges++;
                        extent = x;
                    }
                    prior = level;
                }
                if (edges >= 6 && edges < w / step / 3)
                {
                    if (top < 0) top = y;
                    last = y;
                    right = Math.Max(right, extent);
                }
                if (top >= 0 && (y - last >= 8 || y + 2 >= h))
                {
                    if (last - top >= 6) lines.Add((top, right));
                    top = -1;
                    right = 0;
                }
            }
            if (lines.Count < 5) return false;
            int pitch = lines.Skip(1).Select((line, i) => line.Y - lines[i].Y)
                .Order().ElementAt((lines.Count - 1) / 2);
            if (pitch < 20 || lines.Skip(1).Where((line, i) =>
                Math.Abs(line.Y - lines[i].Y - pitch) <= pitch / 6).Count() < lines.Count - 2)
                return false;

            int typical = lines.Select(line => line.Width).Order().ElementAt(lines.Count / 2);
            return lines.Any(line => line.Width > w / 20 && line.Width < w / 4 &&
                line.Width * 2 < typical && line.Y + pitch / 2 < h);
        }
        finally { frame.UnlockBits(data); }
    }

    // A flashing ad can change every poll. Require an identical textured
    // majority outside a compact rectangle before ignoring local animation.
    internal static unsafe bool LocalChange(SD.Bitmap before, SD.Bitmap after)
    {
        if (before.Size != after.Size) return false;
        var bounds = new SD.Rectangle(SD.Point.Empty, before.Size);
        var a = before.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(before));
        try
        {
            var b = after.LockBits(bounds, ImageLockMode.ReadOnly, ImageStitcher.ReadFormat(after));
            try
            {
                int minX = bounds.Width, minY = bounds.Height, maxX = -1, maxY = -1;
                int structure = 0;
                for (int y = 0; y < bounds.Height; y += 3)
                {
                    uint* p = (uint*)((byte*)a.Scan0 + (nint)y * a.Stride);
                    uint* q = (uint*)((byte*)b.Scan0 + (nint)y * b.Stride);
                    for (int x = 0; x < bounds.Width; x += 3)
                    {
                        if (p[x] == q[x])
                        {
                            if (x >= 3 && p[x] != p[x - 3]) structure++;
                            continue;
                        }
                        minX = Math.Min(x, minX);
                        maxX = Math.Max(x, maxX);
                        minY = Math.Min(y, minY);
                        maxY = y;
                    }
                }
                return structure >= 32 && maxX > minX && maxY > minY &&
                    (long)(maxX - minX + 1) * (maxY - minY + 1) <= (long)bounds.Width * bounds.Height / 4;
            }
            finally { after.UnlockBits(b); }
        }
        finally { before.UnlockBits(a); }
    }
}
