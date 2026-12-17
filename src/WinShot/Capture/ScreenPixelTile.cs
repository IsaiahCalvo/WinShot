using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

namespace WinShot.Capture;

/// <summary>Reusable screen readback for the picker. Confirmation always reads the live pixel.</summary>
internal sealed class ScreenPixelTile : IDisposable
{
    private const int Edge = 128;
    private const int Stride = Edge * sizeof(int);
    private const int SourceCopyWithLayers = 0x40CC0020;
    private IntPtr _screen;
    private IntPtr _memory;
    private IntPtr _dib;
    private IntPtr _previous;
    private IntPtr _pixels;
    private long _sampledAt;

    internal Rectangle Bounds { get; private set; }
    internal Bitmap? Bitmap { get; private set; }

    internal bool Prepare()
    {
        if (Bitmap is not null)
            return true;
        _screen = GetDC(IntPtr.Zero);
        if (_screen != IntPtr.Zero)
            _memory = CreateCompatibleDC(_screen);
        if (_memory != IntPtr.Zero)
        {
            var header = new BitmapHeader { Size = 40, Width = Edge, Height = -Edge, Planes = 1, Bits = 32 };
            _dib = CreateDIBSection(_memory, ref header, 0, out _pixels, IntPtr.Zero, 0);
        }
        if (_dib != IntPtr.Zero)
        {
            _previous = SelectObject(_memory, _dib);
            Bitmap = new Bitmap(Edge, Edge, Stride, PixelFormat.Format32bppRgb, _pixels);
            return true;
        }
        Dispose();
        return false;
    }

    internal static Rectangle TileBounds(Rectangle monitor, Point point)
    {
        int width = Math.Min(Edge, monitor.Width);
        int height = Math.Min(Edge, monitor.Height);
        return new Rectangle(Math.Clamp(point.X - width / 2, monitor.Left, monitor.Right - width),
            Math.Clamp(point.Y - height / 2, monitor.Top, monitor.Bottom - height), width, height);
    }

    internal Color? Sample(Point point, Rectangle monitor, int radius)
    {
        if (Bitmap is null || !monitor.Contains(point))
            return null;
        // Most pointer moves only need the center pixel. Avoid constructing
        // and clipping a zoom rectangle for an already valid tile.
        var bounds = Bounds;
        long now = Environment.TickCount64;
        if (radius == 0 && bounds.Contains(point) && monitor.Contains(bounds) && now - _sampledAt < 70)
            return ReadColor((point.Y - bounds.Y) * Stride + (point.X - bounds.X) * sizeof(int));
        var target = Rectangle.Intersect(monitor, new Rectangle(point.X - radius, point.Y - radius,
            radius * 2 + 1, radius * 2 + 1));
        if (!Bounds.Contains(target) || !monitor.Contains(Bounds) || now - _sampledAt >= 70)
        {
            Bounds = Rectangle.Empty;
            var tile = TileBounds(monitor, point);
            if (!Read(tile))
                return null;
            Bounds = tile;
            _sampledAt = Environment.TickCount64;
        }
        return ReadColor((point.Y - Bounds.Y) * Stride + (point.X - Bounds.X) * sizeof(int));
    }

    internal Color? Confirm(Point point)
    {
        Bounds = Rectangle.Empty;
        return Bitmap is not null && Read(new Rectangle(point, new Size(1, 1))) ? ReadColor(0) : null;
    }

    internal Color? FirstPixel(Point point)
    {
        if (_screen == IntPtr.Zero)
            return null;
        uint sampled = GetPixel(_screen, point.X, point.Y);
        return sampled == uint.MaxValue ? Confirm(point) : Color.FromArgb((int)(sampled & 255),
            (int)((sampled >> 8) & 255), (int)((sampled >> 16) & 255));
    }

    internal void Reset() => Bounds = Rectangle.Empty;

    private bool Read(Rectangle area) => BitBlt(_memory, 0, 0, area.Width, area.Height,
        _screen, area.X, area.Y, SourceCopyWithLayers) && GdiFlush();

    private unsafe Color ReadColor(int offset) =>
        Color.FromArgb(*(int*)((byte*)_pixels + offset) | unchecked((int)0xff000000));

    public void Dispose()
    {
        Bitmap?.Dispose();
        Bitmap = null;
        Bounds = Rectangle.Empty;
        if (_previous != IntPtr.Zero) SelectObject(_memory, _previous);
        if (_dib != IntPtr.Zero) DeleteObject(_dib);
        if (_memory != IntPtr.Zero) DeleteDC(_memory);
        if (_screen != IntPtr.Zero) ReleaseDC(IntPtr.Zero, _screen);
        _screen = _memory = _dib = _previous = _pixels = IntPtr.Zero;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapHeader
    {
        public uint Size;
        public int Width, Height;
        public ushort Planes, Bits;
        public uint Compression, ImageSize;
        public int XPels, YPels;
        public uint ColorsUsed, ImportantColors;
    }

    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr window);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr window, IntPtr dc);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateDIBSection(IntPtr dc, ref BitmapHeader header,
        uint colorUse, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("gdi32.dll")] private static extern IntPtr SelectObject(IntPtr dc, IntPtr value);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr value);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] private static extern bool GdiFlush();
    [DllImport("gdi32.dll")] private static extern uint GetPixel(IntPtr dc, int x, int y);
    [DllImport("gdi32.dll")] private static extern bool BitBlt(IntPtr dest, int x, int y, int width, int height,
        IntPtr source, int sourceX, int sourceY, int operation);
}
