using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using Microsoft.Win32.SafeHandles;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Editor;

/// <summary>Survey uses browser grab/grabbing cursors. WPF needs a native pair per monitor scale.</summary>
internal static class PanCursors
{
    private const int LogicalPx = 32;
    private static readonly Dictionary<(int Scale, bool Closed), Cursor> Cache = [];

    public static Cursor Grab(double scale) => Get(scale, false);
    public static Cursor Grabbing(double scale) => Get(scale, true);

    private static Cursor Get(double scale, bool closed)
    {
        int key = Math.Clamp((int)Math.Round(scale * 100), 100, 400);
        lock (Cache)
        {
            if (Cache.TryGetValue((key, closed), out var cached)) return cached;
            try
            {
                using var hand = BuildHandBitmap(key / 100d, closed);
                // The fingers curl above the grip. Keep the palm fixed during a drag.
                return Cache[(key, closed)] = NativeCursor.Create(hand,
                    (int)Math.Round(17d * hand.Width / LogicalPx),
                    (int)Math.Round(18d * hand.Height / LogicalPx));
            }
            catch (Exception ex)
            {
                Log.Error("Pan cursor could not be built; using the system cursor", ex);
                return Cache[(key, closed)] = closed ? Cursors.SizeAll : Cursors.Hand;
            }
        }
    }

    // One outside contour per pose. Only the short folds inside the hand get a second stroke.
    private const string Open = """
        M12 26 C10 24 9 22 7 20 L4.5 16.6
        C3 14.2 5.4 12.6 7.3 14.2 L10.1 16.8
        L7.6 8.9 C6.8 6.3 10.2 5.2 11.2 7.7 L13.7 13.4
        L13 5.8 C12.8 3.1 16.6 2.9 16.9 5.6 L17.5 12.8
        L18.8 6.9 C19.4 4.3 23 5.1 22.6 7.7 L21.6 14
        L23.8 10.5 C25.2 8.4 28.2 10 27.1 12.4
        L25.1 17.4 C24.4 19.5 25.1 22.1 22.7 25.6
        Q22.2 26.3 21.6 26.4 Q16.5 27.4 12 26 Z
        """;
    private const string Closed = """
        M12 26 C10 24.5 8 22.3 6.7 19.5
        C5.8 17.5 6.4 16.1 8.8 14.8 L9 12.3
        C9.2 9.5 12.3 9.1 13.2 10.8
        C13.9 8.1 17.5 8 18 10.5 C19.1 8.6 22.3 9.3 22.3 11.7
        C23.8 10.4 26.2 11.6 26 14.1 L25.4 19.7
        C25.1 22.2 23.9 24.3 22.5 25.9 Q22 26.4 21 26.5
        Q16.5 27.3 12 26 Z
        """;
    private const string OpenFolds = "M10.1 16.8 Q12 17.9 12.6 20.2";
    private const string ClosedFolds = """
        M13.2 10.8 L13.2 13 M18 10.5 L17.9 13.2 M22.3 11.7 L22 14.2
        M8.8 14.8 C11.2 13.9 15.7 14.2 15.8 16.4
        Q15.9 17.9 12.1 18.5 Q13.4 19.3 13.8 21.1
        """;

    internal static SD.Bitmap BuildHandBitmap(double scale, bool closed)
    {
        int size = WinShot.Recording.RecordingMonitorDpi.Px(LogicalPx, scale);
        var hand = new DrawingVisual
        {
            Effect = new DropShadowEffect
            {
                Color = Colors.Black, Opacity = 0.28, Direction = 270,
                BlurRadius = 2.5, ShadowDepth = 1.1,
            },
        };
        using (var dc = hand.RenderOpen())
        {
            var ink = new SolidColorBrush(Color.FromRgb(31, 34, 38));
            Pen Outline(double width) => new(ink, width)
            {
                LineJoin = PenLineJoin.Round, StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round,
            };
            dc.DrawGeometry(Brushes.White, Outline(1.55), Geometry.Parse(closed ? Closed : Open));
            dc.DrawGeometry(null, Outline(1.25), Geometry.Parse(closed ? ClosedFolds : OpenFolds));
        }
        return NativeCursor.Rasterize(hand, LogicalPx, size);
    }
}

internal static class NativeCursor
{
    // Supersample the vector edges and downsample in premultiplied colour to avoid white fringes.
    internal static SD.Bitmap Rasterize(DrawingVisual drawing, double logicalSize, int size)
    {
        const int samples = 4;
        int extent = size * samples;
        double dpi = 96 * extent / logicalSize;
        var raster = new RenderTargetBitmap(extent, extent, dpi, dpi, PixelFormats.Pbgra32);
        raster.Render(drawing);
        var image = new TransformedBitmap(raster, new ScaleTransform(1d / samples, 1d / samples));
        var bitmap = new SD.Bitmap(size, size, SD.Imaging.PixelFormat.Format32bppPArgb);
        try
        {
            var data = bitmap.LockBits(new SD.Rectangle(0, 0, size, size), SD.Imaging.ImageLockMode.WriteOnly,
                bitmap.PixelFormat);
            try { image.CopyPixels(System.Windows.Int32Rect.Empty, data.Scan0, data.Stride * size, data.Stride); }
            finally { bitmap.UnlockBits(data); }
            return bitmap;
        }
        catch { bitmap.Dispose(); throw; }
    }

    internal static Cursor Create(SD.Bitmap image, int x, int y)
    {
        var info = new IconInfo { X = x, Y = y };
        try
        {
            var data = image.LockBits(new SD.Rectangle(0, 0, image.Width, image.Height),
                SD.Imaging.ImageLockMode.ReadOnly, SD.Imaging.PixelFormat.Format32bppPArgb);
            try { info.Color = CreateBitmap(image.Width, image.Height, 1, 32, data.Scan0); }
            finally { image.UnlockBits(data); }
            if (info.Color == IntPtr.Zero) throw new Win32Exception();
            info.Mask = CreateBitmap(image.Width, image.Height, 1, 1, IntPtr.Zero);
            if (info.Mask == IntPtr.Zero) throw new Win32Exception();
            IntPtr cursor = CreateIconIndirect(ref info);
            if (cursor == IntPtr.Zero) throw new Win32Exception();
            var handle = new CursorHandle(cursor);
            try { return CursorInteropHelper.Create(handle); }
            catch { handle.Dispose(); throw; }
        }
        finally
        {
            // CreateIconIndirect copies both bitmaps. WPF retains only the cursor.
            if (info.Color != IntPtr.Zero) DeleteObject(info.Color);
            if (info.Mask != IntPtr.Zero) DeleteObject(info.Mask);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo
    {
        public int IsIcon, X, Y;
        public IntPtr Mask, Color;
    }

    private sealed class CursorHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        internal CursorHandle(IntPtr cursor) : base(true) => SetHandle(cursor);
        protected override bool ReleaseHandle() => DestroyCursor(handle);
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr CreateIconIndirect(ref IconInfo info);
    [DllImport("user32.dll")]
    private static extern bool DestroyCursor(IntPtr cursor);
    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateBitmap(int width, int height, int planes, int bitsPerPixel, IntPtr pixels);
    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr bitmap);
}
