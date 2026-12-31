using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Scrolling;

// Single-owner session on the capture worker. Rust borrows a locked frame
// only during begin/feed. Finish consumes the session, even on error.
internal sealed class RustScrollSession : IDisposable
{
    private const string Library = "winshot_ffi.dll";
    private nint _handle;
    private bool _previewUnavailable;
    public bool PendingRetry { get; private set; }
    private SD.Bitmap? _beforeRefresh;

    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct Frame(nint Data, nuint Length, uint Width, uint Height, nuint Stride);
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct Buffer(nint Data, nuint Length);
    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct Raster(uint Width, uint Height, nuint Stride, Buffer Pixels);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int winshot_scroll_begin(Frame frame, int axis, nuint budget, out nint handle);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int winshot_scroll_feed(nint handle, Frame frame, out int offset);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int winshot_scroll_preview(nint handle, uint maxCross, out Raster raster);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern int winshot_scroll_finish(nint handle, out Raster raster);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void winshot_scroll_free(nint handle);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    private static extern void winshot_buffer_free(Buffer buffer);

    public int? Track(SD.Bitmap image, bool horizontal = false)
    {
        var bounds = new SD.Rectangle(SD.Point.Empty, image.Size);
        // Materialize opaque alpha for BitBlt's 32bpp RGB frames.
        var bits = image.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            if (bits.Stride < bounds.Width * 4) return null;
            var stride = (nuint)bits.Stride;
            var frame = new Frame(bits.Scan0, stride * (uint)bounds.Height, (uint)bounds.Width,
                (uint)bounds.Height, stride);
            if (_handle == 0)
                return winshot_scroll_begin(frame, horizontal ? 1 : 0, 128u << 20, out _handle) == 0 ? 0 : null;
            int status = winshot_scroll_feed(_handle, frame, out int delta);
            PendingRetry = status == 5; // WINSHOT_AMBIGUOUS keeps the previous anchor.
            if (status != 0) return null;
            // A revisit also changes the source viewport, even if it adds
            // no rows to the managed preview.
            if (delta != 0) ClearRefresh();
            return delta;
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            Log.Error("Scroll: cannot load the Rust matcher", ex);
            return null;
        }
        finally { image.UnlockBits(bits); }
    }

    public SD.Bitmap? Preview()
    {
        if (_handle == 0 || _previewUnavailable) return null;
        Raster raster;
        try
        {
            if (winshot_scroll_preview(_handle, 408, out raster) != 0) return null;
        }
        catch (EntryPointNotFoundException ex)
        {
            _previewUnavailable = true;
            Log.Error("Scroll: installed Rust library lacks live preview", ex);
            return null;
        }
        try
        {
            // GDI+ can share Clone's backing store. Copy into owned pixels
            // before handing the bitmap across threads and freeing the raster.
            var image = new SD.Bitmap(checked((int)raster.Width), checked((int)raster.Height),
                PixelFormat.Format32bppArgb);
            try
            {
                CopyRaster(raster, image, null, false);
                return image;
            }
            catch
            {
                image.Dispose();
                throw;
            }
        }
        finally { winshot_buffer_free(raster.Pixels); }
    }

    // The managed poller can see a late image after the last scroll.
    // Reapply only changed pixels still present in the Rust result. A
    // refresh must never stamp a repaired rail or floating button back.
    public void BeforeRefresh(SD.Bitmap previous) => _beforeRefresh ??= (SD.Bitmap)previous.Clone();

    private void ClearRefresh()
    {
        _beforeRefresh?.Dispose();
        _beforeRefresh = null;
    }

    private static unsafe void Refresh(BitmapData dest, SD.Bitmap before, SD.Bitmap after, bool horizontal)
    {
        var bounds = new SD.Rectangle(SD.Point.Empty, before.Size);
        if (before.Size != after.Size || dest.Width < bounds.Width || dest.Height < bounds.Height) return;
        int left = horizontal ? dest.Width - bounds.Width : 0;
        int top = horizontal ? 0 : dest.Height - bounds.Height;
        var a = before.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            var b = after.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                for (int y = 0; y < bounds.Height; y++)
                {
                    uint* old = (uint*)((byte*)a.Scan0 + y * a.Stride);
                    uint* current = (uint*)((byte*)b.Scan0 + y * b.Stride);
                    uint* output = (uint*)((byte*)dest.Scan0 + (top + y) * dest.Stride) + left;
                    for (int x = 0; x < bounds.Width; x++)
                        if (old[x] != current[x] && output[x] == old[x]) output[x] = current[x];
                }
            }
            finally { after.UnlockBits(b); }
        }
        finally { before.UnlockBits(a); }
    }

    public bool FinishInto(SD.Bitmap output, SD.Bitmap? endpoint = null, bool horizontal = false)
    {
        if (_handle == 0 || winshot_scroll_finish(Interlocked.Exchange(ref _handle, 0), out var result) != 0)
            return false;
        try
        {
            if (result.Width != output.Width || result.Height != output.Height ||
                result.Stride != result.Width * 4 || result.Pixels.Length != result.Stride * result.Height)
                return false;
            CopyRaster(result, output, endpoint, horizontal);
            return true;
        }
        finally { winshot_buffer_free(result.Pixels); }
    }

    private unsafe void CopyRaster(Raster result, SD.Bitmap output, SD.Bitmap? endpoint, bool horizontal)
    {
        var bounds = new SD.Rectangle(SD.Point.Empty, output.Size);
        var bits = output.LockBits(bounds, ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        try
        {
            for (int y = 0; y < bounds.Height; y++)
                System.Buffer.MemoryCopy((byte*)result.Pixels.Data + y * (long)result.Stride,
                    (byte*)bits.Scan0 + y * bits.Stride, bounds.Width * 4, bounds.Width * 4);
            if (_beforeRefresh != null && endpoint != null)
                Refresh(bits, _beforeRefresh, endpoint, horizontal);
        }
        finally { output.UnlockBits(bits); }
    }

    public void Dispose()
    {
        ClearRefresh();
        if (_handle != 0) winshot_scroll_free(Interlocked.Exchange(ref _handle, 0));
    }
}
