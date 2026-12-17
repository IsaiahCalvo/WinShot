using System.Drawing;
using System.Drawing.Imaging;
using System.Windows.Threading;

namespace WinShot.Core;

/// <summary>
/// A cheap check that a warm freeze frame shows the screen as it is now.
///
/// The warm duplication answers in ~10 ms because it hands back the last frame it copied when
/// nothing new has arrived. If Windows stops delivering frames for a screen without saying so,
/// that copy goes stale and the selector freezes over a picture of the past: on Isaiah's
/// laptop panel (2026-11-03) the frozen shot showed an old desktop with no Start menu, while
/// the two external screens were right. Check three rows per reused screen against
/// a single layered GDI capture of the band spanning those rows.
/// </summary>
internal static class FreezeFrameCheck
{
    /// <summary>A channel difference above this is a different picture, not noise.</summary>
    internal const int PixelTolerance = 40;

    /// <summary>Share of sampled pixels that may differ before the frame counts as stale.
    /// High enough that a playing video or a ticking clock does not trip it; a stale frame
    /// of a desktop that has since changed differs across far more of each row.</summary>
    internal const double StaleShare = 0.15;

    /// <summary>The rows sampled on each screen, as fractions of its height.</summary>
    internal static readonly double[] RowFractions = { 0.2, 0.5, 0.8 };

    private const int Step = 4;

    /// <summary>
    /// The first screen whose rows in <paramref name="frame"/> differ from the live rows
    /// <paramref name="readRow"/> returns, or null when every screen matches. The frame covers
    /// <paramref name="frameBounds"/>; screens and rows are in the same physical coordinates.
    /// A screen whose rows cannot be read is skipped rather than called stale.
    /// </summary>
    public static (Rectangle Screen, double Share)? FindStaleScreen(
        Bitmap frame,
        Rectangle frameBounds,
        IEnumerable<Rectangle> screens,
        Func<Rectangle, Bitmap?> readRow)
    {
        // The callback may clone a row from frame itself. Finish that read
        // before locking frame, unlike the native band path below.
        foreach (var screen in screens)
        {
            var visible = Rectangle.Intersect(screen, frameBounds);
            if (visible.Width < Step || visible.Height < 1) continue;
            int sampled = 0, differing = 0;
            foreach (double fraction in RowFractions)
            {
                var row = new Rectangle(visible.Left, RowY(visible, fraction), visible.Width, 1);
                using var live = readRow(row);
                if (live == null) continue;
                row.Width = Math.Min(row.Width, live.Width);
                row.Offset(-frameBounds.X, -frameBounds.Y);
                var current = live.LockBits(new Rectangle(0, 0, row.Width, 1), ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppRgb);
                try
                {
                    var captured = frame.LockBits(row, ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
                    try { Compare(captured.Scan0, current.Scan0, row.Width, ref sampled, ref differing); }
                    finally { frame.UnlockBits(captured); }
                }
                finally { live.UnlockBits(current); }
            }
            if (differing > StaleShare * sampled) return (screen, differing / (double)sampled);
        }
        return null;
    }

    // A screen DC must be released by the same thread that acquired it. Cache
    // only on the selector's dispatcher, with deterministic shutdown cleanup.
    [ThreadStatic] private static CaptureService.ScreenDib? _buffer;
    [ThreadStatic] private static int _height;

    private static void ReleaseBuffer(object? sender, EventArgs args)
    {
        if (sender is Dispatcher dispatcher) dispatcher.ShutdownStarted -= ReleaseBuffer;
        _buffer?.Dispose();
        _buffer = null;
    }

    internal static (Rectangle Screen, double Share)? FindStaleScreen(
        Bitmap frame, Rectangle frameBounds, IReadOnlyList<Rectangle> screens)
    {
        if (screens.Count == 0) return null;
        return CheckBands(frame, frameBounds, screens, null);
    }

    internal static (Rectangle Screen, double Share)? FindStaleBands(
        Bitmap frame, Rectangle frameBounds, IEnumerable<Rectangle> screens,
        Func<Rectangle, (IntPtr Pixels, int Stride)> readBand) =>
        CheckBands(frame, frameBounds, screens, readBand);

    private static (Rectangle Screen, double Share)? CheckBands(
        Bitmap frame, Rectangle frameBounds, IEnumerable<Rectangle> screens,
        Func<Rectangle, (IntPtr Pixels, int Stride)>? readBand)
    {
        var bounds = new Rectangle(frameBounds.Location, frame.Size);
        var clip = Rectangle.Intersect(bounds, frameBounds);
        var format = frame.PixelFormat;
        if (format is not (PixelFormat.Format32bppArgb or PixelFormat.Format32bppRgb))
            format = PixelFormat.Format32bppRgb;
        var data = frame.LockBits(new Rectangle(Point.Empty, bounds.Size), ImageLockMode.ReadOnly, format);
        try
        {
            // Only the native reader owns independent DCs. A supplied reader
            // may reuse one buffer and must finish each comparison in order.
            if (readBand == null && screens is IReadOnlyList<Rectangle> { Count: > 1 } list)
            {
                var results = new double[list.Count];
                Parallel.For(0, list.Count, i => results[i] = Check(list[i]));
                for (int i = 0; i < results.Length; i++)
                    if (results[i] > StaleShare) return (list[i], results[i]);
            }
            else
            {
                foreach (var screen in screens)
                {
                    double share = Check(screen);
                    if (share > StaleShare) return (screen, share);
                }
            }
            return null;
        }
        finally { frame.UnlockBits(data); }

        double Check(Rectangle screen)
        {
            var visible = Rectangle.Intersect(screen, clip);
            if (visible.Width < Step || visible.Height < 1) return 0;
            var band = SampleBand(visible);
            if (readBand != null) return Share(readBand(band));

            var dispatcher = Dispatcher.FromThread(Thread.CurrentThread);
            if (dispatcher == null || dispatcher.HasShutdownStarted)
            {
                using var temp = new CaptureService.ScreenDib(band.Width, band.Height);
                return Share((temp.Read(band, layered: true), temp.Stride));
            }

            if (_buffer == null || _buffer.Stride / 4 < band.Width || _height < band.Height)
            {
                ReleaseBuffer(dispatcher, EventArgs.Empty);
                _buffer = new CaptureService.ScreenDib(band.Width, band.Height);
                _height = band.Height;
                dispatcher.ShutdownStarted += ReleaseBuffer;
            }
            try { return Share((_buffer.Read(band, layered: true), _buffer.Stride)); }
            catch
            {
                ReleaseBuffer(dispatcher, EventArgs.Empty);
                throw;
            }

            double Share((IntPtr Pixels, int Stride) live)
            {
                if (live.Pixels == IntPtr.Zero) return 0;
                int sampled = 0, differing = 0;
                foreach (double fraction in RowFractions)
                {
                    int y = RowY(visible, fraction);
                    var captured = data.Scan0 + (y - bounds.Top) * data.Stride + (visible.Left - bounds.Left) * 4;
                    Compare(captured, live.Pixels + (y - band.Top) * live.Stride,
                        visible.Width, ref sampled, ref differing);
                }
                return differing / (double)sampled;
            }
        }
    }

    private static unsafe void Compare(IntPtr frame, IntPtr live, int width, ref int sampled, ref int differing)
    {
        sampled += (width + Step - 1) / Step;
        for (int x = 0; x < width; x += Step)
        {
            int a = ((int*)frame)[x], b = ((int*)live)[x];
            if (((a ^ b) & 0xffffff) == 0) continue;
            if (Math.Abs((a & 255) - (b & 255)) > PixelTolerance ||
                Math.Abs(((a >> 8) & 255) - ((b >> 8) & 255)) > PixelTolerance ||
                Math.Abs(((a >> 16) & 255) - ((b >> 16) & 255)) > PixelTolerance)
                differing++;
        }
    }

    private static int RowY(Rectangle visible, double fraction) =>
        Math.Min(visible.Top + (int)(visible.Height * fraction), visible.Bottom - 1);

    private static Rectangle SampleBand(Rectangle visible) =>
        Rectangle.FromLTRB(visible.Left, RowY(visible, RowFractions[0]),
            visible.Right, RowY(visible, RowFractions[^1]) + 1);
}
