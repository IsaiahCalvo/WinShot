using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Core;
using static WinShot.Core.NativeDxgi;
using static WinShot.Core.NativeWinRt;

namespace WinShot.Recording;

internal sealed record NativeRecordingOptions(
    RecordingDisplayComposition Composition, Size Output, int Fps, int Quality,
    bool CaptureCursor = false, RecordingAudioSelection Audio = default,
    bool ForceMono = false, string? Microphone = null,
    RecordingWebcamOverlayLayout? Webcam = null, string? Camera = null);

/// <summary>Media Foundation attributes shared by the source reader and sink writer.
/// The first 33 slots of IMFMediaType, IMFActivate and IMFSample include IMFAttributes.</summary>
internal sealed unsafe class RecordingMedia : IDisposable
{
    internal static readonly Guid FrameSize = new("1652C33D-D6B2-4012-B834-72030849A37D");
    internal static readonly Guid Stride = new("644B4E48-1E02-4516-B0EB-C01CA9D49AC6");
    internal const int Rgb32 = 22;
    [DllImport("mfplat.dll")] private static extern int MFStartup(int version, int flags);
    [DllImport("mfplat.dll")] private static extern int MFShutdown();
    [DllImport("mfplat.dll")] private static extern int MFCreateAttributes(out nint attributes, int count);
    [DllImport("mfplat.dll")] private static extern int MFCreateMediaType(out nint type);

    internal RecordingMedia() => Check(MFStartup(0x20070, 0));
    public void Dispose() => MFShutdown();

    internal static ComPtr Attributes(int count)
    {
        Check(MFCreateAttributes(out var value, count));
        return new(value);
    }

    internal static ComPtr Type(bool video, int subtype)
    {
        Check(MFCreateMediaType(out var value));
        var type = new ComPtr(value);
        try
        {
            SetGuid(type, new("48EBA18E-F8C9-4687-BF11-0A74C9F96A8F"),
                MediaGuid(video ? 0x73646976 : 0x73647561));
            SetGuid(type, new("F7E34C9A-42E8-4714-B74B-CB29D72C35E5"), MediaGuid(subtype));
            return type;
        }
        catch { type.Dispose(); throw; }
    }

    private static Guid MediaGuid(int code) => new(code, 0, 0x10, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71);

    internal static void SetGuid(ComPtr a, Guid key, Guid value) =>
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, Guid*, int>)a[24])(a.Ptr, &key, &value));

    internal static void Set(ComPtr a, Guid key, int value) =>
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, int, int>)a[21])(a.Ptr, &key, value));

    internal static void Pair(ComPtr a, Guid key, int high, int low) =>
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, long, int>)a[22])(
            a.Ptr, &key, ((long)high << 32) | (uint)low));
}

internal sealed unsafe class Mp4Writer : IDisposable
{
    [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MFCreateSinkWriterFromURL(string path, nint stream, nint options, out nint writer);
    [DllImport("mfplat.dll")] private static extern int MFCreateSample(out nint sample);
    [DllImport("mfplat.dll")] private static extern int MFCreateMemoryBuffer(int length, out nint buffer);
    [DllImport("mfplat.dll")] private static extern int MFCreateVideoSampleAllocatorEx(in Guid iid, out nint allocator);

    private readonly ComPtr _writer;
    private ComPtr? _rgbPool;
    private readonly int _video, _audio;
    private readonly Size _size;

    internal static Mp4Writer Open(string path, Size size, int fps, int quality, bool audio)
    {
        try { return new(path, size, fps, quality, audio, hardware: true); }
        catch (Exception ex) when (ex is COMException or ArgumentException)
        {
            Log.Error("Hardware transform negotiation failed. Retrying with the Windows software encoder", ex);
            return new(path, size, fps, quality, audio, hardware: false);
        }
    }

    internal static Mp4Writer OpenGpu(string path, Size size, int fps, int quality, bool audio, nint manager) =>
        new(path, size, fps, quality, audio, true, manager);

    internal bool HardwareEncoder { get; }
    internal string? HardwareVendor { get; private set; }
    internal int PooledRgbFrames { get; private set; }
    internal long CopiedVideoBytes { get; private set; }

    private Mp4Writer(string path, Size size, int fps, int quality, bool audio, bool hardware, nint manager = 0)
    {
        _size = size;
        using var attributes = RecordingMedia.Attributes(4);
        if (manager != 0)
        {
            Guid key = new("ec822da2-e1e9-4b29-a0d8-563c719f5269"); // MF_SINK_WRITER_D3D_MANAGER
            Check(((delegate* unmanaged[Stdcall]<nint, Guid*, nint, int>)attributes[27])(attributes.Ptr, &key, manager));
        }
        RecordingMedia.Set(attributes, new("A634A91C-822B-41B9-A494-4DE4643612B0"), hardware ? 1 : 0);
        RecordingMedia.Set(attributes, new("08B845D8-2B74-4AFE-9D53-BE16D2D5AE4F"), 1); // no throttling
        RecordingMedia.Set(attributes, new("9C27891A-ED7A-40E1-88E8-B22727A024EE"), 1); // low latency
        Check(MFCreateSinkWriterFromURL(path, 0, attributes.Ptr, out var writer));
        _writer = new(writer);
        try
        {
            using var h264 = RecordingMedia.Type(true, 0x34363248);
            using var input = RecordingMedia.Type(true, manager == 0 ? RecordingMedia.Rgb32 : 0x3231564E);
            foreach (var type in new[] { h264, input })
            {
                if (manager != 0)
                {
                    RecordingMedia.Set(type, new("3e23d450-2c75-4d25-a00e-b91670d12327"), UsesBt709(size.Height) ? 1 : 2);
                    RecordingMedia.Set(type, new("c21b8ee5-b956-4071-8daf-325edf5cab11"), 2); // 16-235
                }
                RecordingMedia.Pair(type, RecordingMedia.FrameSize, size.Width, size.Height);
                RecordingMedia.Pair(type, new("C459A2E8-3D2C-4E44-B132-FEE5156C7BB0"), fps, 1);
                RecordingMedia.Pair(type, new("C6376A1E-8D0A-4027-BE45-6D9A0AD39BB6"), 1, 1);
                RecordingMedia.Set(type, new("E2724BB8-E676-4806-B4B2-A8D6EFB44CCD"), 2); // progressive
            }
            double bitsPerPixel = 0.04 + 0.25 * Math.Pow(Math.Clamp(quality, 1, 100) / 100d, 2);
            int bitrate = (int)Math.Clamp(bitsPerPixel * size.Width * size.Height * fps, 300_000, 100_000_000);
            RecordingMedia.Set(h264, new("20332624-FB0D-4D9E-BD0D-CBF6786C102E"), bitrate);
            RecordingMedia.Set(h264, new("AD76A80B-2D5C-4E0B-B375-64E520137036"), 77); // Main
            if (manager == 0) RecordingMedia.Set(input, RecordingMedia.Stride, -4 * size.Width); // bottom-up DIB
            _video = AddStream(h264, input);
            if (manager == 0) CreateCpuPool(input);
            if (audio)
            {
                using var aac = RecordingMedia.Type(false, 0x1610);
                using var pcm = RecordingMedia.Type(false, 1);
                foreach (var type in new[] { aac, pcm })
                {
                    RecordingMedia.Set(type, new("37E48BF5-645E-4C5B-89DE-ADA9E29B696A"), 2);
                    RecordingMedia.Set(type, new("5FAEEAE7-0290-4C31-9E8A-C534F68D9DBA"), 48000);
                    RecordingMedia.Set(type, new("F2DEB57F-40FA-4764-AA33-ED4F2D1FF669"), 16);
                    RecordingMedia.Set(type, new("1AAB75C8-CFEF-451C-AB95-AC034B8E1731"), type == aac ? 24000 : 192000);
                }
                RecordingMedia.Set(pcm, new("322DE230-9EEB-43BD-AB7A-FF412251541D"), 4);
                _audio = AddStream(aac, pcm);
            }
            _writer.Call(5); // BeginWriting
            if (manager != 0)
            {
                HardwareEncoder = HasDirectHardwareEncoder();
                if (!HardwareEncoder) throw new NotSupportedException("No direct D3D11 hardware H.264 encoder.");
            }
        }
        catch { Dispose(); throw; }
    }

    private bool HasDirectHardwareEncoder()
    {
        // Inspect the actual first transform, since enabling hardware alone also permits software.
        using var writer = _writer.Query("588d72ab-5bc1-496a-8714-b70617141b25");
        Guid category;
        nint ptr;
        Check(((delegate* unmanaged[Stdcall]<nint, int, int, Guid*, nint*, int>)writer[14])(
            writer.Ptr, _video, 0, &category, &ptr));
        using var encoder = new ComPtr(ptr);
        using var attributes = encoder.Object(8);
        static string? ReadString(ComPtr attrs, Guid key)
        {
            nint str;
            int length;
            if (((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int*, int>)attrs[13])(
                attrs.Ptr, &key, &str, &length) < 0) return null;
            try { return Marshal.PtrToStringUni(str, length); }
            finally { Marshal.FreeCoTaskMem(str); }
        }
        HardwareVendor = ReadString(attributes, new("3aecb0cc-035b-4bcc-8185-2b8d551ef3af"));
        static bool Enabled(ComPtr attrs, Guid key)
        {
            int value;
            return ((delegate* unmanaged[Stdcall]<nint, Guid*, int*, int>)attrs[7])(attrs.Ptr, &key, &value) >= 0 && value != 0;
        }
        return category == new Guid("f79eac7d-e545-4387-bdee-d647d7bde42a") &&
            !string.IsNullOrEmpty(ReadString(attributes, new("2fb866ac-b078-4942-ab6c-003d05cda674"))) && // hardware URL
            Enabled(attributes, new("206b4fc8-fcf9-4c51-afe3-9764369e33a0")) && // MF_SA_D3D11_AWARE
            Enabled(attributes, new("f81a699a-649a-497d-8c73-29f8fed6ad7a")); // MF_TRANSFORM_ASYNC
    }

    private void CreateCpuPool(ComPtr input)
    {
        // Let MF recycle the backing memory only after its last consumer releases
        // the sample. Older Windows versions can still use plain memory buffers.
        if (MFCreateVideoSampleAllocatorEx(new Guid("545b3a48-3283-4f62-866f-a62d8f598f9f"), out var ptr) < 0) return;
        var pool = new ComPtr(ptr);
        int hr = ((delegate* unmanaged[Stdcall]<nint, int, int, nint, nint, int>)pool[7])(
            ptr, 1, NativeScreenRecorder.CpuQueueLimit, 0, input.Ptr);
        if (hr < 0) pool.Dispose();
        else _rgbPool = pool;
    }

    private int AddStream(ComPtr output, ComPtr input)
    {
        int index;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, int*, int>)_writer[3])(_writer.Ptr, output.Ptr, &index));
        Check(((delegate* unmanaged[Stdcall]<nint, int, nint, nint, int>)_writer[4])(_writer.Ptr, index, input.Ptr, 0));
        return index;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Statistics
    {
        internal int Size;
        internal long ReceivedTime, EncodedTime, ProcessedTime, LastTick, LastRequest;
        internal long Received, Encoded, Processed, Ticks;
        internal uint QueuedBytes;
        internal long ProcessedBytes;
        internal uint Requests, ReceivedRate, EncodedRate, ProcessedRate;
    }

    internal (long Encoded, long Pending) VideoProgress()
    {
        var stats = new Statistics { Size = sizeof(Statistics) };
        Check(((delegate* unmanaged[Stdcall]<nint, int, Statistics*, int>)_writer[13])(_writer.Ptr, _video, &stats));
        return (stats.Encoded, stats.Received - stats.Encoded);
    }

    internal void Video(Bitmap image, long time, long duration)
    {
        var data = image.LockBits(new Rectangle(Point.Empty, _size), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try
        {
            int bytes = checked(_size.Width * 4);
            Write(_video, time, duration, data.Scan0 + (_size.Height - 1) * data.Stride, -data.Stride, bytes, _size.Height);
            CopiedVideoBytes += (long)bytes * _size.Height;
        }
        finally { image.UnlockBits(data); }
    }

    internal void Audio(ReadOnlySpan<short> pcm, long time, long duration)
    {
        fixed (short* data = pcm)
            Write(_audio, time, duration, (nint)data, 0, pcm.Length * 2, 1);
    }

    private void Write(int stream, long time, long duration, nint pixels, int stride, int bytes, int rows)
    {
        int length = checked(bytes * rows);
        if (stream == _video && _rgbPool != null)
        {
            nint ptr;
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint*, int>)_rgbPool[6])(_rgbPool.Ptr, &ptr);
            if (hr >= 0)
            {
                using var recycled = new ComPtr(ptr);
                using var rgb = recycled.Indexed(40, 0);
                CopyBuffer(rgb, pixels, stride, bytes, rows, length);
                Submit(stream, recycled, 0, time, duration);
                PooledRgbFrames++;
                return;
            }
        }
        Check(MFCreateMemoryBuffer(length, out var memory));
        using var buffer = new ComPtr(memory);
        CopyBuffer(buffer, pixels, stride, bytes, rows, length);
        Check(MFCreateSample(out var samplePtr));
        using var sample = new ComPtr(samplePtr);
        Submit(stream, sample, memory, time, duration);
    }

    private static void CopyBuffer(ComPtr buffer, nint pixels, int stride, int bytes, int rows, int length)
    {
        byte* dest;
        int capacity;
        Check(((delegate* unmanaged[Stdcall]<nint, byte**, int*, int*, int>)buffer[3])(buffer.Ptr, &dest, &capacity, null));
        try
        {
            if (capacity < length) throw new InvalidOperationException("Media buffer too small.");
            for (int y = 0; y < rows; y++, pixels += stride, dest += bytes)
                Buffer.MemoryCopy((void*)pixels, dest, bytes, bytes);
        }
        finally { buffer.Call(4); }
        buffer.Set(6, length);
    }

    [DllImport("mfplat.dll")] private static extern int MFCreateTrackedSample(out nint tracked);

    internal void Video(RecordingSurface surface, long time, long duration)
    {
        Check(MFCreateTrackedSample(out nint ptr));
        using var tracked = new ComPtr(ptr);
        using var sample = tracked.Query("c40a00f2-b93a-4d80-ae8c-5a1c634f58e4");
        surface.Track(tracked);
        // Pool textures only. Retaining a DXGI buffer can also retain its tracked sample.
        using var buffer = new ComPtr(SurfaceBuffer(surface.Texture));
        Submit(_video, sample, buffer.Ptr, time, duration);
    }

    private void Submit(int stream, ComPtr sample, nint memory, long time, long duration)
    {
        if (memory != 0) sample.Set(42, memory); // AddBuffer
        sample.Set(36, time);
        sample.Set(38, duration);
        Check(((delegate* unmanaged[Stdcall]<nint, int, nint, int>)_writer[6])(_writer.Ptr, stream, sample.Ptr));
        GC.KeepAlive(sample);
    }

    internal void Finish() => _writer.Call(11);
    public void Dispose()
    {
        _writer.Dispose();
        _rgbPool?.Dispose();
    }
}

[ComVisible(true), Guid("a27003cf-2354-4f2a-8d6a-ab7cff15437e"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IRecordingSampleCallback
{
    [PreserveSig] int GetParameters(nint flags, nint queue);
    [PreserveSig] int Invoke(nint result);
}

// An encoded frame count is not a release fence. Only IMFTrackedSample can
// return a surface to the producer after the async encoder drops its sample.
[ComVisible(true), ClassInterface(ClassInterfaceType.None)]
internal sealed class RecordingSurface : IRecordingSampleCallback, IDisposable
{
    internal nint Callback, Texture, View;
    internal volatile bool Busy;
    internal unsafe void Track(ComPtr tracked)
    {
        Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, int>)tracked[3])(tracked.Ptr, Callback, 0));
        Busy = true;
    }

    internal RecordingSurface(nint device, VideoProcessor processor, Size size)
    {
        Texture = RenderTexture(device, size.Width, size.Height, Nv12);
        try
        {
            View = processor.OutputView(Texture);
            Callback = Marshal.GetComInterfaceForObject(this, typeof(IRecordingSampleCallback));
        }
        catch { Dispose(); throw; }
    }

    public int GetParameters(nint flags, nint queue)
    {
        Marshal.WriteInt32(flags, 0);
        Marshal.WriteInt32(queue, 1);
        return 0;
    }
    public int Invoke(nint result) { Busy = false; return 0; }

    public void Dispose()
    {
        ReleaseCom(ref Callback);
        ReleaseCom(ref Texture);
        ReleaseCom(ref View);
    }
}

internal sealed class GpuRecordingPipeline : IDisposable
{
    internal const int Capacity = 6;
    private readonly List<RecordingSurface> _surfaces = new(Capacity);
    private readonly VideoProcessor _processor;
    private nint _device, _context, _manager, _canvas;
    internal nint Device => _device;
    internal nint Context => _context;
    internal nint Canvas => _canvas;
    internal nint Manager => _manager;
    internal uint RemainingDeviceReferences { get; private set; }

    internal GpuRecordingPipeline(nint adapter, Size crop, Size output, int fps)
    {
        if ((output.Width | output.Height) % 2 != 0) throw new NotSupportedException("NV12 requires even dimensions.");
        try
        {
            CreateVideoDevice(adapter, out _device, out _context);
            _manager = CreateVideoManager(_device);
            _canvas = RenderTexture(_device, crop.Width, crop.Height, Bgra);
            ClearTexture(_device, _context, _canvas, 0, 0, 0);
            _processor = new(_device, _context, _canvas, output.Width, output.Height, fps);
            for (int i = 0; i < Capacity; i++) _surfaces.Add(new(_device, _processor, output));
            _processor.Blit(_surfaces[0].View); // Reject unsupported conversions before opening the file.
        }
        catch { Dispose(); throw; }
    }

    internal bool Available => _surfaces.Exists(static s => !s.Busy);
    internal bool DeviceLost => DeviceRemoved(_device);

    internal void Write(Mp4Writer writer, long time, long duration)
    {
        var surface = _surfaces.Find(static s => !s.Busy) ?? throw new InvalidOperationException("No free NV12 surface.");
        _processor.Blit(surface.View);
        writer.Video(surface, time, duration);
    }

    public void Dispose()
    {
        foreach (var surface in _surfaces) surface.Dispose();
        _processor?.Dispose();
        ReleaseCom(ref _canvas);
        ReleaseCom(ref _manager);
        ReleaseCom(ref _context);
        if (_device != 0) RemainingDeviceReferences = ReleaseCom(ref _device);
    }
}

// All participating outputs must share one device. Copy only the intersection
// of each output into the persistent canvas, leaving gaps black between displays.
internal sealed class GpuDesktop : IDisposable
{
    private sealed class Tile : IDisposable
    {
        private Duplication _duplication;
        private readonly Box _box;
        private readonly uint _x, _y;

        internal Tile(nint output, GpuRecordingPipeline gpu, RecordingDisplaySource source, Rectangle area, Rectangle crop)
        {
            _x = (uint)(area.X - crop.X);
            _y = (uint)(area.Y - crop.Y);
            _box = new Box
            {
                Left = (uint)(area.Left - source.CanvasPosition.X), Top = (uint)(area.Top - source.CanvasPosition.Y),
                Right = (uint)(area.Right - source.CanvasPosition.X), Bottom = (uint)(area.Bottom - source.CanvasPosition.Y),
                Back = 1
            };
            _duplication = new(output, gpu.Device);
            try
            {
                var mode = _duplication.GetDesc().Mode;
                if (mode.Width != source.Bounds.Width || mode.Height != source.Bounds.Height || mode.Format != Bgra)
                    throw new NotSupportedException("Display mode changed.");
                Refresh(gpu, seed: true);
            }
            catch { Dispose(); throw; }
        }

        internal void Refresh(GpuRecordingPipeline gpu, bool seed = false)
        {
            int hr = _duplication.AcquireNextFrame(seed ? 150u : 0, out var info, out var resource);
            if (!seed && DesktopDuplicationCapture.KeepsLastFrame((uint)hr)) return;
            Check(hr);
            nint texture = 0;
            try
            {
                if (!seed && info.LastPresentTime == 0) return;
                texture = QueryTexture(resource);
                CopyRegion(gpu.Context, gpu.Canvas, _x, _y, texture, _box);
            }
            finally
            {
                ReleaseCom(ref texture);
                ReleaseCom(ref resource);
                Check(_duplication.ReleaseFrame());
            }
        }

        public void Dispose() => _duplication.Dispose();
    }

    private readonly List<Tile> _tiles = new();
    internal GpuRecordingPipeline Pipeline { get; private set; } = null!;

    internal GpuDesktop(GpuRecordingPipeline pipeline) => Pipeline = pipeline;

    internal GpuDesktop(NativeRecordingOptions options, int fps)
    {
        var composition = options.Composition;
        var crop = composition.SourceRect;
        var sources = composition.Sources.Where(s => crop.IntersectsWith(new Rectangle(s.CanvasPosition, s.Bounds.Size))).ToList();
        try
        {
            using var factory = CreateDXGIFactory1<IDXGIFactory1>();
            for (uint i = 0; factory.EnumAdapters1(i, out var adapter).Found; i++)
            {
                using (adapter)
                {
                    for (uint j = 0; adapter.EnumOutputs(j, out nint output); j++)
                    {
                        try
                        {
                            var desc = GetOutputDesc(output);
                            var source = sources.Find(s => desc.Matches(s.DeviceName));
                            if (source == null || desc.Rotation > 1 || desc.AttachedToDesktop == 0) continue;
                            Pipeline ??= new(adapter.Pointer, crop.Size, options.Output, fps);
                            var area = Rectangle.Intersect(crop, new Rectangle(source.CanvasPosition, source.Bounds.Size));
                            _tiles.Add(new(output, Pipeline, source, area, crop));
                            sources.Remove(source);
                            if (sources.Count == 0) return;
                        }
                        finally { ReleaseCom(ref output); }
                    }
                    if (_tiles.Count > 0) break;
                }
            }
            throw new NotSupportedException("Recording requires unrotated displays on one adapter.");
        }
        catch { Dispose(); throw; }
    }

    internal void Refresh()
    {
        foreach (var tile in _tiles) tile.Refresh(Pipeline);
    }

    internal void ReleaseTiles()
    {
        foreach (var tile in _tiles) tile.Dispose();
        _tiles.Clear();
    }

    public void Dispose()
    {
        ReleaseTiles();
        Pipeline?.Dispose();
    }
}

/// <summary>Keep a clean crop per display between presents. Cursor and camera pixels
/// only touch the composite, so a static desktop cannot leave trails after a toggle.</summary>
internal sealed class RecordingTile : IDisposable
{
    private readonly Rectangle _screen, _destination;
    private readonly Bitmap _cache;
    private nint _device, _context;
    private Duplication _duplication;
    private StagingTexture _staging;
    private Box _box;
    private CaptureService.ScreenDib? _dib;
    private bool _seeded;
    private bool _layered = true;

    internal RecordingTile(RecordingDisplaySource display, Rectangle area, Rectangle crop)
    {
        _destination = area;
        _destination.Offset(-crop.X, -crop.Y);
        _screen = area;
        _screen.Offset(display.Bounds.X - display.CanvasPosition.X, display.Bounds.Y - display.CanvasPosition.Y);
        _cache = new(area.Width, area.Height, PixelFormat.Format32bppRgb);
        try { Open(display); }
        catch (Exception ex) { Fallback(ex); }
    }

    private void Open(RecordingDisplaySource display)
    {
        using var factory = CreateDXGIFactory1<IDXGIFactory1>();
        for (uint i = 0; factory.EnumAdapters1(i, out var adapter).Found; i++)
        {
            using (adapter)
            {
                for (uint j = 0; adapter.EnumOutputs(j, out var output); j++)
                {
                    try
                    {
                        var desc = GetOutputDesc(output);
                        if (!desc.Matches(display.DeviceName) || desc.Rotation > 1) continue;
                        CreateDevice(adapter.Pointer, out _device, out _context);
                        _duplication = new Duplication(output, _device);
                        var mode = _duplication.GetDesc().Mode;
                        if (mode.Width != display.Bounds.Width || mode.Height != display.Bounds.Height || mode.Format != 87)
                            throw new InvalidOperationException("Display mode changed.");
                        _staging = new(_device, (uint)_screen.Width, (uint)_screen.Height, mode.Format);
                        _box = new Box
                        {
                            Left = (uint)(_screen.Left - display.Bounds.Left),
                            Top = (uint)(_screen.Top - display.Bounds.Top),
                            Right = (uint)(_screen.Right - display.Bounds.Left),
                            Bottom = (uint)(_screen.Bottom - display.Bounds.Top),
                            Back = 1
                        };
                        return;
                    }
                    finally { ReleaseCom(ref output); }
                }
            }
        }
        throw new InvalidOperationException("No matching unrotated output.");
    }

    internal void Draw(Graphics canvas)
    {
        if (_device != 0)
        {
            try { Refresh(); }
            catch (Exception ex) { Fallback(ex); }
        }
        if (!_seeded || _device == 0)
        {
            _dib ??= new(_screen.Width, _screen.Height);
            nint pixels;
            try { pixels = _dib.Read(_screen, _layered); }
            catch (System.ComponentModel.Win32Exception) when (_layered)
            {
                // Some remote or non-interactive desktops deny CAPTUREBLT.
                _layered = false;
                pixels = _dib.Read(_screen, layered: false);
            }
            Copy(pixels, _dib.Stride);
        }
        canvas.DrawImageUnscaled(_cache, _destination.Location);
    }

    private void Refresh()
    {
        int hr = _duplication.AcquireNextFrame(0, out var info, out var resource);
        if (DesktopDuplicationCapture.KeepsLastFrame((uint)hr)) return;
        Check(hr);
        nint texture = 0;
        try
        {
            if (info.LastPresentTime == 0) return;
            texture = QueryTexture(resource);
            CopySubresourceRegion(_context, _staging.Pointer, texture, _box);
        }
        finally
        {
            ReleaseCom(ref texture);
            ReleaseCom(ref resource);
            Check(_duplication.ReleaseFrame());
        }
        var mapped = Map(_context, _staging.Pointer);
        try { Copy(mapped.DataPointer, (int)mapped.RowPitch); }
        finally { Unmap(_context, _staging.Pointer); }
    }

    private void Copy(nint ptr, int stride)
    {
        var data = _cache.LockBits(new Rectangle(Point.Empty, _screen.Size), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
        try { DesktopDuplicationCapture.CopyMappedRows(ptr, stride, data, _screen, _screen, _screen); }
        finally { _cache.UnlockBits(data); }
        _seeded = true;
    }

    private void Fallback(Exception error)
    {
        ReleaseGraphics();
        Log.Info($"Using GDI for recording {_screen}: {error.Message}");
    }

    private void ReleaseGraphics()
    {
        _staging.Dispose();
        _duplication.Dispose();
        ReleaseCom(ref _context);
        ReleaseCom(ref _device);
    }

    public void Dispose()
    {
        ReleaseGraphics();
        _dib?.Dispose();
        _cache.Dispose();
    }
}

/// <summary>A single MTA worker owns the capture surfaces, audio clients and writer.
/// Stop is asynchronous. Dispose joins the worker for shutdown and recovery.</summary>
internal sealed class NativeScreenRecorder(NativeRecordingOptions options) : IDisposable
{
    private readonly object _gate = new();
    private readonly Stopwatch _active = new();
    private readonly Stopwatch _startup = new();
    private bool _paused, _stopping, _ready;
    private Thread? _thread;
    internal volatile bool CaptureCursor = options.CaptureCursor;
    internal event Action<NativeScreenRecorder, string>? RecordingCompleted;
    internal event Action<NativeScreenRecorder, Exception>? RecordingFailed;
    internal int FramesWritten => Volatile.Read(ref _frames);
    private int _frames;
    internal TimeSpan? FirstEncoded { get; private set; }
    internal TimeSpan Duration => _active.Elapsed;
    // An alternate frame producer lets tests exercise the actual encoder without
    // depending on the desktop's contents or the presence of a monitor.
    internal Action<Bitmap>? FrameSource { get; init; }
    internal Action<GpuRecordingPipeline>? GpuFrameSource { get; init; }
    internal Func<Bitmap?>? WebcamFrameSource { get; init; }
    internal const int CpuQueueLimit = 4;
    internal bool UsedGpu { get; private set; }

    internal void Record(string path)
    {
        lock (_gate)
        {
            if (_thread != null || _stopping) throw new InvalidOperationException("Recorder already used.");
            _startup.Start();
            _thread = new Thread(() => Run(path)) { IsBackground = true, Name = "WinShot MP4" };
            _thread.Start();
        }
    }

    internal void Pause()
    {
        lock (_gate)
        {
            _active.Stop();
            _paused = true;
            Monitor.PulseAll(_gate);
        }
    }

    internal void Resume()
    {
        lock (_gate)
        {
            _paused = false;
            if (_ready && !_stopping) _active.Start();
            Monitor.PulseAll(_gate);
        }
    }

    internal void Stop()
    {
        lock (_gate)
        {
            _active.Stop();
            _stopping = true;
            Monitor.PulseAll(_gate);
        }
    }

    public void Dispose()
    {
        Stop();
        if (_thread is { IsAlive: true } worker && worker != Thread.CurrentThread) worker.Join();
    }

    private void Run(string path)
    {
        try
        {
            if (!Encode(path, allowGpu: true)) Encode(path, allowGpu: false);
        }
        catch (Exception ex)
        {
            Stop();
            RecordingFailed?.Invoke(this, ex);
            return;
        }
        RecordingCompleted?.Invoke(this, path);
    }

    private bool Encode(string path, bool allowGpu)
    {
        var composition = options.Composition;
        var crop = composition.SourceRect;
        int fps = Math.Clamp(options.Fps, 1, 120);
        long Pts(long frame) => frame * TimeSpan.TicksPerSecond / fps;
        using var media = new RecordingMedia();
        using var camera = options.Webcam.HasValue && WebcamFrameSource == null ? new NativeWebcamCapture(options.Camera) : null;
        using var audio = new NativeAudioCapture(options);
        if (FrameSource == null) DesktopDuplicationCapture.ReleaseResources(2000);
        Mp4Writer? gpuWriter = null;
        using var desktop = allowGpu ? OpenDesktop(path, fps, audio.Enabled, out gpuWriter) : null;
        using var cursor = new RecordingCursor();
        using var writer = gpuWriter ?? Mp4Writer.Open(path, options.Output, fps, options.Quality, audio.Enabled);
        var gpu = desktop?.Pipeline;
        UsedGpu = gpu != null;
        GpuWebcamOverlay? webcam = null;
        Bitmap? canvas = null, scaled = null;
        var tiles = new List<RecordingTile>();

        void StartCpuCapture()
        {
            canvas = new Bitmap(crop.Width, crop.Height, PixelFormat.Format32bppRgb);
            if (gpu == null && crop.Size != options.Output)
                scaled = new Bitmap(options.Output.Width, options.Output.Height, PixelFormat.Format32bppRgb);
            if (FrameSource is null)
            {
                foreach (var source in composition.Sources)
                {
                    var tile = Rectangle.Intersect(crop, new Rectangle(source.CanvasPosition, source.Bounds.Size));
                    if (tile.Width > 0 && tile.Height > 0) tiles.Add(new(source, tile, crop));
                }
                if (tiles.Count == 0) throw new InvalidOperationException("No visible recording sources.");
            }
        }

        try
        {
            if (desktop == null) StartCpuCapture();
            long next = 0, lastEnd = 0, blockedAt = 0;
            bool running = false;
            lock (_gate)
            {
                _ready = true;
                if (!_paused && !_stopping) _active.Start();
            }
            while (true)
            {
                long now;
                lock (_gate)
                {
                    if (_stopping)
                    {
                        if (_frames == 0) throw new InvalidOperationException("Recording stopped before the first frame.");
                        break;
                    }
                    now = _active.Elapsed.Ticks;
                    if (_paused)
                    {
                        if (camera != null) camera.Paused = true;
                        if (running)
                        {
                            audio.Pump(writer, now, flush: true);
                            audio.SetRunning(false);
                            running = false;
                        }
                        Monitor.Wait(_gate);
                        continue;
                    }
                    if (!running)
                    {
                        if (camera != null) camera.Paused = false;
                        audio.SetRunning(true);
                        running = true;
                    }
                }
                audio.Pump(writer, now);
                var (encoded, pending) = writer.VideoProgress();
                if (encoded > 0) FirstEncoded ??= _startup.Elapsed;
                bool blocked = gpu == null ? pending >= CpuQueueLimit : !gpu.Available;
                if (!blocked) blockedAt = now;
                else if (now - blockedAt > 10 * TimeSpan.TicksPerSecond)
                    throw new TimeoutException("The Windows video encoder stopped accepting frames.");
                long wait = Pts(next) - now;
                if (wait > 0 || blocked)
                {
                    int ms = blocked ? 2 : (int)Math.Clamp(wait / 10000, 1, audio.Enabled ? 10 : 20);
                    lock (_gate)
                        if (!_stopping && !_paused) Monitor.Wait(_gate, ms);
                    continue;
                }
                long index = _frames == 0 ? 0 : Math.Max(next, now * fps / TimeSpan.TicksPerSecond);
                lock (_gate)
                {
                    if (_paused || _stopping) continue;
                    Bitmap? cameraFrame = WebcamFrameSource != null ? WebcamFrameSource() : camera?.CurrentFrame();
                    if (canvas == null)
                    {
                        try
                        {
                            if (GpuFrameSource != null) GpuFrameSource(gpu!);
                            else desktop!.Refresh();
                            if (CaptureCursor) cursor.Draw(gpu!, composition);
                            if (cameraFrame != null && options.Webcam is { } layout)
                            {
                                webcam ??= new(gpu!);
                                webcam.Draw(cameraFrame, crop.Size, layout);
                            }
                        }
                        catch (Exception ex) when (!gpu!.DeviceLost)
                        {
                            // Preserve the open MP4 and its timestamps if duplication is lost.
                            Log.Info($"Switching to CPU capture: {ex.Message}");
                            webcam?.Restore();
                            webcam?.Dispose();
                            webcam = null;
                            cursor.Restore(gpu!);
                            desktop!.ReleaseTiles();
                            StartCpuCapture();
                        }
                    }
                    if (canvas != null) Capture(canvas, tiles, cameraFrame, cursor);
                    if (gpu != null)
                    {
                        if (canvas != null) Upload(gpu, canvas);
                        next = index + 1;
                        lastEnd = Pts(next);
                        try { gpu.Write(writer, Pts(index), lastEnd - Pts(index)); }
                        finally
                        {
                            webcam?.Restore();
                            cursor.Restore(gpu);
                        }
                        Interlocked.Increment(ref _frames);
                        continue;
                    }
                }
                if (scaled != null)
                {
                    using var g = Graphics.FromImage(scaled);
                    g.DrawImage(canvas!, new Rectangle(Point.Empty, scaled.Size));
                }
                lock (_gate)
                {
                    if (_paused || _stopping) continue;
                    next = index + 1;
                    lastEnd = Pts(next);
                    writer.Video(scaled ?? canvas!, Pts(index), lastEnd - Pts(index));
                    Interlocked.Increment(ref _frames);
                }
            }
            audio.Pump(writer, Math.Max(lastEnd, _active.Elapsed.Ticks), flush: true);
            audio.SetRunning(false);
            writer.Finish();
            return true;
        }
        catch (Exception ex) when (gpu?.DeviceLost == true)
        {
            if (_frames == 0)
            {
                Log.Info($"Recording device lost before the first sample. Retrying with CPU capture: {ex.Message}");
                lock (_gate)
                {
                    _ready = false;
                    _active.Reset();
                }
                return false;
            }
            // The open encoder owns NV12 samples from the removed device.
            // Give the sink a chance to finalize submitted frames for recovery.
            try { writer.Finish(); }
            catch (Exception finishError) { Log.Error("Could not finalize the recording after device loss", finishError); }
            throw;
        }
        finally
        {
            webcam?.Dispose();
            foreach (var tile in tiles) tile.Dispose();
            scaled?.Dispose();
            canvas?.Dispose();
        }
    }

    private GpuDesktop? OpenDesktop(string path, int fps, bool audio, out Mp4Writer? writer)
    {
        writer = null;
        if (FrameSource != null && GpuFrameSource == null) return null;
        GpuDesktop? desktop = null;
        try
        {
            desktop = GpuFrameSource == null ? new(options, fps) :
                new GpuDesktop(new GpuRecordingPipeline(0, options.Composition.SourceRect.Size, options.Output, fps));
            writer = Mp4Writer.OpenGpu(path, options.Output, fps, options.Quality, audio, desktop.Pipeline.Manager);
            return desktop;
        }
        catch (Exception ex)
        {
            desktop?.Dispose();
            Log.Info($"Using CPU recording: {ex.Message}");
            return null;
        }
    }

    private static void Upload(GpuRecordingPipeline gpu, Bitmap canvas)
    {
        var data = canvas.LockBits(new Rectangle(Point.Empty, canvas.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try { UploadPixels(gpu.Context, gpu.Canvas, data.Scan0, checked((uint)data.Stride)); }
        finally { canvas.UnlockBits(data); }
    }

    private void Capture(Bitmap canvas, List<RecordingTile> tiles, Bitmap? cameraFrame, RecordingCursor cursor)
    {
        if (FrameSource != null) FrameSource(canvas);
        else
        {
            using var g = Graphics.FromImage(canvas);
            foreach (var tile in tiles) tile.Draw(g);
        }
        if (CaptureCursor) cursor.Draw(canvas, options.Composition);
        if (cameraFrame != null && options.Webcam is { } layout)
        {
            using var g = Graphics.FromImage(canvas);
            NativeWebcamCapture.Composite(g, canvas.Size, layout, cameraFrame);
        }
    }
}

/// <summary>Cache a private icon and its hotspot until the system cursor changes.
/// GetIconInfo allocates two GDI bitmaps, so it should not run once per frame.</summary>
internal sealed class RecordingCursor : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    private struct CursorInfo { internal int Size, Flags; internal nint Handle; internal Point Position; }
    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo { internal int Icon, X, Y; internal nint Mask, Color; }
    [DllImport("user32.dll")] private static extern bool GetCursorInfo(ref CursorInfo cursor);
    [DllImport("user32.dll")] private static extern bool GetIconInfo(nint handle, out IconInfo info);
    [DllImport("user32.dll")] private static extern nint CopyIcon(nint handle);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(nint handle);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(nint handle);
    [DllImport("user32.dll")] private static extern bool DrawIconEx(nint dc, int x, int y, nint icon,
        int width, int height, int step, nint brush, int flags);

    private nint _shared, _icon;
    private Point _hotspot;
    private nint _patch, _backup, _surface;
    private Box _restore;
    private uint _left, _top;

    internal void Draw(Bitmap canvas, RecordingDisplayComposition composition)
    {
        if (Locate(composition, out var source, out var position))
            DrawIcon(canvas, _icon, position, _hotspot, source, composition.SourceRect);
    }

    private bool Locate(RecordingDisplayComposition composition, out RecordingDisplaySource display, out Point position)
    {
        display = null!;
        position = default;
        var cursor = new CursorInfo { Size = Marshal.SizeOf<CursorInfo>() };
        if (!GetCursorInfo(ref cursor) || cursor.Flags != 1 || cursor.Handle == 0) return false;
        foreach (var source in composition.Sources)
        {
            if (!source.Bounds.Contains(cursor.Position)) continue;
            if (cursor.Handle != _shared)
            {
                ReleaseIcon();
                _icon = CopyIcon(cursor.Handle);
                if (_icon == 0 || !GetIconInfo(_icon, out var info)) return false;
                _shared = cursor.Handle;
                _hotspot = new(info.X, info.Y);
                if (info.Mask != 0) DeleteObject(info.Mask);
                if (info.Color != 0) DeleteObject(info.Color);
            }
            display = source;
            position = cursor.Position;
            return true;
        }
        return false;
    }

    // Restrict GetDC synchronization to a cursor-sized patch. Restore the
    // clean pixels after queuing the blit even when the desktop is static.
    internal void Draw(GpuRecordingPipeline gpu, RecordingDisplayComposition composition)
    {
        if (!Locate(composition, out var source, out var position)) return;
        var crop = composition.SourceRect;
        int x = position.X - _hotspot.X - source.Bounds.Left + source.CanvasPosition.X - crop.X;
        int y = position.Y - _hotspot.Y - source.Bounds.Top + source.CanvasPosition.Y - crop.Y;
        DrawIcon(gpu, _icon, x, y, crop.Size);
    }

    internal void DrawIcon(GpuRecordingPipeline gpu, nint icon, int x, int y, Size size)
    {
        const int side = 256;
        var r = Rectangle.Intersect(new Rectangle(x, y, side, side), new Rectangle(Point.Empty, size));
        if (r.Width <= 0 || r.Height <= 0) return;
        if (_surface == 0)
        {
            _patch = RenderTexture(gpu.Device, side, side, Bgra, gdi: true);
            _backup = RenderTexture(gpu.Device, side, side, Bgra);
            _surface = GdiSurface(_patch);
        }
        _left = (uint)r.Left;
        _top = (uint)r.Top;
        var box = new Box { Left = _left, Top = _top, Right = (uint)r.Right, Bottom = (uint)r.Bottom, Back = 1 };
        CopyRegion(gpu.Context, _backup, 0, 0, gpu.Canvas, box);
        CopyResource(gpu.Context, _patch, _backup);
        var dc = GetSurfaceDC(_surface);
        try
        {
            if (!DrawIconEx(dc, x - r.Left, y - r.Top, icon, 0, 0, 0, 0, 3))
                throw new InvalidOperationException("Cannot draw the recording cursor.");
        }
        finally { ReleaseSurfaceDC(_surface); }
        _restore = new Box { Right = (uint)r.Width, Bottom = (uint)r.Height, Back = 1 };
        CopyRegion(gpu.Context, gpu.Canvas, _left, _top, _patch, _restore);
    }

    internal void Restore(GpuRecordingPipeline gpu)
    {
        if (_restore.Back == 0) return;
        CopyRegion(gpu.Context, gpu.Canvas, _left, _top, _backup, _restore);
        _restore = default;
    }

    internal static void DrawIcon(Bitmap canvas, nint icon, Point position, Point hotspot,
        RecordingDisplaySource source, Rectangle crop)
    {
        int x = position.X - hotspot.X - source.Bounds.Left + source.CanvasPosition.X - crop.Left;
        int y = position.Y - hotspot.Y - source.Bounds.Top + source.CanvasPosition.Y - crop.Top;
        using var g = Graphics.FromImage(canvas);
        var dc = g.GetHdc();
        try { DrawIconEx(dc, x, y, icon, 0, 0, 0, 0, 3); }
        finally { g.ReleaseHdc(dc); }
    }

    private void ReleaseIcon()
    {
        if (_icon != 0) DestroyIcon(_icon);
        _icon = _shared = 0;
    }

    public void Dispose()
    {
        ReleaseIcon();
        ReleaseCom(ref _surface);
        ReleaseCom(ref _backup);
        ReleaseCom(ref _patch);
    }
}
