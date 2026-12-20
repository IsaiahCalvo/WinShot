using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Core;
using static WinShot.Core.NativeWinRt;

namespace WinShot.Recording;

/// <summary>The reader and compositor exchange ownership of complete frames.
/// A slow camera never holds up the desktop capture thread.</summary>
internal sealed unsafe class NativeWebcamCapture : IDisposable
{
    private const int Video = -4;
    private static readonly Guid Link = new("58F0AAD8-22BF-4F8A-BB3D-D2C4978C6E2F");
    private static readonly Guid Friendly = new("60D0E559-52F8-4FA2-BBCE-ACDB34A8EC01");
    [DllImport("mf.dll")] private static extern int MFEnumDeviceSources(nint options, out nint devices, out int count);
    [DllImport("mf.dll")] private static extern int MFCreateDeviceSource(nint options, out nint source);
    [DllImport("mfreadwrite.dll")] private static extern int MFCreateSourceReaderFromMediaSource(
        nint source, nint options, out nint reader);

    private static ComPtr CameraAttributes()
    {
        var options = RecordingMedia.Attributes(2);
        try
        {
            RecordingMedia.SetGuid(options, new("C60AC5FE-252A-478F-A0EF-BC8FA5F7CAD3"),
                new("8AC3587A-4AE7-42D8-99E0-0A6013EEF90F"));
            return options;
        }
        catch { options.Dispose(); throw; }
    }

    private static string Text(ComPtr device, Guid key)
    {
        nint ptr;
        int length;
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int*, int>)device[13])(device.Ptr, &key, &ptr, &length));
        try { return Marshal.PtrToStringUni(ptr, length)!; }
        finally { Marshal.FreeCoTaskMem(ptr); }
    }

    internal static IReadOnlyList<RecordingDevice> EnumerateVideoCaptureDevices()
    {
        using var media = new RecordingMedia();
        using var options = CameraAttributes();
        Check(MFEnumDeviceSources(options.Ptr, out var array, out var count));
        var devices = (nint*)array;
        try
        {
            var results = new List<RecordingDevice>();
            for (int i = 0; i < count; i++)
            {
                using var device = new ComPtr(devices[i]);
                devices[i] = 0;
                try { results.Add(new(Text(device, Link), Text(device, Friendly))); }
                catch (Exception ex) { Log.Error("Cannot read camera properties", ex); }
            }
            return results;
        }
        finally
        {
            for (int i = 0; i < count; i++)
                if (devices[i] != 0) Marshal.Release(devices[i]);
            Marshal.FreeCoTaskMem(array);
        }
    }

    private readonly Thread _thread;
    private readonly object _gate = new();
    private volatile bool _stop;
    private ComPtr? _source;
    private Bitmap? _pending, _current;
    internal volatile bool Paused;

    internal NativeWebcamCapture(string? selection)
    {
        _thread = new Thread(() => Run(selection)) { IsBackground = true, Name = "WinShot camera" };
        _thread.Start();
    }

    private void Run(string? selection)
    {
        try
        {
            using var media = new RecordingMedia();
            var devices = EnumerateVideoCaptureDevices();
            if (devices.Count == 0 || _stop) return;
            string id = devices.FirstOrDefault(d => string.Equals(d.DeviceName, selection,
                StringComparison.OrdinalIgnoreCase)).DeviceName ?? devices[0].DeviceName;
            using var options = CameraAttributes();
            Guid link = Link;
            fixed (char* name = id)
                Check(((delegate* unmanaged[Stdcall]<nint, Guid*, char*, int>)options[25])(options.Ptr, &link, name));
            Check(MFCreateDeviceSource(options.Ptr, out var ptr));
            using var source = new ComPtr(ptr);
            lock (_gate) _source = source;
            try
            {
                if (!_stop) ReadFrames(source);
            }
            finally { ShutdownSource(); }
        }
        catch (Exception ex)
        {
            if (!_stop) Log.Error("Camera unavailable. Continuing without webcam", ex);
        }
    }

    private void ReadFrames(ComPtr source)
    {
        using var options = RecordingMedia.Attributes(1);
        RecordingMedia.Set(options, new("FB394F3D-CCF1-42EE-BBB3-F9B845D5681D"), 1);
        Check(MFCreateSourceReaderFromMediaSource(source.Ptr, options.Ptr, out var ptr));
        using var reader = new ComPtr(ptr);
        using var rgb = RecordingMedia.Type(true, RecordingMedia.Rgb32);
        Check(((delegate* unmanaged[Stdcall]<nint, int, nint, nint, int>)reader[7])(ptr, Video, 0, rgb.Ptr));
        int width = 0, height = 0, stride = 0;
        while (!_stop)
        {
            if (Paused) { Thread.Sleep(20); continue; }
            int flags;
            nint frame;
            Check(((delegate* unmanaged[Stdcall]<nint, int, int, int*, int*, long*, nint*, int>)reader[9])(
                ptr, Video, 0, null, &flags, null, &frame));
            using var sample = new ComPtr(frame);
            if ((flags & 3) != 0 || _stop) break;
            if (frame == 0 || Paused) continue;
            if (width == 0 || (flags & 0x20) != 0)
            {
                using var type = reader.Indexed(6, Video);
                Guid sizeKey = RecordingMedia.FrameSize, strideKey = RecordingMedia.Stride;
                long size;
                Check(((delegate* unmanaged[Stdcall]<nint, Guid*, long*, int>)type[8])(type.Ptr, &sizeKey, &size));
                width = (int)(size >> 32);
                height = (int)size;
                if (((delegate* unmanaged[Stdcall]<nint, Guid*, int*, int>)type[7])(type.Ptr, &strideKey, &stride) < 0)
                    stride = checked(-4 * width);
                if (width <= 0 || height <= 0 || Math.Abs(stride) < checked(width * 4))
                    throw new InvalidOperationException("Invalid camera format.");
            }
            using var buffer = sample.Object(41);
            nint data;
            int length;
            Check(((delegate* unmanaged[Stdcall]<nint, nint*, int*, int*, int>)buffer[3])(buffer.Ptr, &data, null, &length));
            try
            {
                if ((long)Math.Abs(stride) * height > length) continue;
                if (stride < 0) data += (height - 1) * -stride;
                using var view = new Bitmap(width, height, stride, PixelFormat.Format32bppRgb, data);
                var copy = view.Clone(new Rectangle(0, 0, width, height), PixelFormat.Format32bppRgb);
                Interlocked.Exchange(ref _pending, copy)?.Dispose();
            }
            finally { buffer.Call(4); }
        }
    }

    internal Bitmap? CurrentFrame()
    {
        if (Interlocked.Exchange(ref _pending, null) is { } next)
        {
            _current?.Dispose();
            _current = next;
        }
        return _current;
    }

    internal static (Rectangle Visible, Rectangle Image, int Radius) Placement(
        Size canvas, RecordingWebcamOverlayLayout layout, Size frame)
    {
        int x = layout.Position.EndsWith("right", StringComparison.Ordinal)
            ? canvas.Width - layout.Width - layout.OffsetPx : layout.OffsetPx;
        int y = layout.Position.StartsWith("bottom", StringComparison.Ordinal)
            ? canvas.Height - layout.Height - layout.OffsetPx : layout.OffsetPx;
        var box = new Rectangle(Math.Clamp(x, 0, canvas.Width - layout.Width),
            Math.Clamp(y, 0, canvas.Height - layout.Height), layout.Width, layout.Height);
        double sx = box.Width / (double)frame.Width, sy = box.Height / (double)frame.Height;
        double scale = layout.IsFullscreen ? Math.Max(sx, sy) : Math.Min(sx, sy);
        int w = Math.Max(1, (int)Math.Round(frame.Width * scale)), h = Math.Max(1, (int)Math.Round(frame.Height * scale));
        var image = new Rectangle(box.X + (box.Width - w) / 2, box.Y + (box.Height - h) / 2, w, h);
        var visible = Rectangle.Intersect(box, image);
        return (visible, image, layout.IsFullscreen ? 0 : Math.Min(8, Math.Min(visible.Width, visible.Height) / 2));
    }

    internal static void Composite(Graphics g, Size canvas, RecordingWebcamOverlayLayout layout, Bitmap frame)
    {
        var (visible, image, radius) = Placement(canvas, layout, frame.Size);
        var state = g.Save();
        try
        {
            if (radius == 0) g.SetClip(visible);
            else
            {
                using var mask = new System.Drawing.Drawing2D.GraphicsPath();
                int diameter = radius * 2;
                mask.AddArc(visible.Left, visible.Top, diameter, diameter, 180, 90);
                mask.AddArc(visible.Right - diameter, visible.Top, diameter, diameter, 270, 90);
                mask.AddArc(visible.Right - diameter, visible.Bottom - diameter, diameter, diameter, 0, 90);
                mask.AddArc(visible.Left, visible.Bottom - diameter, diameter, diameter, 90, 90);
                mask.CloseFigure();
                g.SetClip(mask);
            }
            g.DrawImage(frame, image);
        }
        finally { g.Restore(state); }
    }

    private void ShutdownSource()
    {
        lock (_gate)
        {
            if (_source is null) return;
            try { _source.Call(12); } // IMFMediaSource.Shutdown unblocks a pending ReadSample
            catch (COMException) { } // reader already shut down
            finally { _source = null; }
        }
    }

    public void Dispose()
    {
        _stop = true;
        ShutdownSource();
        _thread.Join();
        _pending?.Dispose();
        _current?.Dispose();
    }
}
