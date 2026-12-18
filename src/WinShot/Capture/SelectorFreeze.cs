using System.Drawing.Imaging;
using System.Numerics;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Scrolling;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

internal enum SelectorEntry
{
    FrozenReady,
    TransparentUntilFrozen,
    LiveTranslucent,
}

/// <summary>
/// Paints every capture surface while transparent, then fades in all monitors together.
/// Raising the alpha before paint can expose a stale or empty buffer on a reused window.
/// </summary>
internal static class SelectorFreeze
{
    public const byte TransparentAlpha = 0;
    public const byte FrozenAlpha = 255;

    /// <summary>
    /// Keep keyboard focus on an open menu until the frame arrives. A stalled grab must
    /// eventually give the selector focus so the user can cancel.
    /// </summary>
    public const int HoldFocusMaxMs = 400;

    public const int FadeDurationMs = 90;

    public static SelectorEntry ChooseEntry(bool freezeScreen, bool frozenInHand)
    {
        if (!freezeScreen)
            return SelectorEntry.LiveTranslucent;
        return frozenInHand ? SelectorEntry.FrozenReady : SelectorEntry.TransparentUntilFrozen;
    }

    /// <summary>A soft start and end keep the first and last visible steps small.</summary>
    public static byte FadeAlpha(double progress, byte targetAlpha) =>
        (byte)Math.Round(Motion.EaseInOutSine(progress) * targetAlpha);

    public static SD.Bitmap? TryGrabBeforeShow(bool freezeScreen) =>
        freezeScreen ? WarmGrab() : null;

    // Test seams for a ready frame and a delayed frame.
    internal static Func<SD.Bitmap?> WarmGrab = CaptureService.TryCaptureFreezeFrameWarm;
    internal static Func<GpuDesktopSnapshot?> GpuGrab = DesktopDuplicationCapture.CaptureGpuSnapshot;

    internal static GpuDesktopSnapshot? TryGpuGrab(bool freezeScreen) =>
        freezeScreen && WarmGrab == CaptureService.TryCaptureFreezeFrameWarm ? GpuGrab() : null;
    internal static Func<SD.Bitmap> DeferredGrab = CaptureService.CaptureFreezeFrame;

    public static bool HoldsFocusUntilFrozen(SelectorEntry entry) =>
        entry == SelectorEntry.TransparentUntilFrozen;

    // Compile the vector loop at idle, outside the first hotkey.
    internal static void WarmDimmer()
    {
        _ = Task.Run(() =>
        {
            try
            {
                using var frame = new SD.Bitmap(512, 128, PixelFormat.Format32bppRgb);
                using var slice = DimSlice(frame, new SD.Rectangle(SD.Point.Empty, frame.Size));
                GpuSelectorSurface.WarmShaders();
            }
            catch (Exception ex) { Log.Error("Could not prewarm selector dimming", ex); }
        });
    }

    // Read each source pixel once. Never share a GDI+ Bitmap between workers:
    // LockBits and UnlockBits stay on the caller, workers only see disjoint rows.
    internal static SD.Bitmap DimSlice(SD.Bitmap frame, SD.Rectangle source)
    {
        int stride = checked(source.Width * 4);
        // A private pinned buffer lets the workers write the final bitmap directly.
        // All pixels are overwritten, so no need to clear a 33 MB image beforehand.
        var pixels = GC.AllocateUninitializedArray<byte>(checked(stride * source.Height), pinned: true);
        var format = SD.Image.IsAlphaPixelFormat(frame.PixelFormat)
            ? PixelFormat.Format32bppPArgb : PixelFormat.Format32bppRgb;
        var full = new SD.Rectangle(SD.Point.Empty, frame.Size);
        if (!full.Contains(source))
            throw new ArgumentOutOfRangeException(nameof(source));
        // A converted lock allocates and converts every requested pixel. Limit it
        // to this monitor. A native RGB lock can expose the original frame directly.
        var region = frame.PixelFormat == format ? full : source;
        var input = frame.LockBits(region, ImageLockMode.ReadOnly, format);
        try
        {
            void Rows(int start, int end)
            {
                for (int y = start; y < end; y++)
                {
                    var row = BitmapRows.Get(input, y + source.Y - region.Y);
                    DimRow(row.Slice((source.X - region.X) * 4, stride), pixels.AsSpan(y * stride, stride));
                }
            }

            if (pixels.Length < 256 * 1024)
                Rows(0, source.Height);
            else
                Parallel.For(0, (source.Height + 63) / 64,
                    i => Rows(i * 64, Math.Min(source.Height, (i + 1) * 64)));
        }
        finally { frame.UnlockBits(input); }

        // Bitmap borrows the address. Keep the pinned array alive for exactly as
        // long as this private cache entry can be painted.
        return new SD.Bitmap(source.Width, source.Height, stride, PixelFormat.Format32bppRgb,
            Marshal.UnsafeAddrOfPinnedArrayElement(pixels, 0)) { Tag = pixels };
    }

    private static void DimRow(ReadOnlySpan<byte> row, Span<byte> output)
    {
        const int factor = 255 - SelectorChrome.LiveAlpha;
        static Vector<ushort> Scale(Vector<ushort> channels)
        {
            // Exact rounded division by 255 for the product of two bytes.
            var n = channels * new Vector<ushort>(factor) + new Vector<ushort>(128);
            return (n + (n >> 8)) >> 8;
        }

        int i = 0;
        for (; i <= row.Length - Vector<byte>.Count; i += Vector<byte>.Count)
        {
            Vector.Widen(new Vector<byte>(row[i..]), out var lo, out var hi);
            Vector.Narrow(Scale(lo), Scale(hi)).CopyTo(output[i..]);
        }
        for (; i < row.Length; i++)
            output[i] = (byte)((row[i] * factor + 127) / 255);
    }

    public static void Unpark(WF.Form coordinator, IEnumerable<WF.Form> panes)
    {
        SelectorSurfaces.Unpark(coordinator, TransparentAlpha);
        foreach (var pane in panes)
            SelectorSurfaces.Unpark(pane, TransparentAlpha);
    }

    public static IDisposable? FadeIn(WF.Form coordinator, IReadOnlyList<WF.Form> panes, byte targetAlpha, Action<byte>? afterAlpha = null)
    {
        var surfaces = new List<WF.Form>(panes.Count + 1);
        if (!coordinator.IsDisposed && coordinator.IsHandleCreated)
            surfaces.Add(coordinator);
        foreach (var pane in panes)
        {
            if (!pane.IsDisposed && pane.IsHandleCreated)
                surfaces.Add(pane);
        }

        // Finish the full repaint before the shared clock starts. Each frame can then change
        // native opacity without rebuilding a window or repainting its background.
        foreach (var surface in surfaces)
        {
            surface.Invalidate();
            surface.Update();
        }

        byte previousAlpha = TransparentAlpha;
        return Motion.Run(
            FadeDurationMs,
            Motion.Linear,
            progress =>
            {
                // A delayed first tick must still show the start of the fade.
                byte alpha = targetAlpha == 0 ? TransparentAlpha : Math.Max((byte)1, FadeAlpha(progress, targetAlpha));
                if (alpha == previousAlpha)
                    return;
                previousAlpha = alpha;
                foreach (var surface in surfaces)
                {
                    if (!surface.IsDisposed && surface.IsHandleCreated)
                        CaptureExclusion.SetLayeredAlpha(surface.Handle, alpha);
                }
                afterAlpha?.Invoke(alpha);
            },
            startOnFirstFrame: true);
    }
}
