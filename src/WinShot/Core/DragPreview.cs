using System.ComponentModel;
using System.Drawing.Imaging;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using PixelFormat = System.Drawing.Imaging.PixelFormat;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using SD = System.Drawing;

namespace WinShot.Core;

/// <summary>A click-through native thumbnail painted before OLE enters its modal loop.</summary>
internal sealed class DragPreview : IDisposable
{
    private const int MaxEdge = 180;
    private const int ExStyle = 0x80000 | 0x20 | 0x8 | 0x08000000 | 0x80; // layered, transparent, topmost, noactivate, tool
    private const uint Popup = 0x80000000;
    private const uint NoSize = 1, NoZOrder = 4, NoActivate = 16, ShowWindowFlag = 64, NoOwnerZOrder = 0x200;
    private readonly AlphaOverlayWindow.ReusableFrame _frame = new();
    private const uint AsyncWindowPos = 0x4000;
    private SD.Size _size;
    private SD.Bitmap? _shadow;
    private int _shadowRadius;
    private SD.Rectangle _monitorBounds;
    private SD.Rectangle _workArea;
    private bool _visible;
    private SD.Point _last;
    internal nint Handle { get; private set; }

    public DragPreview()
    {
        Handle = CreateWindowEx(ExStyle, "STATIC", null, Popup, 0, 0, 1, 1, 0, 0, 0, 0);
        if (Handle == 0) throw new Win32Exception();
    }

    /// <summary>
    /// Opaque, pre-scaled, frozen thumbnail of <paramref name="image"/>, ready to hand to
    /// <see cref="Show"/>. Cheap enough to build on mouse-down, before a drag is certain.
    /// </summary>
    public static BitmapSource CreateThumbnail(SD.Bitmap image, double dpiScale)
    {
        int max = MaxEdgePixels(dpiScale);
        double scale = Math.Min(1.0, (double)max / Math.Max(image.Width, image.Height));
        int w = Math.Max(1, (int)Math.Round(image.Width * scale));
        int h = Math.Max(1, (int)Math.Round(image.Height * scale));

        using var thumb = new SD.Bitmap(w, h, SD.Imaging.PixelFormat.Format32bppArgb);
        using (var g = SD.Graphics.FromImage(thumb))
        {
            g.InterpolationMode = SD.Drawing2D.InterpolationMode.HighQualityBicubic;
            // Flatten transparent pixels onto white before applying the window tint.
            g.Clear(SD.Color.White);
            g.DrawImage(image, new SD.Rectangle(0, 0, w, h));
        }

        var source = CaptureService.ToBitmapSource(thumb);
        source.Freeze();
        return source;
    }

    /// <summary>Longest edge in physical pixels, also used by History during decode.</summary>
    public static int MaxEdgePixels(double dpiScale) =>
        Math.Max(1, (int)Math.Round(MaxEdge * (dpiScale > 0 ? dpiScale : 1.0)));

    /// <summary>Cap both portrait and landscape thumbnails without upscaling.</summary>
    public static BitmapSource? Fit(ImageSource? source, double dpiScale)
    {
        if (source is not BitmapSource bitmap || bitmap.PixelWidth <= 0 || bitmap.PixelHeight <= 0)
            return null;

        int max = MaxEdgePixels(dpiScale);
        double scale = (double)max / Math.Max(bitmap.PixelWidth, bitmap.PixelHeight);
        if (scale >= 1d)
            return bitmap;

        var scaled = new TransformedBitmap(bitmap, new ScaleTransform(scale, scale));
        scaled.Freeze();
        return scaled;
    }

    public void Show(BitmapSource thumbnail, double dpiScale)
    {
        if (Handle == 0 || Fit(thumbnail, dpiScale) is not { } source) return;
        if (source.Format != PixelFormats.Pbgra32)
            source = new FormatConvertedBitmap(source, PixelFormats.Pbgra32, null, 0);
        using var bitmap = new SD.Bitmap(source.PixelWidth, source.PixelHeight, SD.Imaging.PixelFormat.Format32bppPArgb);
        var bits = bitmap.LockBits(new SD.Rectangle(SD.Point.Empty, bitmap.Size),
            ImageLockMode.WriteOnly, bitmap.PixelFormat);
        try { source.CopyPixels(System.Windows.Int32Rect.Empty, bits.Scan0, bits.Stride * bits.Height, bits.Stride); }
        finally { bitmap.UnlockBits(bits); }
        Show(bitmap, dpiScale);
    }

    public void Show(SD.Bitmap thumbnail, double dpiScale)
    {
        if (Handle == 0) return;
        Prepare(thumbnail, dpiScale);
        ShowPrepared();
    }

    internal void Prepare(SD.Bitmap thumbnail, double dpiScale)
    {
        // UpdateLayeredWindow paints a hidden popup. Only ShowPrepared makes it
        // visible, in the same SetWindowPos call that places it under the cursor.
        Hide();
        _monitorBounds = SD.Rectangle.Empty;
        double scale = Math.Min(1, (double)MaxEdgePixels(dpiScale) / Math.Max(thumbnail.Width, thumbnail.Height));
        var size = new SD.Size(Math.Max(1, (int)Math.Round(thumbnail.Width * scale)),
                               Math.Max(1, (int)Math.Round(thumbnail.Height * scale)));
        var g = _frame.Begin(size) ?? throw new Win32Exception();
        int pad = Math.Min(4, Math.Min(size.Width, size.Height) / 8);
        int radius = (int)Math.Round(7 * dpiScale);
        g.SmoothingMode = SD.Drawing2D.SmoothingMode.AntiAlias;
        g.PixelOffsetMode = SD.Drawing2D.PixelOffsetMode.Half;
        var bounds = new SD.Rectangle(SD.Point.Empty, size);
        // The card often replaces its first preview with a sharper one at
        // the same size. Only the image changes between those two paints.
        if (pad > 0)
        {
            if (_shadow is null || _shadow.Size != size || _shadowRadius != radius)
            {
                _shadow?.Dispose();
                _shadow = null;
                _shadow = CreateShadow(size, radius, pad);
                _shadowRadius = radius;
            }
            g.DrawImageUnscaled(_shadow, 0, 0);
            bounds.Inflate(-pad, -pad);
        }

        using var shape = GdiPaths.RoundedRect(bounds, radius);
        // Apply the tint as part of the bilinear pass. GDI+ color matrices
        // would process the full source even for this small destination.
        using var scaled = new SD.Bitmap(bounds.Width, bounds.Height, SD.Imaging.PixelFormat.Format32bppPArgb);
        var format = thumbnail.PixelFormat;
        if (format is not (SD.Imaging.PixelFormat.Format32bppRgb or SD.Imaging.PixelFormat.Format32bppPArgb))
            format = SD.Imaging.PixelFormat.Format32bppArgb;
        var input = thumbnail.LockBits(new SD.Rectangle(SD.Point.Empty, thumbnail.Size), ImageLockMode.ReadOnly, format);
        try
        {
            var output = scaled.LockBits(new SD.Rectangle(SD.Point.Empty, scaled.Size), ImageLockMode.WriteOnly, scaled.PixelFormat);
            try { BitmapRows.ScalePreview(input, output, 0, 0, input.Width, input.Height, opacity: 220); }
            finally { scaled.UnlockBits(output); }
        }
        finally { thumbnail.UnlockBits(input); }
        g.SetClip(shape);
        try { g.DrawImageUnscaled(scaled, bounds.Location); }
        finally { g.ResetClip(); }
        using var border = new SD.Pen(SD.Color.FromArgb(215, SD.Color.White));
        g.DrawPath(border, shape);

        if (!_frame.Present(Handle, size, _last))
            throw new Win32Exception();
        _size = size;
    }

    private static SD.Bitmap CreateShadow(SD.Size size, int radius, int pad)
    {
        var bitmap = new SD.Bitmap(size.Width, size.Height, PixelFormat.Format32bppPArgb);
        try
        {
            using var g = SD.Graphics.FromImage(bitmap);
            g.SmoothingMode = SD.Drawing2D.SmoothingMode.AntiAlias;
            g.PixelOffsetMode = SD.Drawing2D.PixelOffsetMode.Half;
            using var shadow = new SD.SolidBrush(SD.Color.Black);
            for (int i = 0; i < pad; i++)
            {
                shadow.Color = SD.Color.FromArgb(8 + i * 6, SD.Color.Black);
                var bounds = new SD.Rectangle(i, i, size.Width - 2 * i, size.Height - 2 * i);
                using var ring = GdiPaths.RoundedRect(bounds, radius + pad - i);
                g.FillPath(shadow, ring);
            }
            return bitmap;
        }
        catch
        {
            bitmap.Dispose();
            throw;
        }
    }

    internal void ShowPrepared(SD.Point? mousePosition = null)
    {
        if (Handle == 0) return;
        var cursor = PositionForCursor(mousePosition ?? CursorPosition());
        if (!SetWindowPos(Handle, -1, cursor.X, cursor.Y, 0, 0, NoSize | NoActivate | NoOwnerZOrder | ShowWindowFlag))
            throw new Win32Exception();
        _visible = true;
        _last = cursor;
    }

    public void MoveToCursor()
    {
        if (_visible) MoveTo(CursorPosition());
    }

    private static SD.Point CursorPosition()
    {
        if (GetCursorPos(out var cursor)) return cursor;
        // Windows can deny live cursor access when the input desktop changes.
        // The last dispatched mouse message still carries signed screen coordinates.
        return new SD.Point(GetMessagePos());
    }

    internal SD.Point PositionForCursor(SD.Point cursor)
    {
        // Stay on the pointer's monitor, including monitors with negative origins.
        // Cache the work area so normal moves only do arithmetic and SetWindowPos.
        if (!_monitorBounds.Contains(cursor))
        {
            var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
            if (GetMonitorInfoW(MonitorFromPoint(cursor, 2 /* MONITOR_DEFAULTTONEAREST */), ref info))
            {
                _monitorBounds = info.Monitor.Bounds;
                _workArea = info.Work.Bounds;
            }
        }
        if (_workArea.IsEmpty) return _last;
        return new SD.Point(
            Math.Clamp(cursor.X - _size.Width / 2, _workArea.Left, Math.Max(_workArea.Left, _workArea.Right - _size.Width)),
            Math.Clamp(cursor.Y - _size.Height / 2, _workArea.Top, Math.Max(_workArea.Top, _workArea.Bottom - _size.Height)));
    }

    internal void MoveTo(SD.Point cursor)
    {
        if (!_visible) return;
        var position = PositionForCursor(cursor);
        if (position != _last && SetWindowPos(Handle, 0, position.X, position.Y, 0, 0,
            NoSize | NoActivate | NoZOrder | AsyncWindowPos))
            _last = position;
    }

    public void Hide()
    {
        if (!_visible) return;
        ShowWindow(Handle, 0);
        _visible = false;
    }

    public void Dispose()
    {
        if (Handle == 0) return;
        _visible = false;
        DestroyWindow(Handle);
        Handle = 0;
        _shadow?.Dispose();
        _frame.Dispose();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect
    {
        public int Left, Top, Right, Bottom;
        public readonly SD.Rectangle Bounds => SD.Rectangle.FromLTRB(Left, Top, Right, Bottom);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo
    {
        public int Size;
        public NativeRect Monitor, Work;
        public uint Flags;
    }

    [DllImport("user32.dll")]
    private static extern nint MonitorFromPoint(SD.Point point, uint flags);

    [DllImport("user32.dll")]
    private static extern bool GetMonitorInfoW(nint monitor, ref MonitorInfo info);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint CreateWindowEx(int exStyle, string className, string? name, uint style,
        int x, int y, int width, int height, nint parent, nint menu, nint instance, nint param);

    [DllImport("user32.dll")]
    private static extern bool DestroyWindow(nint handle);

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out SD.Point point);

    [DllImport("user32.dll")]
    private static extern int GetMessagePos();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(nint handle, nint insertAfter, int x, int y, int cx, int cy, uint flags);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(nint handle, int command);
}

// Use only while the caller holds a 32-bit lock. Scan0 is the logical first
// row even for bottom-up images with a negative stride.
internal static class BitmapRows
{
    internal static unsafe Span<byte> Get(BitmapData data, int y)
    {
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual((uint)y, (uint)data.Height);
        return new Span<byte>((byte*)data.Scan0 + (nint)y * data.Stride, checked(data.Width * 4));
    }

    // Sample only the pixels touched by the card, even for a full desktop.
    // Interpolate premultiplied channels in pairs to keep transparent edges clean.
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    internal static void ScalePreview(BitmapData source, BitmapData target, float left, float top, float width, float height, uint opacity = 256)
    {
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static uint Premultiply(uint pixel, PixelFormat format)
        {
            if (format == PixelFormat.Format32bppRgb) return pixel | 0xff000000;
            if (pixel >= 0xff000000) return pixel;
            uint alpha = pixel >> 24;
            uint rb = (pixel & 0xff00ff) * alpha + 0x800080;
            uint green = ((pixel >> 8) & 255) * alpha + 128;
            return (pixel & 0xff000000) | (((rb + ((rb >> 8) & 0xff00ff)) >> 8) & 0xff00ff)
                | ((green + (green >> 8)) & 0xff00);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static uint Blend(uint a, uint b, uint weight)
        {
            const uint mask = 0xff00ff;
            uint rb = (a & mask) * (256 - weight) + (b & mask) * weight + 0x800080;
            uint ga = ((a >> 8) & mask) * (256 - weight) + ((b >> 8) & mask) * weight + 0x800080;
            return ((rb >> 8) & mask) | (ga & 0xff00ff00);
        }

        int w = target.Width, h = target.Height;
        Span<(int, int, uint)> columns = w <= 1024 ? stackalloc (int, int, uint)[w] : new (int, int, uint)[w];
        for (int x = 0; x < w; x++)
        {
            float sx = Math.Clamp(left + (x + 0.5f) * width / w - 0.5f, 0, source.Width - 1);
            columns[x] = ((int)sx, Math.Min((int)sx + 1, source.Width - 1), (uint)((sx - (int)sx) * 256));
        }
        var format = source.PixelFormat;
        for (int y = 0; y < h; y++)
        {
            float sy = Math.Clamp(top + (y + 0.5f) * height / h - 0.5f, 0, source.Height - 1);
            uint wy = (uint)((sy - (int)sy) * 256);
            var a = MemoryMarshal.Cast<byte, uint>(BitmapRows.Get(source, (int)sy));
            var b = MemoryMarshal.Cast<byte, uint>(BitmapRows.Get(source, Math.Min((int)sy + 1, source.Height - 1)));
            var row = MemoryMarshal.Cast<byte, uint>(BitmapRows.Get(target, y));
            for (int x = 0; x < w; x++)
            {
                var (i, j, wx) = columns[x];
                uint pixel = format == PixelFormat.Format32bppPArgb
                    ? Blend(Blend(a[i], a[j], wx), Blend(b[i], b[j], wx), wy)
                    : Blend(Blend(Premultiply(a[i], format), Premultiply(a[j], format), wx),
                        Blend(Premultiply(b[i], format), Premultiply(b[j], format), wx), wy);
                row[x] = opacity == 256 ? pixel : Blend(0, pixel, opacity);
            }
        }
    }
}
