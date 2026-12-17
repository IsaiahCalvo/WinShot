using System.Runtime.InteropServices;

namespace WinShot.Core;

/// <summary>Small ABI surface shared by the Windows-only features. Slots 0-2 are
/// IUnknown, 3-5 are IInspectable. Every returned ComPtr owns one reference.</summary>
internal static class NativeWinRt
{
    [DllImport("combase.dll")] private static extern int RoInitialize(int type);
    [DllImport("combase.dll")] private static extern void RoUninitialize();
    [DllImport("combase.dll")] private static extern int CoIncrementMTAUsage(out nint cookie);
    [DllImport("combase.dll")] private static extern int RoGetActivationFactory(nint name, in Guid iid, out nint factory);
    [DllImport("combase.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int WindowsCreateString(string value, int length, out nint handle);
    [DllImport("combase.dll")] private static extern int WindowsDuplicateString(nint source, out nint copy);
    [DllImport("combase.dll")] private static extern int WindowsDeleteString(nint handle);
    [DllImport("combase.dll")] private static extern nint WindowsGetStringRawBuffer(nint handle, out int length);

    // Keep the shared MTA alive for cached agile objects between thread-pool jobs.
    static NativeWinRt() => Check(CoIncrementMTAUsage(out _));

    internal static void Check(int hr)
    {
        if (hr < 0) Marshal.ThrowExceptionForHR(hr, -1);
    }

    internal readonly struct HString : IDisposable
    {
        internal readonly nint Value;
        internal HString(string text) => Check(WindowsCreateString(text, text.Length, out Value));
        internal HString(nint borrowed) => Check(WindowsDuplicateString(borrowed, out Value));
        public void Dispose() => WindowsDeleteString(Value);
    }

    internal static ComPtr Factory(string name, string iid)
    {
        using var id = new HString(name);
        int hr = RoInitialize(Thread.CurrentThread.GetApartmentState() == ApartmentState.STA ? 0 : 1);
        if (hr != unchecked((int)0x80010106)) Check(hr); // already in another apartment
        try
        {
            Check(RoGetActivationFactory(id.Value, new Guid(iid), out var result));
            return new(result);
        }
        finally { if (hr >= 0) RoUninitialize(); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapPlane
    {
        internal int StartIndex, Width, Height, Stride;
    }

    // ISoftwareBitmapFactory.CreateWithAlpha(Bgra8, width, height, Ignore).
    // Copy once into the final plane. Release both locks before OCR sees it.
    internal static unsafe ComPtr CreateBgraBitmap(ReadOnlySpan<byte> pixels, int width, int height)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        int rowBytes = checked(width * 4);
        pixels = pixels[..checked(rowBytes * height)];
        using var factory = Factory("Windows.Graphics.Imaging.SoftwareBitmap", "C99FEB69-2D62-4D47-A6B3-4FDB6A07FDF8");
        nint ptr;
        Check(((delegate* unmanaged[Stdcall]<nint, int, int, int, int, nint*, int>)factory[7])(
            factory.Ptr, 87, width, height, 2, &ptr));
        var bitmap = new ComPtr(ptr);
        try
        {
            var buffer = bitmap.Indexed(15, 2); // LockBuffer(Write)
            try
            {
                BitmapPlane plane;
                Check(((delegate* unmanaged[Stdcall]<nint, int, BitmapPlane*, int>)buffer[7])(
                    buffer.Ptr, 0, &plane));
                using var memory = buffer.Query("FBC4DD2A-245B-11E4-AF98-689423260CF8"); // IMemoryBuffer
                var reference = memory.Object(6);
                try
                {
                    using var access = reference.Query("5B0D3235-4DBA-4D44-865E-8F1D0E4FD04D"); // IMemoryBufferByteAccess
                    byte* data;
                    uint capacity;
                    Check(((delegate* unmanaged[Stdcall]<nint, byte**, uint*, int>)access[3])(
                        access.Ptr, &data, &capacity));
                    long end = plane.StartIndex + (long)(height - 1) * plane.Stride + rowBytes;
                    if (data == null || plane.Width != width || plane.Height != height ||
                        plane.StartIndex < 0 || plane.Stride < rowBytes || end > capacity)
                        throw new InvalidOperationException("Invalid SoftwareBitmap plane.");
                    data += plane.StartIndex;
                    if (plane.Stride == rowBytes)
                        pixels.CopyTo(new Span<byte>(data, pixels.Length));
                    else
                        for (int y = 0; y < height; y++)
                            pixels.Slice(y * rowBytes, rowBytes).CopyTo(new Span<byte>(data + (long)y * plane.Stride, rowBytes));
                }
                finally { reference.Close(); }
            }
            finally { buffer.Close(); }
            return bitmap;
        }
        catch
        {
            bitmap.Close();
            throw;
        }
    }

    internal static ComPtr Activate(string name, string iid)
    {
        using var factory = Factory(name, "00000035-0000-0000-C000-000000000046");
        using var instance = factory.Object(6);
        return instance.Query(iid);
    }

    internal sealed class ComPtr : IDisposable
    {
        private nint _ptr;
        internal ComPtr(nint ptr) => _ptr = ptr;
        internal nint Ptr => _ptr;
        internal unsafe nint this[int slot] => _ptr == 0
            ? throw new InvalidOperationException("The native interface is unavailable.")
            : (*(nint**)_ptr)[slot];

        // The finalizer is a safety net for shared objects (notably the cached OCR
        // engine) which may still be in use when another thread changes language.
        ~ComPtr() => Release();
        private void Release()
        {
            nint ptr = Interlocked.Exchange(ref _ptr, 0);
            if (ptr != 0) Marshal.Release(ptr);
        }

        public void Dispose()
        {
            Release();
            GC.SuppressFinalize(this);
        }

        internal void Close()
        {
            try
            {
                using var closable = Query("30D5A829-7FA4-4026-83BB-D75BAE4EA99E");
                closable.Call(6);
            }
            catch (COMException) { /* already closed or device lost */ }
            finally { Dispose(); }
        }

        internal ComPtr Query(string iid)
        {
            Guid id = new(iid);
            Check(Marshal.QueryInterface(_ptr, ref id, out var result));
            GC.KeepAlive(this);
            return new(result);
        }

        internal unsafe T Get<T>(int slot) where T : unmanaged
        {
            T result = default;
            Check(((delegate* unmanaged[Stdcall]<nint, void*, int>)this[slot])(_ptr, &result));
            GC.KeepAlive(this);
            return result;
        }

        internal ComPtr Object(int slot) => new(Get<nint>(slot));

        internal unsafe ComPtr Object(int slot, nint arg)
        {
            nint result;
            Check(((delegate* unmanaged[Stdcall]<nint, nint, nint*, int>)this[slot])(_ptr, arg, &result));
            GC.KeepAlive(this);
            return new(result);
        }

        internal unsafe ComPtr Indexed(int slot, int index)
        {
            nint result;
            Check(((delegate* unmanaged[Stdcall]<nint, int, nint*, int>)this[slot])(_ptr, index, &result));
            GC.KeepAlive(this);
            return new(result);
        }

        internal unsafe void Call(int slot)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, int>)this[slot])(_ptr));
            GC.KeepAlive(this);
        }

        internal unsafe void Set(int slot, int value)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, int, int>)this[slot])(_ptr, value));
            GC.KeepAlive(this);
        }

        internal unsafe void Set(int slot, uint value)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, uint, int>)this[slot])(_ptr, value));
            GC.KeepAlive(this);
        }

        internal unsafe void Set(int slot, nint value)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, nint, int>)this[slot])(_ptr, value));
            GC.KeepAlive(this);
        }

        internal unsafe void Set(int slot, long value)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, long, int>)this[slot])(_ptr, value));
            GC.KeepAlive(this);
        }

        internal unsafe void Set(int slot, byte value)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, byte, int>)this[slot])(_ptr, value));
            GC.KeepAlive(this);
        }

        internal unsafe void Set(int slot, double value)
        {
            Check(((delegate* unmanaged[Stdcall]<nint, double, int>)this[slot])(_ptr, value));
            GC.KeepAlive(this);
        }

        internal string Text(int slot)
        {
            nint handle = Get<nint>(slot);
            try
            {
                nint chars = WindowsGetStringRawBuffer(handle, out int length);
                return length == 0 ? "" : Marshal.PtrToStringUni(chars, length)!;
            }
            finally { WindowsDeleteString(handle); }
        }

        internal void SetText(int slot, string value)
        {
            using var text = new HString(value);
            Set(slot, text.Value);
        }

        internal void SetHandler<T>(int slot, T handler) where T : class
        {
            using var pointer = new ComPtr(Marshal.GetComInterfaceForObject(handler, typeof(T)));
            Set(slot, pointer.Ptr);
        }

        internal void Cancel()
        {
            using var info = Query(AsyncInfo);
            info.Call(9);
        }
    }

    private const string AsyncInfo = "00000036-0000-0000-C000-000000000046";

    // Cold operations (file access, permission and export). Never block a UI
    // thread. GetResults propagates the original HRESULT for failed operations.
    private static async Task WaitAsync(ComPtr operation)
    {
        using var info = operation.Query(AsyncInfo);
        int status;
        while ((status = info.Get<int>(7)) == 0)
            await Task.Delay(1);
        if (status == 2) throw new OperationCanceledException();
    }

    internal static async Task ActionAsync(ComPtr action)
    {
        using (action)
        {
            await WaitAsync(action);
            action.Call(8); // IAsyncAction.GetResults
        }
    }

    internal static async Task<ComPtr> ResultAsync(ComPtr operation)
    {
        using (operation)
        {
            await WaitAsync(operation);
            return operation.Object(8);
        }
    }

    internal static async Task<int> StatusAsync(ComPtr operation, bool progress = false)
    {
        await WaitAsync(operation);
        return operation.Get<int>(progress ? 10 : 8);
    }

    internal static Task<ComPtr> FileAsync(string path)
    {
        using var factory = Factory("Windows.Storage.StorageFile", "5984C710-DAF2-43C8-8BB4-A4D3EACFD03F");
        using var name = new HString(path);
        return ResultAsync(factory.Object(6, name.Value));
    }
}
