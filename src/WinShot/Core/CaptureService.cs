using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Buffers;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using WpfPixelFormats = System.Windows.Media.PixelFormats;

namespace WinShot.Core;

public static class CaptureService
{
    private static readonly object BitmapSourceWorkerGate = new();
    private static readonly SemaphoreSlim ClipboardGate = new(1, 1);
    private static BlockingCollection<BitmapSourceWorkItem>? _bitmapSourceWork;

    /// <summary>Bounds of all monitors combined, in physical screen pixels.</summary>
    public static Rectangle VirtualScreen => System.Windows.Forms.SystemInformation.VirtualScreen;

    public static Bitmap CaptureVirtualDesktop()
    {
        var total = Stopwatch.StartNew();
        long duplicationMs = 0;
        long wgcMs = 0;
        long bitBltMs = 0;
        Rectangle screenRect = VirtualScreen;
        if (ShouldUseFastScreenCapture(screenRect))
        {
            var step = Stopwatch.StartNew();
            bool captured = WindowsGraphicsCaptureCapture.TryCaptureRegion(screenRect, out Bitmap? wgcCapture);
            wgcMs = step.ElapsedMilliseconds;
            if (captured)
                return wgcCapture!;
        }

        if (ShouldUseDesktopDuplication(screenRect))
        {
            var step = Stopwatch.StartNew();
            bool captured = DesktopDuplicationCapture.TryCaptureRegion(screenRect, out Bitmap? desktopDuplicationCapture);
            duplicationMs = step.ElapsedMilliseconds;
            if (captured)
                return desktopDuplicationCapture!;
        }

        try
        {
            var copy = Stopwatch.StartNew();
            Bitmap bitmap = CaptureScreenRegionWithBitBlt(screenRect, includeLayeredWindows: false);
            bitBltMs = copy.ElapsedMilliseconds;
            if (total.ElapsedMilliseconds > 50)
            {
                Log.Info(
                    "Perf virtual desktop capture breakdown: " +
                    $"wgc={wgcMs} duplication={duplicationMs} rent=0 bitblt={bitBltMs} " +
                    $"total={total.ElapsedMilliseconds} ms size={screenRect.Width}x{screenRect.Height}");
            }
            return bitmap;
        }
        catch (Exception ex)
        {
            Log.Error("BitBlt virtual desktop capture failed; falling back to CopyFromScreen", ex);
            return CaptureScreenRegionWithGraphics(screenRect);
        }
    }

    /// <summary>
    /// Tries to get a freeze frame from an already open duplication device. A ready frame
    /// lets the selector start its entrance without scheduling another grab.
    /// </summary>
    public static Bitmap? TryCaptureFreezeFrameWarm()
    {
        var sw = Stopwatch.StartNew();
        Rectangle screenRect = VirtualScreen;
        var reusedScreens = new List<Rectangle>();
        if (!ShouldUseDesktopDuplication(screenRect) ||
            !DesktopDuplicationCapture.TryCaptureWarm(screenRect, out Bitmap? warm, reusedScreens))
        {
            Log.Info($"Perf freeze source: warm=miss ({sw.ElapsedMilliseconds} ms) — opening deferred");
            return null;
        }

        long grabMs = sw.ElapsedMilliseconds;
        (Rectangle Screen, double Share)? stale = null;
        try
        {
            if (reusedScreens.Count != 0)
                stale = FreezeFrameCheck.FindStaleScreen(warm!, screenRect, reusedScreens);
        }
        catch (Exception ex)
        {
            // The check is a guard, not the capture: if it cannot run, trust the frame.
            Log.Error("Could not check the warm freeze frame (non-fatal)", ex);
        }

        if (stale is { } found)
        {
            Log.Info(
                $"Perf freeze source: warm=stale screen={found.Screen} differs={found.Share:P0} " +
                $"({sw.ElapsedMilliseconds} ms) — rebuilding duplication, opening deferred");
            warm!.Dispose();
            // The gate was released a moment ago, so this rarely waits; the deferred grab
            // that follows must not find the stale device again.
            DesktopDuplicationCapture.Rebuild(screenRect, waitMs: 50);
            return null;
        }

        Log.Info(
            $"Perf freeze source: warm=dxgi {grabMs} ms check={sw.ElapsedMilliseconds - grabMs} ms screensChecked={reusedScreens.Count} " +
            $"size={screenRect.Width}x{screenRect.Height}");
        return warm;
    }

    internal static Bitmap? TryCaptureFreshColorFrame(Rectangle bounds)
    {
        try
        {
            // The eyedropper needs the exact pixel, including small changes between the rows
            // checked by the warm freeze path. Read the live desktop once before any picker
            // windows appear, including menus and other layered surfaces.
            return CaptureScreenRegionWithBitBlt(bounds, includeLayeredWindows: true);
        }
        catch (Win32Exception ex)
        {
            Log.Info($"Color picker live capture unavailable; opening deferred: {ex.Message}");
            return null;
        }
    }

    /// <summary>
    /// The selector's freeze source when the warm grab missed. Deliberately NOT
    /// <see cref="CaptureVirtualDesktop"/>'s order: that tries Windows Graphics Capture first,
    /// and WGC's device is torn down after every capture on purpose — a live session draws
    /// Windows' yellow capture border and does idle GPU work — so every freeze paid 100-460 ms
    /// of setup for a frame nobody could reuse. Desktop Duplication draws no border, so its
    /// device is allowed to stay warm, which is what makes the warm path above possible at all.
    ///
    /// Measured on this 3847x2291 three-monitor desktop (tools\bench-capture):
    /// duplication warm 12-14 ms, duplication cold 155 ms, GDI BitBlt 83-87 ms, WGC 374 ms.
    /// </summary>
    public static Bitmap CaptureFreezeFrame()
    {
        var total = Stopwatch.StartNew();
        Rectangle screenRect = VirtualScreen;
        long duplicationMs = 0;
        if (ShouldUseDesktopDuplication(screenRect))
        {
            var step = Stopwatch.StartNew();
            bool captured = DesktopDuplicationCapture.TryCaptureRegion(screenRect, out Bitmap? duplicated);
            duplicationMs = step.ElapsedMilliseconds;
            if (captured)
            {
                Log.Info($"Perf freeze source: deferred=dxgi {duplicationMs} ms size={screenRect.Width}x{screenRect.Height}");
                return duplicated!;
            }
        }

        try
        {
            var blit = Stopwatch.StartNew();
            // Layered windows included: menus, tooltips and the Start menu's shadow are
            // layered, and the selector asked for this frame to keep them. Its own surfaces
            // are layered too, but sit at alpha 0 until this frame lands, so they add nothing.
            Bitmap bitmap = CaptureScreenRegionWithBitBlt(screenRect, includeLayeredWindows: true);
            Log.Info(
                $"Perf freeze source: deferred=bitblt {blit.ElapsedMilliseconds} ms " +
                $"(dxgi={duplicationMs} total={total.ElapsedMilliseconds}) size={screenRect.Width}x{screenRect.Height}");
            return bitmap;
        }
        catch (Exception ex)
        {
            Log.Error("BitBlt freeze capture failed; falling back to CopyFromScreen", ex);
            return CaptureScreenRegionWithGraphics(screenRect);
        }
    }

    /// <summary>Start a background probe at startup without blocking the selector.</summary>
    public static void WarmFreezeSource()
    {
        Rectangle bounds = VirtualScreen;
        if (ShouldUseDesktopDuplication(bounds))
            DesktopDuplicationCapture.Warm(bounds);
    }

    /// <summary>
    /// Rebuilds the duplication devices after Windows may have taken them away, rather than
    /// re-reading the old ones. A session that hasn't used them yet stays idle.
    /// </summary>
    public static void RebuildFreezeSource()
    {
        Rectangle screenRect = VirtualScreen;
        if (DesktopDuplicationCapture.HasStarted && ShouldUseDesktopDuplication(screenRect))
            DesktopDuplicationCapture.Rebuild(screenRect);
    }

    /// <summary>Captures a rectangle given in physical screen coordinates.</summary>
    public static Bitmap CaptureScreenRegion(Rectangle screenRect)
    {
        if (screenRect.Width < 1 || screenRect.Height < 1)
            throw new ArgumentException("Capture region is empty.", nameof(screenRect));

        if (ShouldUseFastScreenCapture(screenRect) &&
            WindowsGraphicsCaptureCapture.TryCaptureRegion(screenRect, out Bitmap? wgcCapture))
        {
            return wgcCapture!;
        }

        if (ShouldUseDesktopDuplication(screenRect) &&
            DesktopDuplicationCapture.TryCaptureRegion(screenRect, out Bitmap? desktopDuplicationCapture))
        {
            return desktopDuplicationCapture!;
        }

        if (ShouldUseDesktopDuplication(screenRect) && DesktopDuplicationCapture.IsTemporarilyUnavailable)
        {
            var total = Stopwatch.StartNew();
            try
            {
                var bitBlt = Stopwatch.StartNew();
                Bitmap bitmap = CaptureScreenRegionWithBitBlt(screenRect, includeLayeredWindows: false);
                long bitBltMs = bitBlt.ElapsedMilliseconds;
                if (total.ElapsedMilliseconds > 50)
                {
                    Log.Info(
                        "Perf screen region capture breakdown: " +
                        $"rent=0 bitblt={bitBltMs} " +
                        $"total={total.ElapsedMilliseconds} ms size={screenRect.Width}x{screenRect.Height}");
                }
                return bitmap;
            }
            catch (Exception ex)
            {
                Log.Error("SourceCopy screen capture failed; falling back to layered BitBlt", ex);
            }
        }

        try
        {
            return CaptureScreenRegionWithBitBlt(screenRect);
        }
        catch (Exception ex)
        {
            Log.Error("BitBlt screen capture failed; falling back to CopyFromScreen", ex);
            return CaptureScreenRegionWithGraphics(screenRect);
        }
    }

    internal static Bitmap CaptureScreenRegionWithoutLayeredWindows(Rectangle screenRect)
    {
        if (screenRect.Width < 1 || screenRect.Height < 1)
            throw new ArgumentException("Capture region is empty.", nameof(screenRect));

        return CaptureScreenRegionWithBitBlt(screenRect, includeLayeredWindows: false);
    }

    public static void ReleaseCaptureResources()
    {
        WindowsGraphicsCaptureCapture.ReleaseResources();
        DesktopDuplicationCapture.ReleaseResources();
    }

    private static bool ShouldUseDesktopDuplication(Rectangle screenRect)
    {
        return ShouldUseFastScreenCapture(screenRect);
    }

    private static bool ShouldUseFastScreenCapture(Rectangle screenRect)
    {
        const long LargeCapturePixels = 1_500_000;
        long pixels = (long)screenRect.Width * screenRect.Height;
        return pixels >= LargeCapturePixels;
    }

    internal static bool CanCopyInParallel(Rectangle[] tiles)
    {
        for (int i = 0; i < tiles.Length; i++)
            for (int j = 0; j < i; j++)
                if (tiles[i].IntersectsWith(tiles[j]))
                    return false;
        return tiles.Length > 1;
    }

    internal static Bitmap CaptureScreenRegionWithBitBlt(Rectangle screenRect, bool includeLayeredWindows = true)
    {
        // Keep tiny reads on the single-DC path.
        if (screenRect.Height > 1)
        {
            var tiles = System.Windows.Forms.Screen.AllScreens
                .Select(screen => Rectangle.Intersect(screen.Bounds, screenRect))
                .Where(tile => tile.Width > 0 && tile.Height > 0).ToArray();
            if (CanCopyInParallel(tiles))
            {
                try
                {
                    return CaptureTiles(screenRect, tiles, includeLayeredWindows, CopyScreenTile);
                }
                catch (AggregateException ex)
                {
                    Log.Error("Monitor capture failed, retrying with one BitBlt", ex.GetBaseException());
                }
            }
        }
        return CaptureSingleBitBlt(screenRect, includeLayeredWindows);
    }

    internal static Bitmap CaptureTiles(Rectangle bounds, Rectangle[] tiles, bool layered,
        Action<Rectangle, bool, IntPtr, int> copy)
    {
        var result = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
        try
        {
            var data = result.LockBits(new Rectangle(System.Drawing.Point.Empty, bounds.Size), ImageLockMode.WriteOnly,
                PixelFormat.Format32bppRgb);
            try
            {
                Parallel.ForEach(tiles, tile =>
                {
                    if (!bounds.Contains(tile))
                        throw new ArgumentOutOfRangeException(nameof(tiles));
                    int offset = checked((tile.Y - bounds.Y) * data.Stride + (tile.X - bounds.X) * 4);
                    copy(tile, layered, data.Scan0 + offset, data.Stride);
                });
            }
            finally { result.UnlockBits(data); }
            return result;
        }
        catch
        {
            result.Dispose();
            throw;
        }
    }

    // Each worker owns its DC and top-down DIB. GDI must finish writing before the
    // CPU reads the pixels. Only the intersecting rows reach the locked destination.
    internal static void CopyScreenTile(Rectangle tile, bool layered, IntPtr target, int stride)
    {
        using var buffer = new ScreenDib(tile.Width, tile.Height);
        IntPtr pixels = buffer.Read(tile, layered);
        for (int y = 0; y < tile.Height; y++)
            CopyTileRow(target + y * stride, pixels + y * buffer.Stride, (nuint)buffer.Stride);
    }

    // A thread-local scratch surface. Pixels stay valid until the next read or disposal.
    internal sealed class ScreenDib : IDisposable
    {
        private IntPtr _source, _memory, _dib, _old;
        private readonly IntPtr _pixels;
        private readonly int _height;
        public int Stride { get; }

        public ScreenDib(int width, int height)
        {
            Stride = checked(width * 4);
            _height = height;
            try
            {
                _source = GetDC(IntPtr.Zero);
                if (_source == IntPtr.Zero || (_memory = CreateCompatibleDC(_source)) == IntPtr.Zero)
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                var header = new BitmapHeader(width, height);
                _dib = CreateDIBSection(_memory, ref header, 0, out _pixels, IntPtr.Zero, 0);
                if (_dib == IntPtr.Zero || (_old = SelectObject(_memory, _dib)) == IntPtr.Zero)
                    throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        public IntPtr Read(Rectangle tile, bool layered)
        {
            if (tile.Width > Stride / 4 || tile.Height > _height)
                throw new ArgumentOutOfRangeException(nameof(tile));
            int op = RasterOpSourceCopy | (layered ? RasterOpCaptureBlt : 0);
            if (!BitBlt(_memory, 0, 0, tile.Width, tile.Height, _source, tile.X, tile.Y, op) || !GdiFlush())
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return _pixels;
        }

        public void Dispose()
        {
            if (_old != IntPtr.Zero) SelectObject(_memory, _old);
            if (_dib != IntPtr.Zero) DeleteObject(_dib);
            if (_memory != IntPtr.Zero) DeleteDC(_memory);
            if (_source != IntPtr.Zero) ReleaseDC(IntPtr.Zero, _source);
            _source = _memory = _dib = _old = IntPtr.Zero;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct BitmapHeader
    {
        public uint Size;
        public int Width, Height;
        public ushort Planes, Bits;
        public uint Compression, ImageSize;
        public int XPels, YPels;
        public uint ColorsUsed, ImportantColors;

        public BitmapHeader(int width, int height)
        {
            Size = BitmapInfoHeaderSize;
            Width = width;
            Height = -height;
            Planes = 1;
            Bits = 32;
        }
    }

    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreateDIBSection(
        IntPtr dc, ref BitmapHeader header, uint usage, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr SelectObject(IntPtr dc, IntPtr value);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] private static extern bool GdiFlush();
    [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")]
    private static extern void CopyTileRow(IntPtr dst, IntPtr src, nuint length);

    internal static Bitmap CaptureSingleBitBlt(Rectangle screenRect, bool includeLayeredWindows)
    {
        var bmp = new Bitmap(screenRect.Width, screenRect.Height, PixelFormat.Format32bppRgb);
        int rasterOp = includeLayeredWindows ? RasterOpSourceCopy | RasterOpCaptureBlt : RasterOpSourceCopy;
        bool dispose = false;
        try
        {
            using var g = Graphics.FromImage(bmp);
            IntPtr dest = g.GetHdc();
            IntPtr source = GetDC(IntPtr.Zero);
            try
            {
                if (!BitBlt(
                        dest,
                        0,
                        0,
                        screenRect.Width,
                        screenRect.Height,
                        source,
                        screenRect.X,
                        screenRect.Y,
                        rasterOp))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
            }
            finally
            {
                if (source != IntPtr.Zero)
                    ReleaseDC(IntPtr.Zero, source);
                g.ReleaseHdc(dest);
            }

            return bmp;
        }
        catch
        {
            dispose = true;
            throw;
        }
        finally
        {
            if (dispose)
                bmp.Dispose();
        }
    }

    private static Bitmap CaptureScreenRegionWithGraphics(Rectangle screenRect)
    {
        var bmp = new Bitmap(screenRect.Width, screenRect.Height, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(bmp);
        g.CopyFromScreen(screenRect.X, screenRect.Y, 0, 0, screenRect.Size, CopyPixelOperation.SourceCopy);
        return bmp;
    }

    /// <summary>
    /// Takes ownership of a frozen or live crop. Retain exact window pixels, including
    /// the border, and erase only the desktop outside the window. Dragged selections
    /// have no window handle and keep their rectangular shape.
    /// </summary>
    internal static Bitmap MaskWindowCapture(Bitmap capture, IntPtr window, Rectangle screenRect, bool trimShadow)
    {
        if (window == IntPtr.Zero || capture.Size != screenRect.Size) return capture;
        Bitmap? converted = null;
        try
        {
            if (WindowEnumerator.FrameBoundsOf(window) is not Rectangle frame || !frame.Contains(screenRect))
                return capture;

            // Explicit window shapes exclude desktop pixels even when optional
            // DWM shadow trim is off. Custom layered cards have their own outline.
            using Region? shape = WindowEnumerator.WindowRegionInCapture(window, screenRect);
            int radius = System.Windows.Forms.Control.FromHandle(window) is LayeredCardForm card
                ? card.CaptureCornerRadius
                : shape is null && trimShadow ? WindowEnumerator.CornerRadius(window) : 0;
            if (shape is null && radius == 0) return capture;

            // Live DXGI/BitBlt frames are BGRX. The unused byte isn't an alpha channel.
            if (capture.PixelFormat != PixelFormat.Format32bppArgb)
                converted = CropWithGraphics(capture, new Rectangle(System.Drawing.Point.Empty, capture.Size));
            Bitmap target = converted ?? capture;
            if (shape is not null)
            {
                using var g = Graphics.FromImage(target);
                g.CompositingMode = CompositingMode.SourceCopy;
                g.ExcludeClip(shape);
                using var clear = new SolidBrush(Color.FromArgb(0));
                g.FillRectangle(clear, 0, 0, target.Width, target.Height);
            }
            else
            {
                frame.Offset(-screenRect.X, -screenRect.Y);
                ClearOutsideCorners(target, frame, radius);
            }
            if (converted is not null) capture.Dispose();
            return target;
        }
        catch (Exception ex)
        {
            converted?.Dispose();
            Log.Error("Window outline unavailable, keeping rectangular capture", ex);
            return capture;
        }
    }

    // Test pixel centres against the original frame, not the cropped desktop edge.
    // An antialiased clip alone leaves some of the background in the outer pixels.
    internal static void ClearOutsideCorners(Bitmap target, Rectangle frame, int radius)
    {
        if (radius <= 0 || frame.Width < 2 * radius || frame.Height < 2 * radius) return;
        using var g = Graphics.FromImage(target);
        g.CompositingMode = CompositingMode.SourceCopy;
        using var clear = new SolidBrush(Color.FromArgb(0));
        for (int row = 0; row < radius; row++)
        {
            double dy = radius - row - 0.5;
            int cut = (int)Math.Round(radius - Math.Sqrt(radius * radius - dy * dy));
            if (cut == 0) break;
            int top = frame.Top + row, bottom = frame.Bottom - 1 - row;
            g.FillRectangle(clear, frame.Left, top, cut, 1);
            g.FillRectangle(clear, frame.Right - cut, top, cut, 1);
            g.FillRectangle(clear, frame.Left, bottom, cut, 1);
            g.FillRectangle(clear, frame.Right - cut, bottom, cut, 1);
        }
    }

    public static Bitmap Crop(Bitmap source, Rectangle region)
    {
        lock (source)
        {
            region.Intersect(new Rectangle(0, 0, source.Width, source.Height));
            if (region.Width < 1 || region.Height < 1)
                throw new ArgumentException("Crop region is empty.", nameof(region));

            if (source.PixelFormat is PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb)
                return CropLocked32Bpp(source, region);

            return CropWithGraphics(source, region);
        }
    }

    private static Bitmap CropWithGraphics(Bitmap source, Rectangle region)
    {
        var bmp = new Bitmap(region.Width, region.Height, PixelFormat.Format32bppArgb);
        bmp.SetResolution(source.HorizontalResolution, source.VerticalResolution);
        using var g = Graphics.FromImage(bmp);
        g.DrawImage(source, new Rectangle(0, 0, region.Width, region.Height), region, GraphicsUnit.Pixel);
        return bmp;
    }

    private static Bitmap CropLocked32Bpp(Bitmap source, Rectangle region)
    {
        var crop = new Bitmap(region.Width, region.Height, PixelFormat.Format32bppArgb);
        crop.SetResolution(source.HorizontalResolution, source.VerticalResolution);

        BitmapData? sourceData = null;
        BitmapData? cropData = null;
        bool disposeCrop = false;
        try
        {
            sourceData = source.LockBits(
                new Rectangle(0, 0, source.Width, source.Height),
                ImageLockMode.ReadOnly,
                source.PixelFormat);
            cropData = crop.LockBits(
                new Rectangle(0, 0, crop.Width, crop.Height),
                ImageLockMode.WriteOnly,
                PixelFormat.Format32bppArgb);

            int rowBytes = checked(region.Width * 4);
            IntPtr start = IntPtr.Add(sourceData.Scan0, checked(region.Y * sourceData.Stride + region.X * 4));
            if (sourceData.Stride == rowBytes && cropData.Stride == rowBytes)
            {
                CopyMemory(cropData.Scan0, start, checked((nuint)rowBytes * (nuint)region.Height));
            }
            else
            {
                for (int y = 0; y < region.Height; y++)
                    CopyMemory(IntPtr.Add(cropData.Scan0, y * cropData.Stride),
                        IntPtr.Add(start, y * sourceData.Stride), (nuint)rowBytes);
            }

            return crop;
        }
        catch
        {
            disposeCrop = true;
            throw;
        }
        finally
        {
            if (cropData is not null)
                crop.UnlockBits(cropData);
            if (sourceData is not null)
                source.UnlockBits(sourceData);
            if (disposeCrop)
                crop.Dispose();
        }
    }

    // Decode directly into GDI memory. WIC produces straight BGRA. For
    // translucent pixels retain the rounding of the former GDI+ draw step.
    internal static Bitmap CopyToDetachedArgb(BitmapSource source)
    {
        bool rgb = source.Format == WpfPixelFormats.Bgr24;
        BitmapSource pixels = source.Format == WpfPixelFormats.Bgra32 ? source :
            new FormatConvertedBitmap(source, WpfPixelFormats.Bgra32, null, 0);
        var bounds = new Rectangle(0, 0, source.PixelWidth, source.PixelHeight);
        var result = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppArgb);
        try
        {
            var data = result.LockBits(bounds, ImageLockMode.ReadWrite, result.PixelFormat);
            bool opaque;
            try
            {
                pixels.CopyPixels(Int32Rect.Empty, data.Scan0, checked(data.Stride * data.Height), data.Stride);
                opaque = rgb || IsOpaqueArgb(data);
            }
            finally { result.UnlockBits(data); }
            if (opaque) return result;
        }
        catch
        {
            result.Dispose();
            throw;
        }
        using (result) return new Bitmap(result);
    }

    private static unsafe bool IsOpaqueArgb(BitmapData data)
    {
        for (int y = 0; y < data.Height; y++)
        {
            var row = new ReadOnlySpan<uint>((byte*)data.Scan0 + y * data.Stride, data.Width);
            if (row.IndexOfAnyInRange(0u, 0xfeffffffu) >= 0) return false;
        }
        return true;
    }

    public static BitmapSource ToBitmapSource(Bitmap bmp)
    {
        lock (bmp)
        {
            if (bmp.PixelFormat is PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb or PixelFormat.Format24bppRgb)
                return ToBitmapSourceFromLockedPixels(bmp);
            return ToBitmapSourceViaHBitmap(bmp);
        }
    }

    private static BitmapSource ToBitmapSourceFromLockedPixels(Bitmap bmp)
    {
        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        BitmapData data = bmp.LockBits(rect, ImageLockMode.ReadOnly, bmp.PixelFormat);
        try
        {
            // Always emit at 96 DPI so the BitmapSource's device-independent size equals its pixel
            // size. A capture/stitch bitmap inherits the system DPI (e.g. 120 on a 125% display),
            // which would make the WPF source report a SMALLER DIU size than the pixel-dimensioned
            // editor surface it fills — and a tall capture then renders only its top portion.
            var format = data.PixelFormat switch
            {
                PixelFormat.Format24bppRgb => WpfPixelFormats.Bgr24,
                PixelFormat.Format32bppPArgb => WpfPixelFormats.Pbgra32,
                PixelFormat.Format32bppRgb => WpfPixelFormats.Bgr32,
                _ => WpfPixelFormats.Bgra32,
            };
            var source = CopyRows(data, 0, rect.Height, format);
            source.Freeze();
            return source;
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }

    // WIC copies the supplied memory synchronously. Keep the lock through Create,
    // and only stage rows when a bottom-up bitmap needs a positive WPF stride.
    private static BitmapSource CopyRows(BitmapData data, int y, int rows, System.Windows.Media.PixelFormat format)
    {
        int bytes = checked((data.Width * format.BitsPerPixel + 7) / 8);
        if (data.Stride >= bytes)
        {
            return BitmapSource.Create(data.Width, rows, 96, 96, format, null,
                IntPtr.Add(data.Scan0, checked(y * data.Stride)),
                checked((rows - 1) * data.Stride + bytes), data.Stride);
        }

        var buffer = ArrayPool<byte>.Shared.Rent(checked(rows * bytes));
        try
        {
            for (int row = 0; row < rows; row++)
                Marshal.Copy(IntPtr.Add(data.Scan0, checked((y + row) * data.Stride)), buffer, row * bytes, bytes);
            return BitmapSource.Create(data.Width, rows, 96, 96, format, null, buffer, bytes);
        }
        finally { ArrayPool<byte>.Shared.Return(buffer); }
    }

    private static BitmapSource ToBitmapSourceViaHBitmap(Bitmap bmp)
    {
        IntPtr hBitmap = bmp.GetHbitmap();
        try
        {
            var source = Imaging.CreateBitmapSourceFromHBitmap(
                hBitmap, IntPtr.Zero, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
            source.Freeze();
            return source;
        }
        finally
        {
            DeleteObject(hBitmap);
        }
    }

    public static BitmapSource ToBitmapSource(Bitmap bmp, int maxPixelWidth, int maxPixelHeight)
    {
        if (bmp.Width <= maxPixelWidth && bmp.Height <= maxPixelHeight)
            return ToBitmapSource(bmp);

        using var preview = CreateScaledBitmapSnapshot(bmp, maxPixelWidth, maxPixelHeight);
        return ToBitmapSource(preview);
    }

    // ToBitmapSource locks the bitmap and owns a detached copy before
    // returning. The conversion queue also orders disposal after this read.
    public static Task<BitmapSource> ToBitmapSourceSnapshotAsync(Bitmap bmp)
        => RunBitmapSourceConversion(() => ToBitmapSource(bmp));

    public static Bitmap CloneBitmap(Bitmap bmp)
    {
        lock (bmp)
        {
            if (bmp.PixelFormat is PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb)
                return CloneLocked32Bpp(bmp);
            return (Bitmap)bmp.Clone();
        }
    }

    private static Bitmap CloneLocked32Bpp(Bitmap bmp) =>
        CropLocked32Bpp(bmp, new Rectangle(0, 0, bmp.Width, bmp.Height));

    public static System.Drawing.Size GetBitmapSize(Bitmap bmp)
    {
        lock (bmp)
            return new System.Drawing.Size(bmp.Width, bmp.Height);
    }

    public static Task<BitmapSource> ToBitmapSourceSnapshotAsync(Bitmap bmp, int maxPixelWidth, int maxPixelHeight)
        => RunBitmapSourceConversion(() =>
        {
            Bitmap copy = CreateBitmapSnapshot(bmp, maxPixelWidth, maxPixelHeight);
            using (copy)
                return ToBitmapSource(copy);
        });

    /// <summary>
    /// Builds frozen WPF tiles directly from a borrowed GDI bitmap. The caller must
    /// keep the bitmap alive and must not read, mutate, or dispose it until the task completes.
    /// Top-down 32-bit sources copy directly. Other layouts may require a tile-sized
    /// buffer or conversion bitmap. No full-resolution GDI clone or intermediate full-size
    /// BitmapSource is created. Tiles are normalized to 96 DPI so one WPF unit remains one
    /// source pixel on the editor's pixel-sized surface, regardless of bitmap metadata.
    /// </summary>
    public static Task<IReadOnlyList<BitmapSource>> ToBitmapSourceTilesBorrowedAsync(Bitmap bmp, int tileHeight)
        => Task.Run<IReadOnlyList<BitmapSource>>(() =>
        {
            if (tileHeight < 1)
                throw new ArgumentOutOfRangeException(nameof(tileHeight));

            lock (bmp)
            {
                int width = bmp.Width;
                int height = bmp.Height;
                if (width < 1 || height < 1)
                    return [];

                PixelFormat pixelFormat = bmp.PixelFormat;
                int stride = checked(width * 4);
                if (pixelFormat is not (PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb))
                {
                    byte[] scratch = ArrayPool<byte>.Shared.Rent(checked(stride * Math.Min(tileHeight, height)));
                    try { return CreateConvertedTiles(bmp, tileHeight, stride, scratch); }
                    finally { ArrayPool<byte>.Shared.Return(scratch); }
                }

                BitmapData? data = null;
                try
                {
                    data = bmp.LockBits(
                        new Rectangle(0, 0, width, height),
                        ImageLockMode.ReadOnly,
                        pixelFormat);
                    var tiles = new List<BitmapSource>((height + tileHeight - 1) / tileHeight);
                    var format = pixelFormat switch
                    {
                        PixelFormat.Format32bppPArgb => WpfPixelFormats.Pbgra32,
                        PixelFormat.Format32bppRgb => WpfPixelFormats.Bgr32,
                        _ => WpfPixelFormats.Bgra32,
                    };

                    for (int y = 0; y < height; y += tileHeight)
                    {
                        int rows = Math.Min(tileHeight, height - y);
                        var tile = CopyRows(data, y, rows, format);
                        tile.Freeze();
                        tiles.Add(tile);
                    }

                    return tiles;
                }
                finally
                {
                    if (data is not null)
                        bmp.UnlockBits(data);
                }
            }
        });

    private static IReadOnlyList<BitmapSource> CreateConvertedTiles(
        Bitmap source,
        int tileHeight,
        int stride,
        byte[] scratch)
    {
        int width = source.Width;
        int height = source.Height;
        var tiles = new List<BitmapSource>((height + tileHeight - 1) / tileHeight);
        for (int y = 0; y < height; y += tileHeight)
        {
            int rows = Math.Min(tileHeight, height - y);
            using var converted = new Bitmap(width, rows, PixelFormat.Format32bppPArgb);
            converted.SetResolution(96, 96);
            using (Graphics graphics = Graphics.FromImage(converted))
            {
                graphics.CompositingMode = CompositingMode.SourceCopy;
                graphics.CompositingQuality = CompositingQuality.HighSpeed;
                graphics.InterpolationMode = InterpolationMode.NearestNeighbor;
                graphics.PixelOffsetMode = PixelOffsetMode.HighSpeed;
                graphics.SmoothingMode = SmoothingMode.None;
                graphics.DrawImage(
                    source,
                    new Rectangle(0, 0, width, rows),
                    new Rectangle(0, y, width, rows),
                    GraphicsUnit.Pixel);
            }

            BitmapData? data = null;
            try
            {
                data = converted.LockBits(
                    new Rectangle(0, 0, width, rows),
                    ImageLockMode.ReadOnly,
                    PixelFormat.Format32bppPArgb);
                if (data.Stride == stride)
                    Marshal.Copy(data.Scan0, scratch, 0, checked(rows * stride));
                else
                {
                    for (int row = 0; row < rows; row++)
                    {
                        IntPtr sourceRow = GetBitmapRowPointer(data, row, rows);
                        Marshal.Copy(sourceRow, scratch, row * stride, stride);
                    }
                }

                var tile = BitmapSource.Create(
                    width, rows, 96, 96,
                    System.Windows.Media.PixelFormats.Pbgra32,
                    palette: null,
                    scratch,
                    stride);
                tile.Freeze();
                tiles.Add(tile);
            }
            finally
            {
                if (data is not null)
                    converted.UnlockBits(data);
            }
        }

        return tiles;
    }

    public static EditorCaptureMemoryBudget EstimateEditorCaptureMemory(int width, int height, int tileHeight)
    {
        long sourceBytes = checked((long)width * height * 4);
        long tileScratchBytes = checked((long)width * Math.Min(height, tileHeight) * 4);
        return new EditorCaptureMemoryBudget(sourceBytes, sourceBytes, tileScratchBytes);
    }

    private static Task<BitmapSource> RunBitmapSourceConversion(Func<BitmapSource> convert)
    {
        var completion = new TaskCompletionSource<BitmapSource>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        BitmapSourceWork.Add(new BitmapSourceWorkItem(convert, completion));
        return completion.Task;
    }

    private static Bitmap CreateBitmapSnapshot(Bitmap bmp, int maxPixelWidth, int maxPixelHeight)
    {
        lock (bmp)
        {
            if (bmp.Width <= maxPixelWidth && bmp.Height <= maxPixelHeight)
            {
                if (bmp.PixelFormat is PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb)
                    return CloneLocked32Bpp(bmp);
                return (Bitmap)bmp.Clone();
            }

            return CreateScaledBitmapSnapshotCore(bmp, maxPixelWidth, maxPixelHeight);
        }
    }

    private static Bitmap CreateScaledBitmapSnapshot(Bitmap bmp, int maxPixelWidth, int maxPixelHeight)
    {
        lock (bmp)
            return CreateScaledBitmapSnapshotCore(bmp, maxPixelWidth, maxPixelHeight);
    }

    private static Bitmap CreateScaledBitmapSnapshotCore(Bitmap bmp, int maxPixelWidth, int maxPixelHeight)
    {
        double scale = Math.Min(maxPixelWidth / (double)bmp.Width, maxPixelHeight / (double)bmp.Height);
        int width = Math.Max(1, (int)Math.Round(bmp.Width * scale));
        int height = Math.Max(1, (int)Math.Round(bmp.Height * scale));

        var preview = new Bitmap(width, height, PixelFormat.Format32bppArgb);
        preview.SetResolution(bmp.HorizontalResolution, bmp.VerticalResolution);

        bool disposePreview = false;
        try
        {
            using var g = Graphics.FromImage(preview);
            g.CompositingMode = CompositingMode.SourceCopy;
            g.CompositingQuality = CompositingQuality.HighSpeed;
            g.InterpolationMode = InterpolationMode.HighQualityBilinear;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.SmoothingMode = SmoothingMode.None;
            g.DrawImage(
                bmp,
                new Rectangle(0, 0, width, height),
                new Rectangle(0, 0, bmp.Width, bmp.Height),
                GraphicsUnit.Pixel);

            return preview;
        }
        catch
        {
            disposePreview = true;
            throw;
        }
        finally
        {
            if (disposePreview)
                preview.Dispose();
        }
    }

    private static BlockingCollection<BitmapSourceWorkItem> BitmapSourceWork
    {
        get
        {
            lock (BitmapSourceWorkerGate)
            {
                if (_bitmapSourceWork is not null)
                    return _bitmapSourceWork;

                var queue = new BlockingCollection<BitmapSourceWorkItem>();
                var thread = new Thread(() => RunBitmapSourceWorker(queue))
                {
                    IsBackground = true,
                    Name = "WinShot BitmapSource Worker",
                };
                thread.SetApartmentState(ApartmentState.STA);
                thread.Start();
                _bitmapSourceWork = queue;
                return queue;
            }
        }
    }

    /// <summary>
    /// Disposes <paramref name="bmp"/> AFTER every conversion currently queued on the
    /// bitmap-source worker has completed. Owners whose bitmap may still be referenced by an
    /// in-flight <see cref="ToBitmapSourceSnapshotAsync(Bitmap)"/> call (e.g. a window closing
    /// right after kicking off its image load) must dispose through this instead of directly —
    /// a direct Dispose races the worker's Clone and produces "Parameter is not valid".
    /// </summary>
    public static void DisposeAfterPendingConversions(Bitmap bmp) =>
        BitmapSourceWork.Add(new BitmapSourceWorkItem(
            () => { bmp.Dispose(); return null!; },
            new TaskCompletionSource<BitmapSource>(TaskCreationOptions.RunContinuationsAsynchronously)));

    private static void RunBitmapSourceWorker(BlockingCollection<BitmapSourceWorkItem> queue)
    {
        foreach (var item in queue.GetConsumingEnumerable())
        {
            try
            {
                item.Completion.SetResult(item.Convert());
            }
            catch (Exception ex)
            {
                item.Completion.SetException(ex);
            }
        }
    }

    private sealed record BitmapSourceWorkItem(
        Func<BitmapSource> Convert,
        TaskCompletionSource<BitmapSource> Completion);

    /// <summary>
    /// Puts a fully materialized native image on the clipboard. CF_DIB is always present;
    /// manual copies also include the registered PNG format. No WPF DataObject or delayed
    /// rendering callback survives this call.
    /// </summary>
    public static void CopyToClipboard(Bitmap bmp, bool includePng = true)
    {
        using NativeImageClipboardPayload payload = CreateNativeImageClipboardPayload(bmp, includePng);
        uint pngFormat = payload.HasPng ? GetPngClipboardFormat() : 0;
        using var owner = new ClipboardOwnerWindow();
        Win32Exception? lastError = null;
        const int maxAttempts = 4;
        const int retryDelayMs = 60;

        for (int attempt = 0; ; attempt++)
        {
            if (OpenClipboard(owner.Handle))
            {
                try
                {
                    if (!EmptyClipboard())
                        throw ClipboardWin32Exception("EmptyClipboard failed");

                    payload.TransferDibToClipboard();
                    if (payload.HasPng)
                        payload.TransferPngToClipboard(pngFormat);
                    return;
                }
                // No `attempt < maxAttempts` here: with it, a transient failure on the LAST
                // attempt escaped as a raw Win32Exception instead of reaching the give-up
                // below, so the one run that mattered told the user "Something went wrong".
                // The give-up check after the loop body is what stops the retrying.
                catch (Win32Exception ex) when (
                    !payload.AnyHandleTransferred &&
                    IsTransientClipboardError(ex))
                {
                    lastError = ex;
                }
                finally
                {
                    CloseClipboard();
                }
            }
            else
            {
                lastError = ClipboardWin32Exception("OpenClipboard failed");
            }

            // Not the Win32Exception itself: FriendlyError excludes that type on purpose (a
            // failed Process.Start is one), so the exception whose message is literally
            // "Clipboard is busy." reached the user as "Something went wrong". The typed one
            // carries CLIPBRD_E_CANT_OPEN — what Clipboard.SetText raises for the same
            // condition — and keeps the real last-error inner for the log.
            if (attempt >= maxAttempts)
                throw new ClipboardBusyException(lastError);

            Thread.Sleep(retryDelayMs);
        }
    }

    private static bool IsTransientClipboardError(Win32Exception ex) =>
        ex.NativeErrorCode is 0 or 5 or 1418;

    private static NativeImageClipboardPayload CreateNativeImageClipboardPayload(Bitmap bmp, bool includePng)
    {
        IntPtr dib = IntPtr.Zero;
        IntPtr png = IntPtr.Zero;
        try
        {
            lock (bmp)
            {
                dib = CreateDibGlobalMemory(bmp, out int dibLength);
                int pngLength = 0;
                if (includePng)
                    png = CreatePngGlobalMemory(bmp, out pngLength);
                return new NativeImageClipboardPayload(dib, dibLength, png, pngLength);
            }
        }
        catch
        {
            if (dib != IntPtr.Zero) GlobalFree(dib);
            if (png != IntPtr.Zero) GlobalFree(png);
            throw;
        }
    }

    internal static NativeImageClipboardPayload CreateNativeImageClipboardPayloadForTest(
        Bitmap bmp,
        bool includePng = true) =>
        CreateNativeImageClipboardPayload(bmp, includePng);

    private static IntPtr CreateDibGlobalMemory(Bitmap bmp, out int byteLength)
    {
        lock (bmp)
        {
            // CF_DIB is the fallback format for paste targets that ignore alpha — MS Paint,
            // older Office, most chat clients. They read the RGB under a transparent pixel,
            // which GDI+ leaves at black, so a trimmed window capture pastes with four black
            // corners. Flatten onto white for them; the PNG format on the clipboard still
            // carries the real transparency for everything that understands it.
            using var flattened = AlphaFlatten.OverWhite(bmp);
            if (flattened is not null)
                return CreateDibGlobalMemoryFromLocked32Bpp(flattened, out byteLength);

            if (bmp.PixelFormat is PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb)
                return CreateDibGlobalMemoryFromLocked32Bpp(bmp, out byteLength);

            using var copy = ConvertTo32BppSnapshot(bmp);
            return CreateDibGlobalMemoryFromLocked32Bpp(copy, out byteLength);
        }
    }

    private static IntPtr CreatePngGlobalMemory(Bitmap bmp, out int byteLength)
    {
        using var stream = new MemoryStream();
        lock (bmp)
            bmp.Save(stream, ImageFormat.Png);
        byte[] bytes = stream.ToArray();
        byteLength = bytes.Length;
        return CreateGlobalMemory(bytes);
    }

    private static IntPtr CreateGlobalMemory(byte[] bytes)
    {
        IntPtr memory = GlobalAlloc(GlobalMoveable | GlobalZeroInit, (UIntPtr)bytes.Length);
        if (memory == IntPtr.Zero)
            throw ClipboardWin32Exception("GlobalAlloc failed");

        IntPtr pointer = GlobalLock(memory);
        if (pointer == IntPtr.Zero)
        {
            GlobalFree(memory);
            throw ClipboardWin32Exception("GlobalLock failed");
        }

        bool success = false;
        try
        {
            Marshal.Copy(bytes, 0, pointer, bytes.Length);
            success = true;
        }
        finally
        {
            GlobalUnlock(memory);
            if (!success)
                GlobalFree(memory);
        }
        return memory;
    }

    private static Bitmap ConvertTo32BppSnapshot(Bitmap bmp)
    {
        var copy = new Bitmap(bmp.Width, bmp.Height, PixelFormat.Format32bppArgb);
        copy.SetResolution(bmp.HorizontalResolution, bmp.VerticalResolution);
        using var g = Graphics.FromImage(copy);
        g.CompositingMode = CompositingMode.SourceCopy;
        g.CompositingQuality = CompositingQuality.HighSpeed;
        g.InterpolationMode = InterpolationMode.NearestNeighbor;
        g.PixelOffsetMode = PixelOffsetMode.HighSpeed;
        g.SmoothingMode = SmoothingMode.None;
        g.DrawImageUnscaled(bmp, 0, 0);
        return copy;
    }

    private static IntPtr CreateDibGlobalMemoryFromLocked32Bpp(Bitmap bmp, out int byteLength)
    {
        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        BitmapData? sourceData = null;
        IntPtr memory = IntPtr.Zero;
        IntPtr pointer = IntPtr.Zero;
        bool lockedMemory = false;
        bool releaseMemory = true;
        try
        {
            sourceData = bmp.LockBits(rect, ImageLockMode.ReadOnly, bmp.PixelFormat);
            int rowBytes = checked(bmp.Width * 4);
            int imageBytes = checked(rowBytes * bmp.Height);
            int totalBytes = checked(BitmapInfoHeaderSize + imageBytes);
            byteLength = totalBytes;

            memory = GlobalAlloc(GlobalMoveable | GlobalZeroInit, (UIntPtr)totalBytes);
            if (memory == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());

            pointer = GlobalLock(memory);
            if (pointer == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            lockedMemory = true;

            Marshal.WriteInt32(pointer, 0, BitmapInfoHeaderSize);
            Marshal.WriteInt32(pointer, 4, bmp.Width);
            Marshal.WriteInt32(pointer, 8, bmp.Height);
            Marshal.WriteInt16(pointer, 12, 1);
            Marshal.WriteInt16(pointer, 14, 32);
            Marshal.WriteInt32(pointer, 16, BitmapCompressionRgb);
            Marshal.WriteInt32(pointer, 20, imageBytes);
            Marshal.WriteInt32(pointer, 24, 0);
            Marshal.WriteInt32(pointer, 28, 0);
            Marshal.WriteInt32(pointer, 32, 0);
            Marshal.WriteInt32(pointer, 36, 0);

            for (int destinationY = 0; destinationY < bmp.Height; destinationY++)
            {
                int sourceY = bmp.Height - 1 - destinationY;
                IntPtr sourceRow = GetBitmapRowPointer(sourceData, sourceY, bmp.Height);
                IntPtr destinationRow = IntPtr.Add(pointer, BitmapInfoHeaderSize + destinationY * rowBytes);
                CopyMemory(destinationRow, sourceRow, (nuint)rowBytes);
            }

            releaseMemory = false;
            return memory;
        }
        finally
        {
            if (lockedMemory)
                GlobalUnlock(memory);
            if (sourceData is not null)
                bmp.UnlockBits(sourceData);
            if (releaseMemory && memory != IntPtr.Zero)
                GlobalFree(memory);
        }
    }

    private static uint GetPngClipboardFormat()
    {
        uint format = RegisterClipboardFormat("PNG");
        if (format == 0)
            throw ClipboardWin32Exception("RegisterClipboardFormat(PNG) failed");
        return format;
    }

    private static Win32Exception ClipboardWin32Exception(string operation)
    {
        int error = Marshal.GetLastWin32Error();
        return error == 0 ? new Win32Exception(operation) : new Win32Exception(error, operation);
    }

    private static IntPtr GetBitmapRowPointer(BitmapData data, int y, int height)
    {
        if (data.Stride >= 0)
            return IntPtr.Add(data.Scan0, y * data.Stride);

        return IntPtr.Add(data.Scan0, (height - 1 - y) * -data.Stride);
    }

    public static Task CopyToClipboardAsync(Bitmap bmp, bool takeOwnership = false, bool includePng = true)
    {
        var completion = new TaskCompletionSource<object?>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            Bitmap? clipboardBitmap = null;
            try
            {
                clipboardBitmap = takeOwnership ? bmp : CloneBitmap(bmp);
                ClipboardGate.Wait();
                try
                {
                    CopyToClipboard(clipboardBitmap, includePng);
                }
                finally
                {
                    ClipboardGate.Release();
                }
                completion.SetResult(null);
            }
            catch (Exception ex)
            {
                completion.SetException(ex);
            }
            finally
            {
                clipboardBitmap?.Dispose();
            }
        })
        {
            IsBackground = true,
            Name = "WinShot Clipboard Copy",
        };
        thread.SetApartmentState(ApartmentState.STA);

        try
        {
            thread.Start();
        }
        catch (Exception ex)
        {
            if (takeOwnership)
                bmp.Dispose();
            completion.SetException(ex);
        }

        return completion.Task;
    }

    /// <summary>
    /// Copies a borrowed bitmap without cloning or disposing it. The caller must keep exclusive
    /// ownership until the returned task completes. Used by direct Edit after its preview has
    /// detached, so auto-copy does not require another full-resolution GDI bitmap.
    /// </summary>
    internal static Task CopyToClipboardBorrowedAsync(Bitmap bmp, bool includePng = false)
    {
        var completion = new TaskCompletionSource<object?>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                ClipboardGate.Wait();
                try
                {
                    CopyToClipboard(bmp, includePng);
                }
                finally
                {
                    ClipboardGate.Release();
                }
                completion.SetResult(null);
            }
            catch (Exception ex)
            {
                completion.SetException(ex);
            }
        })
        {
            IsBackground = true,
            Name = "WinShot Borrowed Clipboard Copy",
        };
        thread.SetApartmentState(ApartmentState.STA);

        try { thread.Start(); }
        catch (Exception ex) { completion.SetException(ex); }
        return completion.Task;
    }

    public static Task SetTextToClipboardAsync(string text)
    {
        var completion = new TaskCompletionSource<object?>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                for (int attempt = 0; ; attempt++)
                {
                    try
                    {
                        Clipboard.SetText(text);
                        completion.SetResult(null);
                        return;
                    }
                    // ExternalException, not COMException: .NET 8's Clipboard.SetText surfaces
                    // CLIPBRD_E_CANT_OPEN as a plain ExternalException, so the narrower catch
                    // meant the retry loop never fired for the one failure it exists for.
                    // COMException derives from ExternalException, so both are covered.
                    catch (ExternalException) when (attempt < 3)
                    {
                        Thread.Sleep(100);
                    }
                }
            }
            catch (Exception ex)
            {
                completion.SetException(ex);
            }
        })
        {
            IsBackground = true,
            Name = "WinShot Clipboard Text Copy",
        };
        thread.SetApartmentState(ApartmentState.STA);

        try
        {
            thread.Start();
        }
        catch (Exception ex)
        {
            completion.SetException(ex);
        }

        return completion.Task;
    }

    internal static Task CopyColorTextAsync(string text) => Task.Run(async () =>
    {
        await ClipboardGate.WaitAsync().ConfigureAwait(false);
        try
        {
            using var owner = new ClipboardOwnerWindow();
            for (int attempt = 0; !OpenClipboard(owner.Handle); attempt++)
            {
                if (attempt == 19)
                    throw ClipboardWin32Exception("OpenClipboard failed");
                // Clipboard ownership belongs to this thread; keep the Win32 owner and
                // all open/close calls on the same worker even if another app has it open.
                Thread.Sleep(20);
            }

            IntPtr buffer = IntPtr.Zero;
            try
            {
                uint bytes = checked((uint)((text.Length + 1) * sizeof(char)));
                buffer = GlobalAlloc(GlobalMoveable | GlobalZeroInit, new UIntPtr(bytes));
                if (buffer == IntPtr.Zero)
                    throw ClipboardWin32Exception("Allocating the color clipboard text failed");
                IntPtr target = GlobalLock(buffer);
                if (target == IntPtr.Zero)
                    throw ClipboardWin32Exception("Locking the color clipboard text failed");
                try { Marshal.Copy(text.ToCharArray(), 0, target, text.Length); }
                finally { GlobalUnlock(buffer); }

                if (!EmptyClipboard())
                    throw ClipboardWin32Exception("EmptyClipboard failed");
                if (SetClipboardData(ClipboardFormatUnicodeText, buffer) == IntPtr.Zero)
                    throw ClipboardWin32Exception("Setting the color clipboard text failed");
                buffer = IntPtr.Zero;
            }
            finally
            {
                CloseClipboard();
                if (buffer != IntPtr.Zero) GlobalFree(buffer);
            }
        }
        finally { ClipboardGate.Release(); }
    });

    public static string DefaultFileName(string extension) =>
        $"WinShot {DateTime.Now:yyyy-MM-dd 'at' HH.mm.ss}.{extension}";

    internal sealed class NativeImageClipboardPayload : IDisposable
    {
        private IntPtr _dibHandle;
        private IntPtr _pngHandle;

        internal NativeImageClipboardPayload(
            IntPtr dibHandle,
            int dibLength,
            IntPtr pngHandle,
            int pngLength)
        {
            _dibHandle = dibHandle;
            _pngHandle = pngHandle;
            DibLength = dibLength;
            PngLength = pngLength;
        }

        internal int DibLength { get; }
        internal int PngLength { get; }
        internal bool HasPng => _pngHandle != IntPtr.Zero;
        internal bool AnyHandleTransferred { get; private set; }

        internal byte[] CopyDibBytesForTest() => CopyGlobalMemory(_dibHandle, DibLength);
        internal byte[] CopyPngBytesForTest() => CopyGlobalMemory(_pngHandle, PngLength);

        internal void TransferDibToClipboard() =>
            TransferToClipboard(ref _dibHandle, ClipboardFormatDib, "CF_DIB");

        internal void TransferPngToClipboard(uint format) =>
            TransferToClipboard(ref _pngHandle, format, "PNG");

        private void TransferToClipboard(ref IntPtr handle, uint format, string name)
        {
            if (handle == IntPtr.Zero)
                throw new InvalidOperationException($"The {name} clipboard payload is unavailable.");
            if (SetClipboardData(format, handle) == IntPtr.Zero)
                throw ClipboardWin32Exception($"SetClipboardData({name}) failed");

            handle = IntPtr.Zero; // Windows owns the HGLOBAL after successful SetClipboardData.
            AnyHandleTransferred = true;
        }

        public void Dispose()
        {
            IntPtr dib = Interlocked.Exchange(ref _dibHandle, IntPtr.Zero);
            IntPtr png = Interlocked.Exchange(ref _pngHandle, IntPtr.Zero);
            if (dib != IntPtr.Zero) GlobalFree(dib);
            if (png != IntPtr.Zero) GlobalFree(png);
        }

        private static byte[] CopyGlobalMemory(IntPtr handle, int length)
        {
            if (handle == IntPtr.Zero || length < 1)
                return [];

            IntPtr pointer = GlobalLock(handle);
            if (pointer == IntPtr.Zero)
                throw ClipboardWin32Exception("GlobalLock failed");
            try
            {
                var bytes = new byte[length];
                Marshal.Copy(pointer, bytes, 0, length);
                return bytes;
            }
            finally
            {
                GlobalUnlock(handle);
            }
        }
    }

    private sealed class ClipboardOwnerWindow : IDisposable
    {
        private static readonly IntPtr MessageOnlyWindow = new(-3);

        public ClipboardOwnerWindow()
        {
            Handle = CreateWindowEx(
                0,
                "STATIC",
                "WinShot clipboard owner",
                0,
                0, 0, 0, 0,
                MessageOnlyWindow,
                IntPtr.Zero,
                IntPtr.Zero,
                IntPtr.Zero);
            if (Handle == IntPtr.Zero)
                throw ClipboardWin32Exception("Creating the clipboard owner window failed");
        }

        public IntPtr Handle { get; private set; }

        public void Dispose()
        {
            IntPtr handle = Handle;
            Handle = IntPtr.Zero;
            if (handle != IntPtr.Zero)
                DestroyWindow(handle);
        }
    }

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr hObject);

    private const uint ClipboardFormatDib = 8;
    private const uint ClipboardFormatUnicodeText = 13;
    private const uint GlobalMoveable = 0x0002;
    private const uint GlobalZeroInit = 0x0040;
    private const int BitmapInfoHeaderSize = 40;
    private const int BitmapCompressionRgb = 0;

    private const int RasterOpSourceCopy = 0x00CC0020;
    private const int RasterOpCaptureBlt = 0x40000000;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool OpenClipboard(IntPtr hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EmptyClipboard();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetClipboardData(uint format, IntPtr memory);

    [DllImport("user32.dll", EntryPoint = "RegisterClipboardFormatW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint RegisterClipboardFormat(string format);

    [DllImport("user32.dll", EntryPoint = "CreateWindowExW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowEx(
        uint extendedStyle,
        string className,
        string windowName,
        uint style,
        int x,
        int y,
        int width,
        int height,
        IntPtr parent,
        IntPtr menu,
        IntPtr instance,
        IntPtr parameter);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyWindow(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern bool CloseClipboard();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalLock(IntPtr memory);

    [DllImport("kernel32.dll")]
    private static extern bool GlobalUnlock(IntPtr memory);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GlobalFree(IntPtr memory);

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hwnd, IntPtr hdc);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern bool BitBlt(
        IntPtr hdcDest,
        int xDest,
        int yDest,
        int width,
        int height,
        IntPtr hdcSource,
        int xSource,
        int ySource,
        int rasterOp);

    [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")]
    private static extern void CopyMemory(IntPtr destination, IntPtr source, nuint length);
}

/// <summary>
/// Pixel-buffer budget for direct Edit. History streams from the owned source and does not
/// add a full-resolution clone. Auto-copy's DIB is one unavoidable transient source-sized
/// buffer; encoder and WPF object overhead are intentionally not included.
/// </summary>
public readonly record struct EditorCaptureMemoryBudget(
    long SourceBytes,
    long FrozenTileBytes,
    long TileScratchBytes)
{
    public int FullResolutionCloneCount => 0;
    public long PeakPixelBytesWithoutAutoCopy => SourceBytes + FrozenTileBytes + TileScratchBytes;
    public long PeakPixelBytesWithAutoCopy => SourceBytes + FrozenTileBytes + SourceBytes;
}
