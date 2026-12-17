using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using static WinShot.Core.NativeWinRt;
using static WinShot.Core.NativeDxgi;
using WF = System.Windows.Forms;

namespace WinShot.Core;

internal static class WindowsGraphicsCaptureCapture
{
    private const int FirstFrameTimeoutMs = 1000;
    private const int FailureCooldownMs = 30_000;
    private const int CaptureAttemptTimeoutMs = 2_500;
    // Background probes run off the user path, so they can afford a generous allowance —
    // this keeps a slow-but-healthy WGC (e.g. large multi-monitor setups) from being
    // misdiagnosed as broken and parked on the GDI fallback forever.
    private const int ProbeTimeoutMs = 10_000;
    private const uint HResultAccessDenied = 0x80070005;
    private const uint HResultNoInterface = 0x80004002;
    private const uint MonitorDefaultToNearest = 2;
    private static readonly object Gate = new();
    private static readonly Dictionary<string, DisplayCapture> Displays = new(StringComparer.OrdinalIgnoreCase);
    private static DeviceResources? _deviceResources;
    private static long _disabledUntilTick;
    // Starts in probation (1): the first capture of the session uses the instant GDI
    // fallback while a background probe checks WGC health. Probing on first capture, not
    // at startup, keeps the WGC session's yellow capture border inside a user-initiated
    // capture instead of an unprompted flash at app launch.
    private static int _lastAttemptFailed = 1;
    private static int _probeActive;
    private static int _attemptInFlight;

    public static bool TryCaptureRegion(Rectangle screenRect, out Bitmap? bitmap)
    {
        bitmap = null;
        if (IsTemporarilyDisabled())
            return false;

        // Circuit breaker: after any failure, the user path never re-tests WGC inline —
        // re-testing a stalled GPU capture path costs the full CaptureAttemptTimeoutMs on
        // the user's keystroke, which reads as a laggy hotkey. Captures go straight to the
        // GDI fallback (instant) and a background probe re-enables WGC once a healthy
        // capture is observed.
        if (Volatile.Read(ref _lastAttemptFailed) != 0)
        {
            StartBackgroundProbe(screenRect);
            return false;
        }

        return TryCaptureBounded(screenRect, CaptureAttemptTimeoutMs, out bitmap);
    }

    private static bool TryCaptureBounded(Rectangle screenRect, int timeoutMs, out Bitmap? bitmap)
    {
        bitmap = null;

        // At most one attempt worker per backend: a stalled worker holds the gate for the
        // duration of the native stall, and spawning more would only pile blocked
        // threadpool threads behind it (then burst-drain useless captures on recovery).
        // Bail to the fallback without touching the health flag — a bail here says
        // nothing new about WGC health.
        if (Interlocked.CompareExchange(ref _attemptInFlight, 1, 0) != 0)
            return false;

        // WinRT activation / D3D device / capture-session creation can stall for minutes
        // without failing when another consumer (RDP, remote-control mirroring like
        // ScreenConnect/RustDesk) holds the GPU capture path — 30-280 s stalls observed in
        // the field, including inside GraphicsCaptureSession.IsSupported() itself. The
        // native calls are not cancellable, so run the whole attempt (support probe
        // included) on a worker and give up after a bounded wait; callers then drop to the
        // GDI fallbacks and the stalled attempt cleans itself up whenever the native call
        // finally returns.
        Task<Bitmap?> attempt = Task.Run(() =>
        {
            try
            {
                return IsSupported() ? CaptureRegionGated(screenRect) : null;
            }
            finally
            {
                Interlocked.Exchange(ref _attemptInFlight, 0);
            }
        });
        bool finished;
        try
        {
            finished = attempt.Wait(timeoutMs);
        }
        catch (AggregateException)
        {
            // CaptureRegionGated already logged and started the cooldown.
            Volatile.Write(ref _lastAttemptFailed, 1);
            return false;
        }

        if (finished)
        {
            bitmap = attempt.Result;
            if (bitmap is null)
                Volatile.Write(ref _lastAttemptFailed, 1);
            return bitmap is not null;
        }

        // Cooldown first, then the flag: readers check the cooldown before the flag, so
        // publishing in reverse read order keeps a concurrent capture from firing a probe
        // in the instant between the two writes.
        DisableTemporarily();
        Volatile.Write(ref _lastAttemptFailed, 1);
        Log.Info(
            $"Windows Graphics Capture still starting after {timeoutMs} ms; " +
            $"using GDI fallback and skipping WGC for {FailureCooldownMs / 1000} s.");
        attempt.ContinueWith(
            t =>
            {
                if (t.Status == TaskStatus.RanToCompletion)
                    t.Result?.Dispose();
                else
                    _ = t.Exception; // observe so an abandoned attempt can't surface later
            },
            TaskScheduler.Default);
        return false;
    }

    private static void StartBackgroundProbe(Rectangle screenRect)
    {
        if (Interlocked.CompareExchange(ref _probeActive, 1, 0) != 0)
            return;
        _ = Task.Run(() =>
        {
            try
            {
                if (TryCaptureBounded(screenRect, ProbeTimeoutMs, out Bitmap? probe))
                {
                    probe!.Dispose();
                    Volatile.Write(ref _lastAttemptFailed, 0);
                    Log.Info("Windows Graphics Capture probe succeeded; re-enabling WGC for captures.");
                }
                else if (!IsTemporarilyDisabled())
                {
                    // Throttle probes to one per cooldown window — but never shorten a
                    // cooldown the failure path already armed (e.g. a longer access-denied
                    // back-off).
                    DisableTemporarily();
                }
            }
            catch (Exception ex)
            {
                Log.Error("Windows Graphics Capture probe failed", ex);
                if (!IsTemporarilyDisabled())
                    DisableTemporarily();
            }
            finally
            {
                Interlocked.Exchange(ref _probeActive, 0);
            }
        });
    }

    private static Bitmap? CaptureRegionGated(Rectangle screenRect)
    {
        lock (Gate)
        {
            var total = Stopwatch.StartNew();
            try
            {
                Bitmap bitmap = CaptureRegionCore(screenRect);
                if (total.ElapsedMilliseconds > 50)
                {
                    Log.Info(
                        "Perf WGC capture: " +
                        $"total={total.ElapsedMilliseconds} ms size={screenRect.Width}x{screenRect.Height}");
                }

                return bitmap;
            }
            catch (Exception ex)
            {
                if (IsExpectedUnavailable(ex))
                    Log.Info($"Windows Graphics Capture unavailable; using GDI fallback. {ex.Message}");
                else
                    Log.Error("Windows Graphics Capture failed; falling back to GDI", ex);

                ResetDeviceResources();
                DisableTemporarily();
                return null;
            }
            // Single-shot by design: never keep a WGC session alive between captures —
            // not even to warm the path. Windows shows monitor capture sessions with a
            // yellow border while they are alive, and a live session does idle GPU work,
            // so we fully tear down device + sessions after every capture.
            finally
            {
                ResetDeviceResources();
            }
        }
    }

    public static void ReleaseResources()
    {
        // Best-effort: a stalled attempt can hold the gate for minutes inside a native
        // call — never block app shutdown on it; the abandoned worker's own finally
        // tears the device down whenever the native call returns.
        if (!Monitor.TryEnter(Gate, 250))
            return;
        try
        {
            ResetDeviceResources();
        }
        finally
        {
            Monitor.Exit(Gate);
        }
    }

    private static bool IsSupported()
    {
        try
        {
            using var factory = Factory("Windows.Graphics.Capture.GraphicsCaptureSession", "2224A540-5974-49AA-B232-0882536F4CB5");
            return factory.Get<byte>(6) != 0;
        }
        catch
        {
            return false;
        }
    }

    private static bool IsTemporarilyDisabled() =>
        Environment.TickCount64 < Interlocked.Read(ref _disabledUntilTick);

    private static void DisableTemporarily() =>
        Interlocked.Exchange(ref _disabledUntilTick, Environment.TickCount64 + FailureCooldownMs);

    private static bool IsExpectedUnavailable(Exception ex)
    {
        uint hresult = unchecked((uint)ex.HResult);
        return hresult is HResultAccessDenied or HResultNoInterface ||
               ex is TimeoutException ||
               ex.Message.Contains("Access is denied", StringComparison.OrdinalIgnoreCase) ||
               ex.Message.Contains("E_ACCESSDENIED", StringComparison.OrdinalIgnoreCase) ||
               ex.Message.Contains("No frame arrived", StringComparison.OrdinalIgnoreCase);
    }

    private static DeviceResources GetDeviceResources()
    {
        if (_deviceResources is not null)
            return _deviceResources;

        _deviceResources = new DeviceResources();
        return _deviceResources;
    }

    private static void ResetDeviceResources()
    {
        foreach (var display in Displays.Values)
            display.Dispose();
        Displays.Clear();
        _deviceResources?.Dispose();
        _deviceResources = null;
    }

    private static Bitmap CaptureRegionCore(Rectangle screenRect)
    {
        if (screenRect.Width < 1 || screenRect.Height < 1)
            throw new ArgumentException("Capture region is empty.", nameof(screenRect));

        var screens = WF.Screen.AllScreens
            .Where(s =>
            {
                Rectangle overlap = Rectangle.Intersect(s.Bounds, screenRect);
                return overlap.Width > 0 && overlap.Height > 0;
            })
            .ToArray();
        if (screens.Length == 0)
            throw new InvalidOperationException("Capture region does not overlap any display.");

        var result = new Bitmap(screenRect.Width, screenRect.Height, PixelFormat.Format32bppRgb);
        var createDisplaysMs = 0L;
        var frameMs = 0L;
        var copyMs = 0L;
        BitmapData? targetData = null;
        bool disposeResult = false;
        try
        {
            targetData = result.LockBits(
                new Rectangle(0, 0, result.Width, result.Height),
                ImageLockMode.WriteOnly,
                PixelFormat.Format32bppRgb);

            foreach (var screen in screens)
            {
                Rectangle intersection = Rectangle.Intersect(screen.Bounds, screenRect);
                if (intersection.Width < 1 || intersection.Height < 1)
                    continue;

                var create = Stopwatch.StartNew();
                var display = GetDisplay(screen);
                createDisplaysMs += create.ElapsedMilliseconds;
                display.CopyInto(targetData, screenRect, screen.Bounds, intersection, out long displayFrameMs, out long displayCopyMs);
                frameMs += displayFrameMs;
                copyMs += displayCopyMs;
            }

            long measuredMs = createDisplaysMs + frameMs + copyMs;
            if (measuredMs > 50)
            {
                Log.Info(
                    "Perf WGC breakdown: " +
                    $"setup={createDisplaysMs} frame={frameMs} copy={copyMs} " +
                    $"measured={measuredMs} ms size={screenRect.Width}x{screenRect.Height}");
            }

            return result;
        }
        catch
        {
            disposeResult = true;
            throw;
        }
        finally
        {
            if (targetData is not null)
                result.UnlockBits(targetData);
            if (disposeResult)
                result.Dispose();
        }
    }

    private static DisplayCapture GetDisplay(WF.Screen screen)
    {
        string key = GetScreenKey(screen);
        if (Displays.TryGetValue(key, out var existing))
            return existing;

        using var item = CreateItem(MonitorFromPoint(
            new POINT(screen.Bounds.Left + 1, screen.Bounds.Top + 1), MonitorDefaultToNearest), window: false);
        var created = new DisplayCapture(GetDeviceResources(), item);
        try { Displays.Add(key, created); }
        catch { created.Dispose(); throw; }
        return created;
    }

    private static string GetScreenKey(WF.Screen screen) =>
        $"{screen.DeviceName}|{screen.Bounds.X},{screen.Bounds.Y},{screen.Bounds.Width},{screen.Bounds.Height}";

    private sealed class DisplayCapture : IDisposable
    {
        private readonly DeviceResources _resources;
        private readonly ComPtr _framePool;
        private readonly ComPtr _session;

        public DisplayCapture(DeviceResources resources, ComPtr item)
        {
            _resources = resources;
            _framePool = CreatePool(_resources.WinRtDevice, item.Get<long>(7)); // SizeInt32
            try
            {
                _session = _framePool.Object(10, item.Ptr);
                TryConfigureSession(_session);
                _session.Call(6); // StartCapture
            }
            catch
            {
                try { _session?.Close(); }
                finally { _framePool.Close(); }
                throw;
            }
        }

        private static unsafe ComPtr CreatePool(ComPtr device, long size)
        {
            if ((int)size <= 0 || (int)(size >> 32) <= 0)
                throw new InvalidOperationException("Windows Graphics Capture returned an empty capture size.");
            using var factory = Factory("Windows.Graphics.Capture.Direct3D11CaptureFramePool", "589B103F-6BBC-5DF5-A991-02E28B3B66D5");
            nint pool;
            // IDirect3D11CaptureFramePoolStatics2.CreateFreeThreaded, BGRA8_UNORM
            Check(((delegate* unmanaged[Stdcall]<nint, nint, int, int, long, nint*, int>)factory[6])(
                factory.Ptr, device.Ptr, 87, 2, size, &pool));
            return new(pool);
        }

        public void CopyInto(
            BitmapData target,
            Rectangle targetRegion,
            Rectangle screenBounds,
            Rectangle intersection,
            out long frameMs,
            out long copyMs)
        {
            var frameWatch = Stopwatch.StartNew();
            // The bounded worker owns this one-shot pool. Read the first frame
            // here so no callback can race teardown or touch the D3D context.
            while (true)
            {
                nint next = _framePool.Get<nint>(7); // TryGetNextFrame
                if (next != 0)
                {
                    var frame = new ComPtr(next);
                    try
                    {
                        nint surface = frame.Get<nint>(6);
                        try
                        {
                            frameMs = frameWatch.ElapsedMilliseconds;
                            var copyWatch = Stopwatch.StartNew();
                            CopySurface(surface, target, targetRegion, screenBounds, intersection);
                            copyMs = copyWatch.ElapsedMilliseconds;
                            return;
                        }
                        finally { ReleaseCom(ref surface); }
                    }
                    finally { frame.Close(); }
                }
                if (frameWatch.ElapsedMilliseconds >= FirstFrameTimeoutMs)
                    throw new TimeoutException("No frame arrived from Windows Graphics Capture.");
                Thread.Sleep(1);
            }
        }

        private void CopySurface(nint surface, BitmapData target, Rectangle region,
            Rectangle bounds, Rectangle intersection)
        {
            nint texture = TextureFromSurface(surface);
            try
            {
                var desc = GetTextureDesc(texture);
                if (desc.Width != bounds.Width || desc.Height != bounds.Height || desc.Format != 87)
                    throw new InvalidOperationException(
                        $"Unexpected WGC frame {desc.Width}x{desc.Height}, format {desc.Format}, expected BGRA8 {bounds.Size}.");

                // Each pool delivers one frame. Only stage the requested part and copy
                // directly into the caller's bitmap, without a second full-size image.
                using var staging = new StagingTexture(_resources.Device, (uint)intersection.Width,
                    (uint)intersection.Height, desc.Format);
                nint context = _resources.Context;
                if (intersection == bounds)
                    CopyResource(context, staging.Pointer, texture);
                else
                    CopySubresourceRegion(context, staging.Pointer, texture, new Box
                    {
                        Left = (uint)(intersection.Left - bounds.Left),
                        Top = (uint)(intersection.Top - bounds.Top),
                        Right = (uint)(intersection.Right - bounds.Left),
                        Bottom = (uint)(intersection.Bottom - bounds.Top),
                        Back = 1
                    });

                var mapped = Map(context, staging.Pointer);
                try
                {
                    DesktopDuplicationCapture.CopyMappedRows(mapped.DataPointer, (int)mapped.RowPitch,
                        target, region, intersection, intersection);
                }
                finally { Unmap(context, staging.Pointer); }
            }
            finally { ReleaseCom(ref texture); }
        }

        private static void TryConfigureSession(ComPtr session)
        {
            try
            {
                using var cursor = session.Query("2C39AE40-7D2E-5044-804E-8B6799D4CF9E");
                cursor.Set(7, (byte)0); // IsCursorCaptureEnabled
            }
            catch { /* optional on older Windows */ }
            if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000)) return;
            try
            {
                using var border = session.Query("F2CDD966-22AE-5EA1-9596-3A289344C3BE");
                border.Set(7, (byte)0); // IsBorderRequired
            }
            catch { /* denied; the border stays but capture still works */ }
        }

        public void Dispose()
        {
            try { _session.Close(); }
            finally { _framePool.Close(); }
        }
    }

    private sealed class DeviceResources : IDisposable
    {
        public nint Device;
        public nint Context;
        public ComPtr WinRtDevice { get; }

        public DeviceResources()
        {
            CreateDevice(0, out Device, out Context);
            try { WinRtDevice = CreateWinRtDevice(Device); }
            catch
            {
                ReleaseCom(ref Context);
                ReleaseCom(ref Device);
                throw;
            }
        }

        public void Dispose()
        {
            try { WinRtDevice.Close(); }
            finally
            {
                ReleaseCom(ref Context);
                ReleaseCom(ref Device);
            }
        }
    }

    // Exercise the same free-threaded pool and readback with a caller-owned HWND.
    internal static Bitmap CaptureWindow(nint hwnd)
    {
        using var item = CreateItem(hwnd, window: true);
        long size = item.Get<long>(7);
        var bounds = new Rectangle(0, 0, (int)size, (int)(size >> 32));
        using var resources = new DeviceResources();
        using var display = new DisplayCapture(resources, item);
        var result = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
        try
        {
            var target = result.LockBits(bounds, ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
            try { display.CopyInto(target, bounds, bounds, bounds, out _, out _); }
            finally { result.UnlockBits(target); }
            return result;
        }
        catch { result.Dispose(); throw; }
    }

    private static unsafe ComPtr CreateItem(nint handle, bool window)
    {
        if (handle == 0)
            throw new Win32Exception("Capture handle was not found.");

        using var factory = Factory("Windows.Graphics.Capture.GraphicsCaptureItem", "3628E81B-3CAC-4C60-B7F4-23CE0E0C3356");
        Guid itemId = new("79C3F95B-31F7-4EC2-A464-632EF5D30760");
        nint item;
        // IGraphicsCaptureItemInterop.CreateForWindow / CreateForMonitor
        Check(((delegate* unmanaged[Stdcall]<nint, nint, Guid*, nint*, int>)factory[window ? 3 : 4])(
            factory.Ptr, handle, &itemId, &item));
        return new(item);
    }

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromPoint(POINT pt, uint flags);

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct POINT(int x, int y)
    {
        public readonly int X = x;
        public readonly int Y = y;
    }
}
