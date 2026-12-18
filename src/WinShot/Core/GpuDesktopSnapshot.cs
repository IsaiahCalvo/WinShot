using System.Drawing;
using System.Drawing.Imaging;
using static WinShot.Core.NativeDxgi;

namespace WinShot.Core;

/// <summary>Physical screen pixels. Each plane owns its references even if a display
/// change tears down the duplication cache while a selection is still open.</summary>
internal sealed class GpuDesktopSnapshot : IDisposable
{
    // The cache owns one reference. A snapshot borrows an immutable version:
    // an overlapping capture must allocate a replacement, while the common
    // case (previous selector already parked) reuses its DEFAULT allocation.
    internal sealed class Frame : IDisposable
    {
        private nint _texture;
        private int _readers;
        internal nint Texture => _texture;

        internal void Copy(nint device, nint context, Rectangle bounds, nint source)
        {
            if (_texture == 0 || Volatile.Read(ref _readers) > 0)
            {
                nint next = ShaderTexture(device, bounds.Width, bounds.Height);
                ReleaseCom(ref _texture);
                _texture = next;
            }
            CopyResource(context, _texture, source);
        }

        internal void Acquire() => Interlocked.Increment(ref _readers);
        internal void Release() => Interlocked.Decrement(ref _readers);
        public void Dispose() => ReleaseCom(ref _texture);
    }

    internal sealed class Plane : IDisposable
    {
        internal readonly Rectangle Bounds;
        internal readonly object Sync;
        internal nint Device, Context, Texture;

        private Frame? _frame;

        internal Plane(Rectangle bounds, object sync, nint device, nint context, nint texture, Frame? frame)
        {
            Bounds = bounds;
            Sync = sync;
            Device = Retain(device);
            Context = Retain(context);
            Texture = Retain(texture);
            _frame = frame;
            frame?.Acquire();
        }

        public void Dispose()
        {
            ReleaseCom(ref Texture);
            Interlocked.Exchange(ref _frame, null)?.Release();
            ReleaseCom(ref Context);
            ReleaseCom(ref Device);
        }
    }

    private readonly Dictionary<Rectangle, Plane> _planes = [];
    internal long ReadbackBytes { get; private set; }
    internal Plane this[Rectangle bounds] => _planes[bounds];

    internal void Add(Rectangle bounds, object sync, nint device, nint context, nint texture, Frame? frame = null)
    {
        if (_planes.ContainsKey(bounds)) return;
        var plane = new Plane(bounds, sync, device, context, texture, frame);
        try { _planes.Add(bounds, plane); }
        catch { plane.Dispose(); throw; }
    }

    // Rectangles use signed desktop coordinates, never logical DPI units or
    // offsets relative to the first display. Gaps in the desktop remain black.
    internal Bitmap ReadBackCrop(Rectangle virtualRect)
    {
        ObjectDisposedException.ThrowIf(_planes.Count == 0, this);
        var result = new Bitmap(virtualRect.Width, virtualRect.Height, PixelFormat.Format32bppRgb);
        try
        {
            var data = result.LockBits(new Rectangle(Point.Empty, result.Size),
                ImageLockMode.WriteOnly, result.PixelFormat);
            try
            {
                foreach (var plane in _planes.Values)
                {
                    var hit = Rectangle.Intersect(virtualRect, plane.Bounds);
                    if (hit.Width <= 0 || hit.Height <= 0) continue;
                    uint x = (uint)(hit.Left - plane.Bounds.Left), y = (uint)(hit.Top - plane.Bounds.Top);
                    uint w = (uint)hit.Width, h = (uint)hit.Height;
                    using var stage = new StagingTexture(plane.Device, w, h, Bgra);
                    lock (plane.Sync)
                    {
                        CopySubresourceRegion(plane.Context, stage.Pointer, plane.Texture, new Box
                        {
                            Left = x, Top = y, Right = x + w, Bottom = y + h, Back = 1
                        });
                        var mapped = Map(plane.Context, stage.Pointer);
                        try
                        {
                            DesktopDuplicationCapture.CopyMappedRows(mapped.DataPointer, (int)mapped.RowPitch,
                                data, virtualRect, hit, hit);
                            ReadbackBytes += 4L * w * h;
                        }
                        finally { Unmap(plane.Context, stage.Pointer); }
                    }
                }
            }
            finally { result.UnlockBits(data); }
            return result;
        }
        catch { result.Dispose(); throw; }
    }

    public void Dispose()
    {
        foreach (var plane in _planes.Values) plane.Dispose();
        _planes.Clear();
    }
}
