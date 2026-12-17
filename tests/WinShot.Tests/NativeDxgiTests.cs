using System.Collections;
using System.Diagnostics;
using System.Drawing;
using System.Reflection;
using System.Runtime.InteropServices;
using WinShot.Core;
using Xunit;
using Xunit.Abstractions;
using static WinShot.Core.NativeDxgi;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public class NativeDxgiTests(ITestOutputHelper output)
{
    [Fact]
    public void X64WindowsSdkLayouts()
    {
        Assert.Equal(8, IntPtr.Size);
        static void Layout<T>(int size, params int[] offsets) where T : struct
        {
            Assert.Equal(size, Marshal.SizeOf<T>());
            var fields = typeof(T).GetFields(BindingFlags.Instance | BindingFlags.NonPublic | BindingFlags.Public);
            Assert.Equal(offsets, fields.Select(f => Marshal.OffsetOf<T>(f.Name).ToInt32()).ToArray());
        }

        Layout<AdapterDesc1>(312, 0, 256, 260, 264, 268, 272, 280, 288, 296, 304);
        Layout<Rect>(16, 0, 4, 8, 12);
        Layout<OutputDesc>(96, 0, 64, 80, 84, 88);
        Layout<ModeDesc>(28, 0, 4, 8, 12, 16, 20, 24);
        Layout<DuplicationDesc>(36, 0, 28, 32);
        Layout<FrameInfo>(48, 0, 8, 16, 20, 24, 28, 32, 36, 40, 44);
        Layout<TextureDesc>(44, 0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40);
        Layout<MappedSubresource>(16, 0, 8, 12);
        Layout<Box>(24, 0, 4, 8, 12, 16, 20);
    }

    [Fact]
    public void FactoryFindsAttachedDisplays()
    {
        var screens = WF.Screen.AllScreens;
        var found = new HashSet<string>();
        using var factory = CreateDXGIFactory1<IDXGIFactory1>();
        for (uint a = 0; factory.EnumAdapters1(a, out var adapter).Found; a++)
        {
            using (adapter)
            {
                _ = adapter.Luid;
                for (uint i = 0; adapter.EnumOutputs(i, out var ptr); i++)
                {
                    try
                    {
                        var desc = GetOutputDesc(ptr);
                        if (desc.AttachedToDesktop == 0) continue;
                        Assert.NotEqual(0, desc.Monitor);
                        foreach (var screen in screens)
                            if (desc.Matches(screen.DeviceName)) found.Add(screen.DeviceName);
                    }
                    finally { ReleaseCom(ref ptr); }
                }
            }
        }
        output.WriteLine($"Matched {found.Count} of {screens.Length} screens.");
        Assert.Equal(screens.Length, found.Count);
    }

    [Fact]
    public void GpuReadbackPreservesPixelsWithoutManagedInteropAllocations()
    {
        CreateDevice(0, out var device, out var context);
        try
        {
            using var source = new StagingTexture(device, 17, 11, 87, writable: true);
            using var target = new StagingTexture(device, 5, 3, 87);
            using var full = new StagingTexture(device, 17, 11, 87);
            var write = Map(context, source.Pointer, write: true);
            try
            {
                for (int y = 0; y < 11; y++)
                    for (int x = 0; x < 17; x++)
                        Marshal.WriteInt32(write.DataPointer, y * (int)write.RowPitch + x * 4, y * 100 + x);
            }
            finally { Unmap(context, source.Pointer); }

            int Read()
            {
                nint texture = QueryTexture(source.Pointer);
                try
                {
                    var desc = GetTextureDesc(texture);
                    if (desc.Width != 17 || desc.Height != 11 || desc.Format != 87) return -1;
                    CopyResource(context, full.Pointer, texture);
                    CopySubresourceRegion(context, target.Pointer, full.Pointer,
                        new Box { Left = 7, Top = 3, Right = 12, Bottom = 6, Back = 1 });
                    var mapped = Map(context, target.Pointer);
                    try { return Marshal.ReadInt32(mapped.DataPointer, 2 * (int)mapped.RowPitch + 16); }
                    finally { Unmap(context, target.Pointer); }
                }
                finally { ReleaseCom(ref texture); }
            }

            Assert.Equal(511, Read());
            long start = Stopwatch.GetTimestamp();
            long before = GC.GetAllocatedBytesForCurrentThread();
            int total = 0;
            for (int i = 0; i < 100; i++) total += Read();
            long allocated = GC.GetAllocatedBytesForCurrentThread() - before;
            output.WriteLine($"100 QI/desc/full and partial copies/map/unmap/release in {Stopwatch.GetElapsedTime(start).TotalMilliseconds:F2} ms, {allocated} B.");
            Assert.Equal(51100, total);
            Assert.Equal(0, allocated);
        }
        finally
        {
            ReleaseCom(ref context);
            uint remaining = ReleaseCom(ref device);
            output.WriteLine($"Device references left after readback: {remaining}.");
            Assert.Equal(0u, remaining);
            Assert.Equal(0u, ReleaseCom(ref device));
        }
    }

    [Fact]
    public void FrameClockReceivesLiveVBlank()
    {
        Assert.True(FrameClock.VBlankPulse.WaitForNext(3000));
        long start = Stopwatch.GetTimestamp();
        for (int i = 0; i < 5; i++) Assert.True(FrameClock.VBlankPulse.WaitForNext(1000));
        output.WriteLine($"Mean vertical blank interval {Stopwatch.GetElapsedTime(start).TotalMilliseconds / 5:F2} ms.");
    }

    // DXGI and WGC require a composited input desktop. The hidden test
    // desktop can still run the GPU, enumeration, ABI and vblank tests.
    public sealed class LiveDesktopFactAttribute : FactAttribute
    {
        public LiveDesktopFactAttribute()
        {
            if (!GetUserObjectInformationW(GetThreadDesktop(GetCurrentThreadId()), 6 /* UOI_IO */,
                    out int input, sizeof(int), out _) || input == 0)
                Skip = "A live input desktop is required for this capture benchmark.";
        }
    }

    [LiveDesktopFact]
    public void WarmDesktopLatencyAllocationsAndDeviceRelease()
    {
        var previous = SetThreadDpiAwarenessContext(-4);
        var held = new List<nint>();
        try
        {
            Rectangle bounds = WF.Screen.AllScreens.Select(s => s.Bounds).Aggregate(Rectangle.Union);
            DesktopDuplicationCapture.Rebuild(bounds);
            // Rebuild can start on a previously healthy backend. Its health flag
            // alone doesn't tell us when the replacement displays are ready.
            Assert.True(SpinWait.SpinUntil(() =>
            {
                if (!DesktopDuplicationCapture.TryCaptureWarm(bounds, out var probe)) return false;
                probe!.Dispose();
                return true;
            }, 10000));

            static IDictionary Cache(string name) => (IDictionary)typeof(DesktopDuplicationCapture)
                .GetField(name, BindingFlags.Static | BindingFlags.NonPublic)!.GetValue(null)!;
            var reused = new List<Rectangle>(WF.Screen.AllScreens.Length);
            var times = new double[11];
            var bytes = new long[times.Length];
            bool varied = false;
            for (int i = -2; i < times.Length; i++)
            {
                long start = Stopwatch.GetTimestamp();
                long before = GC.GetAllocatedBytesForCurrentThread();
                bool captured = DesktopDuplicationCapture.TryCaptureWarm(bounds, out var frame, reused);
                long allocated = GC.GetAllocatedBytesForCurrentThread() - before;
                double ms = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                using (frame)
                {
                    Assert.True(captured);
                    Assert.NotNull(frame);
                    Assert.Equal(bounds.Size, frame.Size);
                    if (i < 0) continue;
                    times[i] = ms;
                    bytes[i] = allocated;
                    int first = frame.GetPixel(0, 0).ToArgb();
                    for (int y = 0; !varied && y < frame.Height; y += 43)
                        for (int x = 0; !varied && x < frame.Width; x += 47)
                            varied = frame.GetPixel(x, y).ToArgb() != first;
                }
            }
            output.WriteLine($"Warm {bounds.Size} median {times.Order().ElementAt(5):F2} ms, {bytes.Order().ElementAt(5)} managed B/capture on calling thread.");
            Assert.True(varied, "The captured desktop has only one sampled color.");
            Assert.InRange(bytes.Order().ElementAt(5), 0, 16384);
            foreach (DesktopDuplicationCapture.AdapterDevice adapter in Cache("Adapters").Values)
            {
                nint ptr = adapter.Device.NativePointer;
                Marshal.AddRef(ptr);
                held.Add(ptr);
            }
            Assert.NotEmpty(held);
            DesktopDuplicationCapture.ReleaseResources(5000);
            Assert.Empty(Cache("Displays"));
            Assert.Empty(Cache("Adapters"));
        }
        finally
        {
            DesktopDuplicationCapture.ReleaseResources(5000);
            SetThreadDpiAwarenessContext(previous);
            int remaining = 0;
            foreach (nint ptr in held) remaining += Marshal.Release(ptr);
            output.WriteLine($"{held.Count} duplication devices checked, {remaining} remaining references.");
            Assert.Equal(0, remaining);
        }
    }

    [LiveDesktopFact]
    public void WindowsGraphicsCaptureReadsSyntheticWindow()
    {
        // WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TOOLWINDOW. Layering keeps
        // the offscreen surface available to the compositor without taking focus.
        var desktop = WF.SystemInformation.VirtualScreen;
        nint hwnd = CreateWindowExW(0x08080080, "STATIC", "", 0x90000006, // POPUP | VISIBLE | SS_WHITERECT
            desktop.Left - 500, desktop.Top - 500, 240, 160, 0, 0, 0, 0);
        Assert.NotEqual(0, hwnd);
        try
        {
            Assert.True(SetLayeredWindowAttributes(hwnd, 0, 255, 2));
            UpdateWindow(hwnd);
            WF.Application.DoEvents();
            nint dc = GetDC(hwnd);
            Assert.NotEqual(0, dc);
            try
            {
                using var g = Graphics.FromHdc(dc);
                g.Clear(Color.CornflowerBlue);
                g.FillRectangle(Brushes.OrangeRed, 0, 0, 120, 160);
            }
            finally { ReleaseDC(hwnd, dc); }
            DwmFlush();
            long start = Stopwatch.GetTimestamp();
            using var frame = WindowsGraphicsCaptureCapture.CaptureWindow(hwnd);
            output.WriteLine($"WGC {frame.Size} in {Stopwatch.GetElapsedTime(start).TotalMilliseconds:F2} ms.");
            Assert.Equal(new Size(240, 160), frame.Size);
            Assert.Equal(Color.OrangeRed.ToArgb(), frame.GetPixel(60, 80).ToArgb());
            Assert.Equal(Color.CornflowerBlue.ToArgb(), frame.GetPixel(180, 80).ToArgb());
        }
        finally { DestroyWindow(hwnd); }
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern nint CreateWindowExW(uint ex, string cls, string name, uint style,
        int x, int y, int width, int height, nint parent, nint menu, nint instance, nint param);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint hwnd);
    [DllImport("user32.dll")] private static extern bool UpdateWindow(nint hwnd);
    [DllImport("user32.dll")] private static extern bool SetLayeredWindowAttributes(nint hwnd, uint key, byte alpha, uint flags);
    [DllImport("user32.dll")] private static extern nint GetDC(nint hwnd);
    [DllImport("user32.dll")] private static extern int ReleaseDC(nint hwnd, nint dc);
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern nint GetThreadDesktop(uint thread);
    [DllImport("user32.dll")] private static extern bool GetUserObjectInformationW(nint obj, int index, out int value, int size, out int needed);

    [DllImport("user32.dll")]
    private static extern nint SetThreadDpiAwarenessContext(nint context);
}
