using System.Runtime.InteropServices;
using static WinShot.Core.NativeWinRt;

namespace WinShot.Core;

/// <summary>Windows SDK dxgi.h, dxgi1_2.h and d3d11.h. Slots include inherited
/// methods. Raw results own one reference. Arguments are borrowed for the call.</summary>
internal static unsafe class NativeDxgi
{
    private static readonly Guid Output1Id = new("00cddea8-939b-4b83-a340-a685226666cc");
    private static readonly Guid TextureId = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
    private static readonly Guid DxgiDeviceId = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
    private static readonly Guid AccessId = new("a9b3d012-3df2-4ee3-b8d1-8695f457d3c1");

    [StructLayout(LayoutKind.Sequential)]
    internal struct AdapterDesc1
    {
        internal fixed char Description[128];
        internal uint VendorId, DeviceId, SubSysId, Revision;
        internal nuint DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        internal long AdapterLuid;
        internal uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Rect { internal int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    internal struct OutputDesc
    {
        internal fixed char DeviceName[32];
        internal Rect DesktopCoordinates;
        internal int AttachedToDesktop;
        internal uint Rotation;
        internal nint Monitor;

        internal bool Matches(string name)
        {
            fixed (char* p = DeviceName)
            {
                var chars = new ReadOnlySpan<char>(p, 32);
                int end = chars.IndexOf('\0');
                return chars[..(end < 0 ? 32 : end)].Equals(name, StringComparison.OrdinalIgnoreCase);
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ModeDesc
    {
        internal uint Width, Height, RefreshNumerator, RefreshDenominator, Format, ScanlineOrdering, Scaling;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct DuplicationDesc
    {
        internal ModeDesc Mode;
        internal uint Rotation;
        internal int DesktopImageInSystemMemory;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct FrameInfo
    {
        internal long LastPresentTime, LastMouseUpdateTime;
        internal uint AccumulatedFrames;
        internal int RectsCoalesced, ProtectedContentMaskedOut;
        internal int PointerX, PointerY, PointerVisible;
        internal uint TotalMetadataBufferSize, PointerShapeBufferSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct TextureDesc
    {
        internal uint Width, Height, MipLevels, ArraySize, Format, SampleCount, SampleQuality;
        internal uint Usage, BindFlags, CpuAccessFlags, MiscFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct MappedSubresource
    {
        internal nint DataPointer;
        internal uint RowPitch, DepthPitch;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Box { internal uint Left, Top, Front, Right, Bottom, Back; }

    private static nint Slot(nint ptr, int index) => ptr != 0
        ? (*(nint**)ptr)[index]
        : throw new InvalidOperationException("The native graphics interface is unavailable.");

    internal static nint Retain(nint ptr)
    {
        ((delegate* unmanaged[Stdcall]<nint, uint>)Slot(ptr, 1))(ptr);
        return ptr;
    }

    internal static uint ReleaseCom(ref nint ptr)
    {
        nint owned = Interlocked.Exchange(ref ptr, 0);
        return owned == 0 ? 0 : ((delegate* unmanaged[Stdcall]<nint, uint>)Slot(owned, 2))(owned);
    }

    private static nint Query(nint ptr, Guid iid)
    {
        nint result = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int>)Slot(ptr, 0))(ptr, &iid, &result));
        return result;
    }

    [DllImport("dxgi.dll", EntryPoint = "CreateDXGIFactory1")]
    private static extern int CreateFactory(in Guid iid, out nint factory);

    internal interface IFactory<T>
    {
        static abstract Guid Iid { get; }
        static abstract T Attach(nint ptr);
    }

    internal static T CreateDXGIFactory1<T>() where T : struct, IFactory<T>
    {
        Check(CreateFactory(T.Iid, out nint ptr));
        return T.Attach(ptr);
    }

    // These owners stay in a single using scope. Never dispose a borrowed copy.
    internal struct IDXGIFactory1(nint ptr) : IDisposable, IFactory<IDXGIFactory1>
    {
        public static Guid Iid { get; } = new("770aae78-f26f-4dba-a829-253c83d1b387");
        public static IDXGIFactory1 Attach(nint ptr) => new(ptr);
        internal readonly Enumeration EnumAdapters1(uint index, out Adapter adapter)
        {
            var result = Enumerate(ptr, 12, index, out var value);
            adapter = new(value);
            return result;
        }
        public void Dispose() => ReleaseCom(ref ptr);
    }

    internal readonly record struct Enumeration(int HResult)
    {
        internal bool Found
        {
            get
            {
                if (HResult == unchecked((int)0x887A0002)) return false; // DXGI_ERROR_NOT_FOUND
                CheckError();
                return true;
            }
        }
        internal void CheckError() => Check(HResult);
    }

    private static Enumeration Enumerate(nint owner, int slot, uint index, out nint value)
    {
        nint ptr = 0;
        int hr = ((delegate* unmanaged[Stdcall]<nint, uint, nint*, int>)Slot(owner, slot))(owner, index, &ptr);
        value = ptr;
        return new(hr);
    }

    internal struct Adapter(nint ptr) : IDisposable
    {
        internal readonly nint Pointer => ptr;
        internal readonly long Luid
        {
            get
            {
                AdapterDesc1 desc;
                Check(((delegate* unmanaged[Stdcall]<nint, AdapterDesc1*, int>)Slot(ptr, 10))(ptr, &desc));
                return desc.AdapterLuid;
            }
        }
        internal readonly bool EnumOutputs(uint index, out nint output) =>
            Enumerate(ptr, 7, index, out output).Found;
        public void Dispose() => ReleaseCom(ref ptr);
    }

    internal static OutputDesc GetOutputDesc(nint output)
    {
        OutputDesc desc;
        Check(((delegate* unmanaged[Stdcall]<nint, OutputDesc*, int>)Slot(output, 7))(output, &desc));
        return desc;
    }

    internal static bool WaitForVBlank(nint output) =>
        ((delegate* unmanaged[Stdcall]<nint, int>)Slot(output, 10))(output) >= 0;

    internal struct Duplication : IDisposable
    {
        private nint _ptr;

        internal Duplication(nint output, nint device)
        {
            nint output1 = Query(output, Output1Id);
            try
            {
                nint ptr = 0;
                Check(((delegate* unmanaged[Stdcall]<nint, nint, nint*, int>)Slot(output1, 22))(output1, device, &ptr));
                _ptr = ptr;
            }
            finally { ReleaseCom(ref output1); }
        }

        internal readonly DuplicationDesc GetDesc()
        {
            DuplicationDesc desc;
            ((delegate* unmanaged[Stdcall]<nint, DuplicationDesc*, void>)Slot(_ptr, 7))(_ptr, &desc);
            return desc;
        }

        internal readonly int AcquireNextFrame(uint timeout, out FrameInfo info, out nint resource)
        {
            FrameInfo frame = default;
            nint ptr = 0;
            int hr = ((delegate* unmanaged[Stdcall]<nint, uint, FrameInfo*, nint*, int>)Slot(_ptr, 8))(
                _ptr, timeout, &frame, &ptr);
            info = frame;
            resource = ptr;
            return hr;
        }

        internal readonly int ReleaseFrame() => ((delegate* unmanaged[Stdcall]<nint, int>)Slot(_ptr, 14))(_ptr);
        public void Dispose() => ReleaseCom(ref _ptr);
    }

    [DllImport("d3d11.dll")]
    private static extern int D3D11CreateDevice(nint adapter, uint driver, nint software, uint flags,
        nint levels, uint count, uint sdk, out nint device, nint selectedLevel, out nint context);

    internal static void CreateDevice(nint adapter, out nint device, out nint context)
    {
        // D3D_DRIVER_TYPE_HARDWARE for default, UNKNOWN for a specific adapter.
        int hr = D3D11CreateDevice(adapter, adapter == 0 ? 1u : 0u, 0, 0x20, 0, 0, 7, out device, 0, out context);
        if (hr >= 0) return;
        ReleaseCom(ref context);
        ReleaseCom(ref device);
        Check(hr);
    }

    // Recording owns a separate device. The encoder calls its immediate context
    // on MF worker threads while the recorder submits copies and video blits.
    internal static void CreateVideoDevice(nint adapter, out nint device, out nint context)
    {
        int hr = D3D11CreateDevice(adapter, adapter == 0 ? 1u : 0u, 0, 0x820, 0, 0, 7, out device, 0, out context);
        nint guard = 0;
        try
        {
            Check(hr);
            guard = Query(device, new("9b7e4e00-342c-4106-a19f-4f2704f689f0")); // ID3D10Multithread
            ((delegate* unmanaged[Stdcall]<nint, int, int>)Slot(guard, 5))(guard, 1);
            if (((delegate* unmanaged[Stdcall]<nint, int>)Slot(guard, 6))(guard) == 0)
                throw new NotSupportedException("D3D multithread protection unavailable.");
        }
        catch
        {
            ReleaseCom(ref context);
            ReleaseCom(ref device);
            throw;
        }
        finally { ReleaseCom(ref guard); }
    }

    [DllImport("mfplat.dll")]
    private static extern int MFCreateDXGIDeviceManager(out uint token, out nint manager);

    [DllImport("mfplat.dll")]
    private static extern int MFCreateDXGISurfaceBuffer(in Guid iid, nint texture, uint subresource,
        int bottomUp, out nint buffer);

    internal static nint CreateVideoManager(nint device)
    {
        Check(MFCreateDXGIDeviceManager(out uint token, out nint manager));
        try
        {
            Check(((delegate* unmanaged[Stdcall]<nint, nint, uint, int>)Slot(manager, 7))(manager, device, token));
            return manager;
        }
        catch { ReleaseCom(ref manager); throw; }
    }

    internal static nint SurfaceBuffer(nint texture)
    {
        Check(MFCreateDXGISurfaceBuffer(TextureId, texture, 0, 0, out nint buffer));
        try
        {
            uint length;
            Check(((delegate* unmanaged[Stdcall]<nint, uint*, int>)Slot(buffer, 7))(buffer, &length));
            Check(((delegate* unmanaged[Stdcall]<nint, uint, int>)Slot(buffer, 6))(buffer, length));
            return buffer;
        }
        catch { ReleaseCom(ref buffer); throw; }
    }

    internal const uint Bgra = 87, Nv12 = 103;

    // Match the decoder's SD/HD defaults when an encoder omits H.264 color metadata.
    internal static bool UsesBt709(int height) => height > 576;

    [StructLayout(LayoutKind.Sequential)]
    private struct SwapChainDesc1
    {
        internal uint Width, Height, Format, Stereo, Samples, Quality, BufferUsage,
            BufferCount, Scaling, SwapEffect, AlphaMode, Flags;
    }

    internal static nint WindowChain(nint device, nint hwnd, int width, int height)
    {
        // Blt model keeps the HWND's existing layered alpha, capture affinity
        // and GDI fallback. Flip-model presentation would replace its redirection.
        Guid iid = new("50c83a1c-e072-4c48-87b0-3630fa36a6d0"); // IDXGIFactory2
        Check(CreateFactory(iid, out nint factory));
        try
        {
            SwapChainDesc1 desc = new()
            {
                Width = (uint)width, Height = (uint)height, Format = Bgra,
                Samples = 1, BufferUsage = 0x20, BufferCount = 1, SwapEffect = 1
            };
            nint chain = 0;
            Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, SwapChainDesc1*, nint, nint, nint*, int>)
                Slot(factory, 15))(factory, device, hwnd, &desc, 0, 0, &chain));
            return chain;
        }
        finally { ReleaseCom(ref factory); }
    }

    internal static nint BackBuffer(nint chain)
    {
        Guid iid = TextureId;
        nint target = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, uint, Guid*, nint*, int>)Slot(chain, 9))(chain, 0, &iid, &target));
        return target;
    }

    internal static bool Present(nint chain)
    {
        int hr = ((delegate* unmanaged[Stdcall]<nint, uint, uint, int>)Slot(chain, 8))(chain, 0, 0);
        Check(hr);
        return hr != 0x087A0001; // DXGI_STATUS_OCCLUDED is normal on a hidden desktop.
    }

    [DllImport("d3dcompiler_47.dll", CharSet = CharSet.Ansi, ExactSpelling = true)]
    private static extern int D3DCompile(byte[] source, nuint length, nint name, nint defines, nint include,
        string entry, string profile, uint flags, uint effectFlags, out nint code, out nint errors);

    internal static byte[] CompileShader(string source, string entry, string profile)
    {
        var utf8 = System.Text.Encoding.UTF8.GetBytes(source);
        int hr = D3DCompile(utf8, (nuint)utf8.Length, 0, 0, 0, entry, profile, 0, 0, out nint code, out nint errors);
        static nint Bytes(nint blob) => ((delegate* unmanaged[Stdcall]<nint, nint>)Slot(blob, 3))(blob);
        try
        {
            if (hr < 0 && errors != 0) throw new InvalidOperationException(Marshal.PtrToStringAnsi(Bytes(errors)));
            Check(hr);
            nuint size = ((delegate* unmanaged[Stdcall]<nint, nuint>)Slot(code, 4))(code);
            return new ReadOnlySpan<byte>((void*)Bytes(code), checked((int)size)).ToArray();
        }
        finally { ReleaseCom(ref errors); ReleaseCom(ref code); }
    }

    internal static nint CreateShader(nint device, byte[] code, bool vertex)
    {
        nint shader = 0;
        fixed (byte* p = code)
            Check(((delegate* unmanaged[Stdcall]<nint, byte*, nuint, nint, nint*, int>)Slot(device, vertex ? 12 : 15))(
                device, p, (nuint)code.Length, 0, &shader));
        return shader;
    }

    internal static nint TextureView(nint device, nint texture, bool target = false)
    {
        nint view = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, nint*, int>)Slot(device, target ? 9 : 7))(
            device, texture, 0, &view));
        return view;
    }

    internal static nint SelectorConstants(nint device)
    {
        uint* desc = stackalloc uint[] { 48, 0, 4, 0, 0, 0 }; // three int4, DEFAULT, BIND_CONSTANT_BUFFER
        nint buffer = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, uint*, nint, nint*, int>)Slot(device, 3))(device, desc, 0, &buffer));
        return buffer;
    }

    internal static nint LinearClampSampler(nint device)
    {
        // D3D11_SAMPLER_DESC: linear filtering, clamp U/V/W, compare NEVER,
        // zero border and minimum LOD, FLT_MAX maximum LOD.
        uint* desc = stackalloc uint[] { 0x15, 3, 3, 3, 0, 1, 1, 0, 0, 0, 0, 0, 0x7f7fffff };
        nint sampler = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, uint*, nint*, int>)Slot(device, 23))(device, desc, &sampler));
        return sampler;
    }

    // The immediate context belongs to the duplication adapter. Caller holds
    // its lock and unbinds all pipeline references before returning it.
    internal static void DrawSelector(nint context, nint vertex, nint pixel, nint constants,
        nint image, nint overlay, nint target, int width, int height, Rect bright, Rect ink,
        int borderAlpha, int washAlpha, int left = 0, int top = 0, nint sampler = 0, int cornerRadius = 0)
    {
        if (constants != 0)
        {
            Rect* data = stackalloc Rect[] { bright, ink, new Rect { Left = borderAlpha, Top = washAlpha, Right = cornerRadius } };
            UploadPixels(context, constants, (nint)data, 0);
        }
        float* viewport = stackalloc float[] { left, top, width, height, 0, 1 };
        nint* views = stackalloc nint[] { image, overlay };
        ((delegate* unmanaged[Stdcall]<nint, uint, float*, void>)Slot(context, 44))(context, 1, viewport);
        ((delegate* unmanaged[Stdcall]<nint, uint, void>)Slot(context, 24))(context, 4); // TRIANGLELIST
        ((delegate* unmanaged[Stdcall]<nint, nint, nint, uint, void>)Slot(context, 11))(context, vertex, 0, 0);
        ((delegate* unmanaged[Stdcall]<nint, nint, nint, uint, void>)Slot(context, 9))(context, pixel, 0, 0);
        ((delegate* unmanaged[Stdcall]<nint, uint, uint, nint*, void>)Slot(context, 16))(context, 0, 1, &constants);
        ((delegate* unmanaged[Stdcall]<nint, uint, uint, nint*, void>)Slot(context, 8))(context, 0, 2, views);
        if (sampler != 0)
            ((delegate* unmanaged[Stdcall]<nint, uint, uint, nint*, void>)Slot(context, 10))(context, 0, 1, &sampler);
        ((delegate* unmanaged[Stdcall]<nint, uint, nint*, nint, void>)Slot(context, 33))(context, 1, &target, 0);
        ((delegate* unmanaged[Stdcall]<nint, uint, uint, void>)Slot(context, 13))(context, 3, 0);
        ((delegate* unmanaged[Stdcall]<nint, void>)Slot(context, 110))(context); // ClearState
    }

    internal static nint ShaderTexture(nint device, int width, int height)
    {
        TextureDesc desc = new()
        {
            Width = (uint)width, Height = (uint)height, MipLevels = 1, ArraySize = 1,
            Format = Bgra, SampleCount = 1, BindFlags = 8 // D3D11_BIND_SHADER_RESOURCE
        };
        nint texture = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, TextureDesc*, nint, nint*, int>)Slot(device, 5))(
            device, &desc, 0, &texture));
        return texture;
    }

    internal static nint RenderTexture(nint device, int width, int height, uint format, bool gdi = false)
    {
        TextureDesc desc = new()
        {
            Width = (uint)width, Height = (uint)height, MipLevels = 1, ArraySize = 1,
            Format = format, SampleCount = 1, BindFlags = 0x20, MiscFlags = gdi ? 0x200u : 0
        };
        nint texture = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, TextureDesc*, nint, nint*, int>)Slot(device, 5))(
            device, &desc, 0, &texture));
        return texture;
    }

    internal static void ClearTexture(nint device, nint context, nint texture, float red, float green, float blue)
    {
        nint view = 0;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, nint*, int>)Slot(device, 9))(device, texture, 0, &view));
        try
        {
            float* color = stackalloc float[] { red, green, blue, 1 };
            ((delegate* unmanaged[Stdcall]<nint, nint, float*, void>)Slot(context, 50))(context, view, color);
        }
        finally { ReleaseCom(ref view); }
    }

    internal static void CopyRegion(nint context, nint target, uint x, uint y, nint source, Box box) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, uint, uint, uint, nint, uint, Box*, void>)Slot(context, 46))(
            context, target, 0, x, y, 0, source, 0, &box);

    internal static void UploadPixels(nint context, nint texture, nint pixels, uint stride) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, nint, nint, uint, uint, void>)Slot(context, 48))(
            context, texture, 0, 0, pixels, stride, 0);

    internal static bool DeviceRemoved(nint device) =>
        ((delegate* unmanaged[Stdcall]<nint, int>)Slot(device, 39))(device) < 0;

    internal static nint GdiSurface(nint texture) => Query(texture, new("4ae63092-6327-4c1b-80ae-bfe12ea32b86"));

    internal static nint GetSurfaceDC(nint surface)
    {
        nint dc;
        Check(((delegate* unmanaged[Stdcall]<nint, int, nint*, int>)Slot(surface, 11))(surface, 0, &dc));
        return dc;
    }

    internal static void ReleaseSurfaceDC(nint surface) =>
        Check(((delegate* unmanaged[Stdcall]<nint, nint, int>)Slot(surface, 12))(surface, 0));

    [StructLayout(LayoutKind.Sequential)]
    internal struct VideoContent
    {
        internal uint FrameFormat, InputRate, InputDenominator, InputWidth, InputHeight;
        internal uint OutputRate, OutputDenominator, OutputWidth, OutputHeight, Usage;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct VideoStream
    {
        internal uint Enable, OutputIndex, Frame, PastFrames, FutureFrames;
        internal nint Past, Input, Future, PastRight, InputRight, FutureRight;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct InputViewDesc { internal uint FourCC, Dimension, MipSlice, ArraySlice; }

    [StructLayout(LayoutKind.Sequential)]
    internal struct OutputViewDesc { internal uint Dimension, MipSlice, FirstArraySlice, ArraySize; }

    internal sealed class VideoProcessor : IDisposable
    {
        private nint _video, _context, _enumerator, _processor, _input;
        private uint _frame;

        internal VideoProcessor(nint device, nint context, nint source, int width, int height, int fps)
        {
            try
            {
                _video = Query(device, new("10ec4d5b-975a-4689-b9e4-d0aac30fe333"));
                _context = Query(context, new("61f21c45-3c0e-4a74-9cea-67100d9ad5e4"));
                var input = GetTextureDesc(source);
                VideoContent desc = new()
                {
                    InputWidth = input.Width, InputHeight = input.Height, InputRate = (uint)fps, InputDenominator = 1,
                    OutputWidth = (uint)width, OutputHeight = (uint)height, OutputRate = (uint)fps, OutputDenominator = 1
                };
                nint value;
                Check(((delegate* unmanaged[Stdcall]<nint, VideoContent*, nint*, int>)Slot(_video, 10))(
                    _video, &desc, &value));
                _enumerator = value;
                Check(((delegate* unmanaged[Stdcall]<nint, nint, uint, nint*, int>)Slot(_video, 4))(
                    _video, _enumerator, 0, &value));
                _processor = value;
                InputViewDesc view = new() { Dimension = 1 };
                Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, InputViewDesc*, nint*, int>)Slot(_video, 8))(
                    _video, source, _enumerator, &view, &value));
                _input = value;
                // Progressive full-range RGB to studio-range YUV. Disable driver enhancements.
                uint rgb = 0x20, yuv = UsesBt709(height) ? 0x14u : 0x10u;
                ((delegate* unmanaged[Stdcall]<nint, nint, uint, uint*, void>)Slot(_context, 28))(_context, _processor, 0, &rgb);
                ((delegate* unmanaged[Stdcall]<nint, nint, uint*, void>)Slot(_context, 15))(_context, _processor, &yuv);
                ((delegate* unmanaged[Stdcall]<nint, nint, uint, int, void>)Slot(_context, 37))(_context, _processor, 0, 0);
                Rect src = new() { Right = (int)input.Width, Bottom = (int)input.Height };
                Rect dst = new() { Right = width, Bottom = height };
                ((delegate* unmanaged[Stdcall]<nint, nint, uint, int, Rect*, void>)Slot(_context, 30))(_context, _processor, 0, 1, &src);
                ((delegate* unmanaged[Stdcall]<nint, nint, uint, int, Rect*, void>)Slot(_context, 31))(_context, _processor, 0, 1, &dst);
            }
            catch { Dispose(); throw; }
        }

        internal nint OutputView(nint texture)
        {
            OutputViewDesc desc = new() { Dimension = 1 };
            nint view;
            Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, OutputViewDesc*, nint*, int>)Slot(_video, 9))(
                _video, texture, _enumerator, &desc, &view));
            return view;
        }

        internal void Blit(nint output)
        {
            VideoStream stream = new() { Enable = 1, Input = _input, Frame = _frame };
            Check(((delegate* unmanaged[Stdcall]<nint, nint, nint, uint, uint, VideoStream*, int>)Slot(_context, 53))(
                _context, _processor, output, _frame++, 1, &stream));
        }

        public void Dispose()
        {
            ReleaseCom(ref _input);
            ReleaseCom(ref _processor);
            ReleaseCom(ref _enumerator);
            ReleaseCom(ref _context);
            ReleaseCom(ref _video);
        }
    }

    internal static nint QueryTexture(nint resource) => Query(resource, TextureId);

    internal static TextureDesc GetTextureDesc(nint texture)
    {
        TextureDesc desc;
        ((delegate* unmanaged[Stdcall]<nint, TextureDesc*, void>)Slot(texture, 10))(texture, &desc);
        return desc;
    }

    internal struct StagingTexture : IDisposable
    {
        internal nint Pointer;
        internal StagingTexture(nint device, uint width, uint height, uint format, bool writable = false)
        {
            TextureDesc desc = new()
            {
                Width = width, Height = height, Format = format, MipLevels = 1, ArraySize = 1,
                SampleCount = 1, Usage = 3, CpuAccessFlags = writable ? 0x30000u : 0x20000u
            };
            nint texture = 0;
            Check(((delegate* unmanaged[Stdcall]<nint, TextureDesc*, nint, nint*, int>)Slot(device, 5))(
                device, &desc, 0, &texture));
            Pointer = texture;
        }
        public void Dispose() => ReleaseCom(ref Pointer);
    }

    internal static void CopyResource(nint context, nint target, nint source) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, nint, void>)Slot(context, 47))(context, target, source);

    internal static void CopySubresourceRegion(nint context, nint target, nint source, Box box) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, uint, uint, uint, nint, uint, Box*, void>)Slot(context, 46))(
            context, target, 0, 0, 0, 0, source, 0, &box);

    internal static MappedSubresource Map(nint context, nint texture, bool write = false)
    {
        MappedSubresource mapped;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, uint, uint, uint, MappedSubresource*, int>)Slot(context, 14))(
            context, texture, 0, write ? 2u : 1u, 0, &mapped));
        return mapped;
    }

    internal static void Unmap(nint context, nint texture) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, void>)Slot(context, 15))(context, texture, 0);

    [DllImport("d3d11.dll")]
    private static extern int CreateDirect3D11DeviceFromDXGIDevice(nint dxgiDevice, out nint inspectable);

    internal static ComPtr CreateWinRtDevice(nint device)
    {
        nint dxgi = Query(device, DxgiDeviceId);
        try
        {
            Check(CreateDirect3D11DeviceFromDXGIDevice(dxgi, out nint ptr));
            using var inspectable = new ComPtr(ptr);
            return inspectable.Query("A37624AB-8D5F-4650-9D3E-9EAE3D9BC670");
        }
        finally { ReleaseCom(ref dxgi); }
    }

    internal static nint TextureFromSurface(nint surface)
    {
        nint access = Query(surface, AccessId);
        try
        {
            Guid iid = TextureId;
            nint texture = 0;
            Check(((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int>)Slot(access, 3))(access, &iid, &texture));
            return texture;
        }
        finally { ReleaseCom(ref access); }
    }
}
