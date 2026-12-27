using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Core;

/// <summary>
/// Never-activating overlay window with true per-pixel alpha
/// (UpdateLayeredWindow). Subclasses render each frame into a 32bpp ARGB bitmap
/// and call <see cref="Present"/>; the desktop shows through wherever the bitmap
/// is transparent, and anti-aliased edges blend correctly. This replaces the old
/// magenta-TransparencyKey overlays, whose semi-transparent pixels blended with
/// the magenta backdrop into opaque pink — visible in every recording.
/// </summary>
public abstract class AlphaOverlayWindow : WF.Form
{
    protected AlphaOverlayWindow()
    {
        ClientSize = new SD.Size(1, 1);
        FormBorderStyle = WF.FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = WF.FormStartPosition.Manual;
        TopMost = true;
    }

    protected override bool ShowWithoutActivation => true;

    protected virtual bool AcceptsPointerInput => false;

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= WsExLayered | WsExNoActivate | WsExToolWindow;
            if (!AcceptsPointerInput)
                cp.ExStyle |= WsExTransparent;
            return cp;
        }
    }

    /// <summary>
    /// Pushes <paramref name="frame"/> (32bpp ARGB) to the screen with its top-left
    /// at <paramref name="screenTopLeft"/>, resizing/moving the window to match.
    /// </summary>
    protected bool Present(SD.Bitmap frame, SD.Point screenTopLeft)
    {
        if (IsDisposed || !IsHandleCreated)
            return false;
        return PresentFrame(Handle, frame, screenTopLeft);
    }

    internal static bool PresentFrame(IntPtr window, SD.Bitmap frame, SD.Point screenTopLeft)
    {
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memDc = CreateCompatibleDC(screenDc);
        IntPtr hBitmap = IntPtr.Zero;
        IntPtr previous = IntPtr.Zero;
        try
        {
            hBitmap = frame.GetHbitmap(SD.Color.FromArgb(0));
            previous = SelectObject(memDc, hBitmap);
            return PresentNative(window, screenDc, memDc, frame.Size, screenTopLeft);
        }
        finally
        {
            if (previous != IntPtr.Zero)
                SelectObject(memDc, previous);
            if (hBitmap != IntPtr.Zero)
                DeleteObject(hBitmap);
            DeleteDC(memDc);
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    private static bool PresentNative(nint window, nint destinationDc, nint sourceDc, SD.Size frame, SD.Point topLeft, byte opacity = 255)
    {
        var size = new NativeSize(frame.Width, frame.Height);
        var source = new NativePoint(0, 0);
        var destination = new NativePoint(topLeft.X, topLeft.Y);
        var blend = new BlendFunction { BlendOp = AcSrcOver, SourceConstantAlpha = opacity, AlphaFormat = AcSrcAlpha };
        return UpdateLayeredWindow(window, destinationDc, ref destination, ref size, sourceDc,
            ref source, 0, ref blend, UlwAlpha);
    }

    /// <summary>Draws directly into the bitmap selected in the layered window's memory DC.</summary>
    internal sealed class ReusableFrame : IDisposable
    {
        private nint _dc, _dib, _previous;
        private nint _pixels;
        private SD.Bitmap? _bitmap;
        private SD.Graphics? _graphics;

        internal SD.Graphics? Begin(SD.Size size)
        {
            if (_bitmap is null || _bitmap.Width < size.Width || _bitmap.Height < size.Height)
            {
                int width = Math.Max(size.Width, _bitmap?.Width ?? 0);
                int height = Math.Max(size.Height, _bitmap?.Height ?? 0);
                ReleaseBitmap();
                if (_dc == 0)
                    _dc = CreateCompatibleDC(0);
                if (_dc == 0)
                    return null;
                var header = new BitmapInfoHeader
                {
                    Size = (uint)Marshal.SizeOf<BitmapInfoHeader>(),
                    Width = width, Height = -height, Planes = 1, Bits = 32,
                };
                _dib = CreateDIBSection(_dc, ref header, 0, out _pixels, 0, 0);
                if (_dib == 0)
                    return null;
                _previous = SelectObject(_dc, _dib);
                if (_previous == 0 || _previous == -1)
                {
                    ReleaseBitmap();
                    return null;
                }
                try
                {
                    _bitmap = new SD.Bitmap(width, height, width * 4, PixelFormat.Format32bppPArgb, _pixels);
                    _graphics = SD.Graphics.FromImage(_bitmap);
                }
                catch
                {
                    ReleaseBitmap();
                    throw;
                }
            }

            _graphics!.Clear(SD.Color.Transparent);
            return _graphics;
        }

        internal unsafe Span<uint> PixelRow(int y) =>
            new((uint*)_pixels + y * _bitmap!.Width, _bitmap.Width);

        internal unsafe SD.Bitmap Copy(SD.Size size)
        {
            // GDI+ may share scan memory when cloning a bitmap backed by external
            // pixels. Copy the rows so a snapshot can outlive this DIB.
            _graphics!.Flush(SD.Drawing2D.FlushIntention.Sync);
            var copy = new SD.Bitmap(size.Width, size.Height, PixelFormat.Format32bppPArgb);
            var data = copy.LockBits(new SD.Rectangle(SD.Point.Empty, size),
                ImageLockMode.WriteOnly, PixelFormat.Format32bppPArgb);
            try
            {
                for (int y = 0; y < size.Height; y++)
                {
                    var destination = new Span<uint>((byte*)data.Scan0 + y * data.Stride, size.Width);
                    PixelRow(y)[..size.Width].CopyTo(destination);
                }
            }
            finally { copy.UnlockBits(data); }
            return copy;
        }

        internal bool Present(nint window, SD.Size size, SD.Point topLeft, byte opacity = 255)
        {
            if (_graphics is null || _bitmap is null || size.Width > _bitmap.Width || size.Height > _bitmap.Height)
                return false;
            _graphics.Flush(SD.Drawing2D.FlushIntention.Sync);
            return PresentNative(window, 0, _dc, size, topLeft, opacity);
        }

        private void ReleaseBitmap()
        {
            _graphics?.Dispose();
            _graphics = null;
            _bitmap?.Dispose();
            _bitmap = null;
            if (_previous != 0 && _previous != -1)
                SelectObject(_dc, _previous);
            _previous = 0;
            if (_dib != 0)
                DeleteObject(_dib);
            _dib = 0;
        }

        public void Dispose()
        {
            ReleaseBitmap();
            if (_dc != 0)
                DeleteDC(_dc);
            _dc = 0;
        }
    }

    /// <summary>Clears the overlay to fully transparent (nothing on screen).</summary>
    protected void PresentEmpty()
    {
        if (IsDisposed || !IsHandleCreated)
            return;
        using var clear = new SD.Bitmap(1, 1, PixelFormat.Format32bppArgb);
        Present(clear, Location);
    }

    private const int WsExLayered = 0x00080000;
    private const int WsExTransparent = 0x00000020;
    private const int WsExToolWindow = 0x00000080;
    private const int WsExNoActivate = 0x08000000;
    private const byte AcSrcOver = 0x00;
    private const byte AcSrcAlpha = 0x01;
    private const int UlwAlpha = 0x00000002;

    [StructLayout(LayoutKind.Sequential)]
    private struct NativePoint(int x, int y)
    {
        public int X = x;
        public int Y = y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeSize(int width, int height)
    {
        public int Width = width;
        public int Height = height;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct BlendFunction
    {
        public byte BlendOp;
        public byte BlendFlags;
        public byte SourceConstantAlpha;
        public byte AlphaFormat;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfoHeader
    {
        public uint Size;
        public int Width, Height;
        public ushort Planes, Bits;
        public uint Compression, SizeImage;
        public int XPixelsPerMeter, YPixelsPerMeter;
        public uint ColorsUsed, ColorsImportant;
    }

    [DllImport("gdi32.dll")]
    private static extern nint CreateDIBSection(nint dc, ref BitmapInfoHeader info, uint usage,
        out nint bits, nint section, uint offset);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UpdateLayeredWindow(
        IntPtr hwnd,
        IntPtr hdcDst,
        ref NativePoint pptDst,
        ref NativeSize psize,
        IntPtr hdcSrc,
        ref NativePoint pptSrc,
        int crKey,
        ref BlendFunction pblend,
        int dwFlags);

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleDC(IntPtr hDc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr SelectObject(IntPtr hDc, IntPtr hObject);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr hObject);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteDC(IntPtr hDc);
}
