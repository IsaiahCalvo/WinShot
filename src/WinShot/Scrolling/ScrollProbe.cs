using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>
/// Ground truth for "which part of this region actually scrolls": grab two frames with no
/// input to mask animations. Probe one notch at a time until a direction moves, then
/// measure the changed pixels and reverse that notch. Detector hints (UIA/Win32) only snap the result's edges; when
/// they disagree with the probe, the probe wins. Any failure returns the original region —
/// the probe may narrow a capture, never block one.
/// </summary>
public static class ScrollProbe
{
    private const int SampleStep = 2;
    private const int Tolerance = 12;
    private const int MinChangedSamplesPerLine = 4;
    private const int SnapPx = 12;
    private const int MinPaneWidth = 220;
    private const int MinPaneHeight = 160;

    public static SD.Rectangle Refine(
        SD.Rectangle regionPx,
        PaneInfo? hint,
        Func<SD.Rectangle, SD.Bitmap>? grab = null,
        Action<int>? wheel = null,
        Action<int>? sleep = null,
        Action<int>? horizontalWheel = null, SD.Point? pointer = null)
    {
        grab ??= CaptureService.CaptureScreenRegion;
        // A Chromium render widget can contain multiple independent panes.
        // Prefer the pointer over the widget centre and query that same point
        // for a hint. Never inject a real horizontal tick in a simulated run.
        if (wheel is null)
        {
            if (GetCursorPos(out var cursor)) pointer ??= new SD.Point(cursor.X, cursor.Y);
            if (pointer is SD.Point point && regionPx.Contains(point) &&
                (hint is null || !hint.Value.RectPx.Contains(point) || hint.Value.Source == PaneSource.UiaUnverified))
                hint = ScrollPaneDetector.FromPoint(point, TimeSpan.FromMilliseconds(500));
            var target = ProbePoint(regionPx, pointer);
            wheel = WheelAt(target, false);
            horizontalWheel ??= WheelAt(target, true);
        }
        sleep ??= Thread.Sleep;
        SD.Bitmap? before = null, control = null, after = null;
        Action? restore = null;
        try
        {
            control = grab(regionPx);
            sleep(140);
            before = grab(regionPx);
            var animation = ChangedLines(control, before);

            SD.Rectangle Probe(Action<int> send, int delta)
            {
                send(delta);
                restore = () => send(-delta); // best effort if the grab fails
                sleep(260);
                after?.Dispose();
                after = grab(regionPx);
                sleep(160);
                using var settled = grab(regionPx);
                if (!ImageStitcher.FramesIdentical(after, settled))
                {
                    after.Dispose();
                    after = (SD.Bitmap)settled.Clone();
                }
                var raw = BoundingRect(ChangedLines(before, after), animation, regionPx);
                // Reversing an ignored notch at the bottom would scroll a
                // chat AWAY from the user's starting position.
                if (raw.IsEmpty) restore = null;
                return raw;
            }

            SD.Rectangle ProbeAxis(Action<int> send, int forward)
            {
                var moving = Probe(send, forward);
                return moving.IsEmpty ? Probe(send, -forward) : moving;
            }

            bool sideways = hint is { HorizontalOnly: true } && horizontalWheel is not null;
            SD.Rectangle raw = sideways ? ProbeAxis(horizontalWheel!, 120) : ProbeAxis(wheel, -120);
            if (raw.IsEmpty && horizontalWheel is not null && !sideways)
                raw = ProbeAxis(horizontalWheel, 120);
            if (raw.IsEmpty)
            {
                Log.Info("Scroll probe: nothing moved — keeping the selected region");
                return regionPx;
            }

            SD.Rectangle movedRect = FinishRect(raw, hint, regionPx);
            if (movedRect.Width < MinPaneWidth || movedRect.Height < MinPaneHeight ||
                movedRect.Width * movedRect.Height >= regionPx.Width * regionPx.Height * 92L / 100L)
            {
                return regionPx; // nothing meaningful to shrink (or implausibly tiny)
            }
            Log.Info($"Scroll probe: region {regionPx.Width}x{regionPx.Height} → pane " +
                $"{movedRect.Width}x{movedRect.Height} at ({movedRect.X},{movedRect.Y}) " +
                $"hint={hint?.Source.ToString() ?? "none"}");
            return movedRect;
        }
        catch (Exception ex)
        {
            Log.Error("Scroll probe failed (non-fatal) — keeping the selected region", ex);
            return regionPx;
        }
        finally
        {
            if (restore is not null)
            {
                try
                {
                    restore(); // put the page back where the user left it
                    sleep(200);
                }
                catch (Exception) { /* restore is best-effort */ }
            }
            control?.Dispose();
            before?.Dispose();
            after?.Dispose();
        }
    }

    internal static SD.Point ProbePoint(SD.Rectangle region, SD.Point? pointer) =>
        pointer is SD.Point point && region.Contains(point) ? point :
            new SD.Point(region.X + region.Width / 2, region.Y + region.Height / 2);

    /// <summary>
    /// Puts the cursor over the region for the single probe notch and then back. The capture
    /// loop no longer does this -- it waits for the pointer instead -- but the probe runs
    /// before there is any chrome to say so, twice, and reverses its own notch, so asking the
    /// user to park the pointer for a measurement they were never told about would be worse
    /// than borrowing it for one tick. The restore is skipped if anything else moved the
    /// cursor in the meantime.
    /// </summary>
    private static Action<int> WheelAt(SD.Point point, bool horizontal) => delta =>
    {
        int cx = point.X, cy = point.Y;
        GetCursorPos(out var orig);
        SetCursorPos(cx, cy);
        SendWheel(delta, horizontal);
        if (GetCursorPos(out var now) && now.X == cx && now.Y == cy)
            SetCursorPos(orig.X, orig.Y);
    };

    private readonly record struct Changed(bool[] Columns, bool[] Rows);

    /// <summary>Per-column and per-row "did anything change here" flags between two frames,
    /// sampled every <see cref="SampleStep"/> px with a small luma tolerance.</summary>
    private static Changed ChangedLines(SD.Bitmap a, SD.Bitmap b)
    {
        int width = a.Width, height = a.Height;
        var colHits = new int[width];
        var rowHits = new int[height];
        var da = a.LockBits(new SD.Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        var db = b.LockBits(new SD.Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var rowA = new byte[width * 4];
            var rowB = new byte[width * 4];
            for (int y = 0; y < height; y += SampleStep)
            {
                Marshal.Copy(da.Scan0 + y * da.Stride, rowA, 0, rowA.Length);
                Marshal.Copy(db.Scan0 + y * db.Stride, rowB, 0, rowB.Length);
                for (int x = 0; x < width; x += SampleStep)
                {
                    int i = x * 4;
                    if (Math.Abs(rowA[i] - rowB[i]) > Tolerance ||
                        Math.Abs(rowA[i + 1] - rowB[i + 1]) > Tolerance ||
                        Math.Abs(rowA[i + 2] - rowB[i + 2]) > Tolerance)
                    {
                        colHits[x]++;
                        rowHits[y]++;
                    }
                }
            }
        }
        finally
        {
            a.UnlockBits(da);
            b.UnlockBits(db);
        }

        var cols = new bool[width];
        var rows = new bool[height];
        for (int x = 0; x < width; x++) cols[x] = colHits[x] >= MinChangedSamplesPerLine;
        for (int y = 0; y < height; y++) rows[y] = rowHits[y] >= MinChangedSamplesPerLine;
        return new Changed(cols, rows);
    }

    /// <summary>Columns further apart than this with nothing moving between them belong to
    /// different panes (a chat pane and a side rail), not one pane with a text gap.</summary>
    private const int ColumnGapPx = 96;

    private static SD.Rectangle BoundingRect(Changed moved, Changed animation, SD.Rectangle region)
    {
        // Cluster moved columns: runs separated by less than ColumnGapPx of static columns
        // merge; the biggest cluster is the scrolling pane. A neighbouring static rail whose
        // scrollbar or hover state flickered is a small, far-away island — dropped here
        // instead of dragging the pane edge across the gutter into it.
        int bestLeft = -1, bestRight = -1, bestCount = 0;
        int runLeft = -1, runRight = -1, runCount = 0;
        for (int x = 0; x <= moved.Columns.Length; x++)
        {
            bool hit = x < moved.Columns.Length && moved.Columns[x] && !animation.Columns[x];
            if (hit)
            {
                if (runLeft < 0 || x - runRight > ColumnGapPx)
                {
                    if (runCount > bestCount)
                    {
                        bestLeft = runLeft; bestRight = runRight; bestCount = runCount;
                    }
                    runLeft = x;
                    runCount = 0;
                }
                runRight = x;
                runCount++;
            }
        }
        if (runCount > bestCount)
        {
            bestLeft = runLeft; bestRight = runRight; bestCount = runCount;
        }

        int top = -1, bottom = -1;
        for (int y = 0; y < moved.Rows.Length; y++)
        {
            if (!moved.Rows[y] || animation.Rows[y]) continue;
            if (top < 0) top = y;
            bottom = y;
        }
        if (bestLeft < 0 || top < 0)
            return SD.Rectangle.Empty;
        return new SD.Rectangle(region.X + bestLeft, region.Y + top,
            bestRight - bestLeft + 1, bottom - top + 1);
    }

    private const int Pad = 16;

    /// <summary>
    /// The probe sees moved INK, not the pane's blank padding, so the hint decides each
    /// edge unless the movement clearly escapes it (then the hint lied for that edge and
    /// the probe's padded edge wins). Without a hint, breathe by <see cref="Pad"/> px so
    /// text is not cropped flush.
    /// </summary>
    private static SD.Rectangle FinishRect(SD.Rectangle raw, PaneInfo? hint, SD.Rectangle region)
    {
        SD.Rectangle h = hint is PaneInfo info
            ? SD.Rectangle.Intersect(info.RectPx, region)
            : SD.Rectangle.Empty;
        SD.Rectangle result;
        if (h.IsEmpty)
        {
            result = raw;
            result.Inflate(Pad, Pad);
        }
        else
        {
            // A hint edge may only pull a probe edge outward a bounded distance — unless
            // the hint source is trusted (a real Win32 scrollbar or first-party UIA pane,
            // whose rect IS the pane border). An unverified Chromium hint can be the whole
            // web area, and adopting its border would drag the pane edge across a static
            // gutter into a neighbouring rail (observed live: the Outputs/Sources rail
            // sliced into a chat capture).
            bool trusted = hint is PaneInfo t &&
                t.Source is PaneSource.Win32Exact or PaneSource.UiaVerified;
            int reach = trusted ? int.MaxValue : Math.Max(SnapPx * 4, region.Width / 8);
            result = SD.Rectangle.FromLTRB(
                raw.Left < h.Left - SnapPx ? raw.Left - Pad
                    : raw.Left - h.Left <= reach ? h.Left : raw.Left - Pad,
                raw.Top < h.Top - SnapPx ? raw.Top - Pad
                    : raw.Top - h.Top <= reach ? h.Top : raw.Top - Pad,
                raw.Right > h.Right + SnapPx ? raw.Right + Pad
                    : h.Right - raw.Right <= reach ? h.Right : raw.Right + Pad,
                raw.Bottom > h.Bottom + SnapPx ? raw.Bottom + Pad
                    : h.Bottom - raw.Bottom <= reach ? h.Bottom : raw.Bottom + Pad);
        }
        result.Intersect(region);
        return result;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Point32 { public int X, Y; }

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out Point32 point);

    [DllImport("user32.dll")]
    private static extern bool SetCursorPos(int x, int y);

    private static void SendWheel(int delta, bool horizontal)
    {
        var input = new Input
        {
            type = 0,
            mi = new MouseInput { mouseData = unchecked((uint)delta), dwFlags = horizontal ? 0x1000u : 0x0800u },
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<Input>());
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int dx, dy;
        public uint mouseData, dwFlags, time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Input
    {
        public uint type;
        private uint _pad; // x64 INPUT aligns the union at offset 8 (it contains a pointer)
        public MouseInput mi;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint count, Input[] inputs, int size);
}
