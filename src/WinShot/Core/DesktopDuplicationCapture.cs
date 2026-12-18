using System.Runtime.ExceptionServices;
using System.Drawing;
using System.Drawing.Imaging;
using static WinShot.Core.NativeDxgi;
using WF = System.Windows.Forms;

namespace WinShot.Core;

internal static class DesktopDuplicationCapture
{
    private const int FirstFrameTimeoutMs = 20;
    private const int FailureCooldownMs = 30_000;
    private const int CaptureAttemptTimeoutMs = 2_500;
    // Background probes run off the user path, so they can afford a generous allowance —
    // see WindowsGraphicsCaptureCapture.ProbeTimeoutMs.
    private const int ProbeTimeoutMs = 10_000;
    private const int AccessDeniedCooldownMs = 10 * 60 * 1000;
    private const uint DxgiErrorWaitTimeout = 0x887A0027;
    private const uint HResultAccessDenied = 0x80070005;
    // No idle eviction. The device used to be dropped after ten idle minutes (thirty
    // seconds before that), and warm-vs-cold is the whole difference between the selector
    // opening already frozen and it opening clear and fading: 13 ms against 155 ms on a
    // three-monitor desktop (tools/bench-capture). A screenshot tool is mostly used after
    // long idle stretches, so the eviction made the slow open the common one. Isaiah chose
    // instant over the ~35 MB the device holds (2026-11-02). It is still rebuilt after a
    // failure, a display change or an unlock (App keeps it warm), and released for a
    // recording and on exit.
    private static readonly object Gate = new();
    private static readonly Dictionary<string, DisplayCapture> Displays = new(StringComparer.OrdinalIgnoreCase);
    // Both dictionaries belong to Gate. Outputs own their textures and duplications,
    // while the cache owns the device until all outputs have been released.
    private static readonly Dictionary<long, AdapterDevice> Adapters = new();
    private static long _disabledUntilTick;
    // Starts in probation (1) — see WindowsGraphicsCaptureCapture._lastAttemptFailed.
    private static int _lastAttemptFailed = 1;
    private static int _probeActive;
    private static int _attemptInFlight;
    private static int _started;

    internal static bool HasStarted => Volatile.Read(ref _started) != 0;

    // Never create a duplication on the hotkey thread. The existing warm probe
    // owns cold start, failure cooldowns and the deferred CPU fallback.
    internal static GpuDesktopSnapshot? CaptureGpuSnapshot()
    {
        if (IsTemporarilyUnavailable || !Monitor.TryEnter(Gate)) return null;
        var snapshot = new GpuDesktopSnapshot();
        try
        {
            if (!HasWarmDisplaysFor(CaptureService.VirtualScreen)) return null;
            foreach (var screen in WF.Screen.AllScreens.DistinctBy(s => s.Bounds))
            {
                var display = Displays[screen.DeviceName];
                lock (display.Adapter) display.Freeze(snapshot);
            }
            return snapshot;
        }
        catch (Exception ex)
        {
            snapshot.Dispose();
            Log.Error("GPU freeze unavailable, retrying with CPU capture", ex);
            if (ex is DuplicationLostException)
            {
                Reset();
                StartBackgroundProbe(CaptureService.VirtualScreen);
            }
            return null;
        }
        finally { Monitor.Exit(Gate); }
    }

    public static void Warm(Rectangle screenRect)
    {
        if (!IsTemporarilyDisabled() && Volatile.Read(ref _lastAttemptFailed) != 0)
            StartBackgroundProbe(screenRect);
    }

    public static bool TryCaptureRegion(Rectangle screenRect, out Bitmap? bitmap)
    {
        bitmap = null;
        if (IsTemporarilyDisabled())
            return false;

        // Circuit breaker — see WindowsGraphicsCaptureCapture.TryCaptureRegion: after any
        // failure, captures drop straight to BitBlt (instant) and a background probe
        // re-enables duplication once a healthy capture is observed.
        if (Volatile.Read(ref _lastAttemptFailed) != 0)
        {
            StartBackgroundProbe(screenRect);
            return false;
        }

        return TryCaptureBounded(screenRect, CaptureAttemptTimeoutMs, out bitmap);
    }

    /// <summary>
    /// Captures ONLY if the duplication devices for this screen set are already built, and
    /// returns false instantly otherwise — it never creates a device and never blocks.
    ///
    /// This is what lets the selector open already frozen. The overlay's freeze frame used to
    /// be fetched after the surfaces were on screen, because every source cost hundreds of
    /// milliseconds; a warm duplication device answers in 13 ms, which is inside the budget
    /// for grabbing the frame BEFORE the first paint. The caller is on the UI thread with an
    /// overlay to open, so a cold device must cost it nothing at all: it takes the deferred
    /// path instead, and that capture leaves the device warm for next time.
    /// </summary>
    public static bool TryCaptureWarm(Rectangle screenRect, out Bitmap? bitmap,
        List<Rectangle>? reusedScreens = null)
    {
        bitmap = null;
        reusedScreens?.Clear();
        if (IsTemporarilyDisabled() || Volatile.Read(ref _lastAttemptFailed) != 0)
            return false;

        // TryEnter with no wait: a background probe or a recording start can hold the gate
        // inside a native call for a long time, and blocking here would stall the hotkey.
        if (!Monitor.TryEnter(Gate))
            return false;
        bool rebuild = false;
        try
        {
            if (!HasWarmDisplaysFor(screenRect))
                return false;

            bitmap = CaptureRegionCore(screenRect, reusedScreens);
            return true;
        }
        catch (DuplicationLostException ex)
        {
            // Building a device costs ~150 ms, too long to spend here on the hotkey's
            // thread. This open takes the deferred path, and the rebuild runs behind it.
            Log.Info($"{ex.Message} Rebuilding it; this capture opens deferred.");
            Reset();
            bitmap = null;
            rebuild = true;
            return false;
        }
        catch (Exception ex)
        {
            if (!IsWaitTimeout(ex))
                Log.Error("Warm desktop duplication capture failed; deferring the freeze", ex);
            DisableTemporarily(ex);
            Volatile.Write(ref _lastAttemptFailed, 1);
            Reset();
            bitmap = null;
            return false;
        }
        finally
        {
            Monitor.Exit(Gate);
            if (rebuild)
                StartBackgroundProbe(screenRect);
        }
    }

    /// <summary>
    /// Drops the devices and builds them again off the user path. For the moments Windows is
    /// known to take duplication away (display change, unlock, resume): probing the old
    /// devices then only re-read their last copies, so the rebuild never happened.
    /// </summary>
    public static void Rebuild(Rectangle screenRect, int waitMs = 1000)
    {
        ReleaseResources(waitMs);
        StartBackgroundProbe(screenRect);
    }

    /// <summary>True when every display overlapping <paramref name="screenRect"/> already has
    /// a cached duplication whose bounds still match. Caller holds <see cref="Gate"/>.</summary>
    private static bool HasWarmDisplaysFor(Rectangle screenRect)
    {
        bool any = false;
        foreach (var screen in WF.Screen.AllScreens)
        {
            Rectangle overlap = Rectangle.Intersect(screen.Bounds, screenRect);
            if (overlap.Width < 1 || overlap.Height < 1)
                continue;
            any = true;
            if (!Displays.TryGetValue(screen.DeviceName, out var display) ||
                display.ScreenBounds != screen.Bounds)
            {
                return false;
            }
        }

        return any;
    }

    private static bool TryCaptureBounded(Rectangle screenRect, int timeoutMs, out Bitmap? bitmap)
    {
        bitmap = null;

        // At most one attempt worker — see WindowsGraphicsCaptureCapture.TryCaptureBounded.
        if (Interlocked.CompareExchange(ref _attemptInFlight, 1, 0) != 0)
            return false;

        // Same GPU-contention hazard as Windows Graphics Capture: DXGI duplication setup
        // can stall for minutes (not fail) while remote-control software holds the capture
        // path. Bound the attempt so callers drop to BitBlt; the stalled attempt cleans
        // itself up whenever the native call finally returns.
        Task<Bitmap?> attempt = Task.Run(() =>
        {
            try
            {
                return CaptureRegionGated(screenRect);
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

        // Cooldown first, then the flag — see WindowsGraphicsCaptureCapture.TryCaptureBounded.
        DisableTemporarily(FailureCooldownMs);
        Volatile.Write(ref _lastAttemptFailed, 1);
        Log.Info(
            $"Desktop duplication still starting after {timeoutMs} ms; " +
            $"using GDI fallback and skipping duplication for {FailureCooldownMs / 1000} s.");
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
        Volatile.Write(ref _started, 1);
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
                    Log.Info("Desktop duplication probe succeeded; re-enabling duplication for captures.");
                }
                // A busy attempt is not a failure. Failed captures already set their cooldown.
            }
            catch (Exception ex)
            {
                Log.Error("Desktop duplication probe failed", ex);
                if (!IsTemporarilyDisabled())
                    DisableTemporarily(FailureCooldownMs);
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
            try
            {
                try
                {
                    return CaptureRegionCore(screenRect);
                }
                catch (DuplicationLostException ex)
                {
                    // Rebuild and go again once: a fresh duplication of the same screen
                    // has a real frame, where the lost one only had an old copy.
                    Log.Info($"{ex.Message} Rebuilding it and capturing again.");
                    Reset();
                    return CaptureRegionCore(screenRect);
                }
            }
            catch (Exception ex)
            {
                if (IsAccessDenied(ex))
                    Log.Info("Desktop duplication unavailable; using GDI capture fallback.");
                else if (!IsWaitTimeout(ex))
                    Log.Error("Desktop duplication capture failed; falling back to GDI", ex);
                DisableTemporarily(ex);
                Reset();
                return null;
            }
        }
    }

    // Probation counts as unavailable so CaptureService picks its fast BitBlt branch
    // instead of the slower CAPTUREBLT path while duplication is sidelined.
    public static bool IsTemporarilyUnavailable =>
        IsTemporarilyDisabled() || Volatile.Read(ref _lastAttemptFailed) != 0;

    public static void ReleaseResources(int timeoutMs = 250)
    {
        // Best-effort: a stalled attempt can hold the gate for minutes inside a native
        // call — never block app shutdown on it; the abandoned worker cleans up via
        // Reset() in its own failure path whenever the native call returns.
        // (Recording start passes a longer timeout: it must win the gate from a
        // background probe or the recorder's own duplication fails.)
        if (!Monitor.TryEnter(Gate, timeoutMs))
            return;
        try
        {
            Reset();
        }
        finally
        {
            Monitor.Exit(Gate);
        }
    }

    private static bool IsTemporarilyDisabled() =>
        Environment.TickCount64 < Interlocked.Read(ref _disabledUntilTick);

    private static void DisableTemporarily(Exception ex) =>
        DisableTemporarily(IsAccessDenied(ex) ? AccessDeniedCooldownMs : FailureCooldownMs);

    private static void DisableTemporarily(int cooldownMs) =>
        Interlocked.Exchange(ref _disabledUntilTick, Environment.TickCount64 + cooldownMs);

    /// <summary>
    /// Whether a failed AcquireNextFrame leaves the frame already held still true. Only a
    /// wait timeout does: the screen simply has not changed. Every other failure means this
    /// duplication will never deliver again and must be rebuilt.
    /// </summary>
    internal static bool KeepsLastFrame(uint hresult) => hresult == DxgiErrorWaitTimeout;

    private static bool IsWaitTimeout(Exception ex) =>
        unchecked((uint)ex.HResult) == DxgiErrorWaitTimeout ||
        ex.Message.Contains("DXGI_ERROR_WAIT_TIMEOUT", StringComparison.OrdinalIgnoreCase) ||
        ex.Message.Contains("WaitTimeout", StringComparison.OrdinalIgnoreCase);

    private static bool IsAccessDenied(Exception ex) =>
        unchecked((uint)ex.HResult) == HResultAccessDenied ||
        ex.Message.Contains("E_ACCESSDENIED", StringComparison.OrdinalIgnoreCase) ||
        ex.Message.Contains("Access is denied", StringComparison.OrdinalIgnoreCase);

    private sealed record CapturePlan(Rectangle Region, WF.Screen[] Screens, DisplayCapture[] Displays,
        DisplayCapture[][]? AdapterGroups, bool ParallelCopy);
    private static CapturePlan? _plan;

    private static Bitmap CaptureRegionCore(Rectangle screenRect, List<Rectangle>? reusedScreens = null)
    {
        if (screenRect.Width < 1 || screenRect.Height < 1)
            throw new ArgumentException("Capture region is empty.", nameof(screenRect));

        // Gate serializes captures. Reuse the display list while the monitor
        // set and region stay the same, without retaining any screenshot pixels.
        var screens = WF.Screen.AllScreens;
        if (_plan is not { } plan || plan.Region != screenRect || plan.Screens != screens)
        {
            var selected = new List<DisplayCapture>(screens.Length);
            foreach (var screen in screens)
                if (screen.Bounds.IntersectsWith(screenRect))
                    selected.Add(GetDisplay(screen));
            if (selected.Count == 0)
                throw new InvalidOperationException("Capture region does not overlap any display.");
            var bounds = selected.Select(d => d.ScreenBounds).ToArray();
            var groups = selected.Any(d => d.Adapter != selected[0].Adapter)
                ? selected.GroupBy(d => d.Adapter).Select(g => g.ToArray()).ToArray()
                : null;
            _plan = plan = new CapturePlan(screenRect, screens, selected.ToArray(),
                groups, CaptureService.CanCopyInParallel(bounds));
        }

        var displays = plan.Displays;
        // Submit every GPU copy before mapping any staging texture.
        static void Refresh(DisplayCapture[] group)
        {
            lock (group[0].Adapter)
                foreach (var display in group) display.RefreshFrameIfAvailable();
        }

        if (plan.AdapterGroups is null)
            Refresh(displays);
        else
        {
            try { Parallel.ForEach(plan.AdapterGroups, Refresh); }
            catch (AggregateException ex) { RethrowCaptureFailure(ex); }
        }

        var result = new Bitmap(screenRect.Width, screenRect.Height, PixelFormat.Format32bppRgb);
        try
        {
            var targetData = result.LockBits(
                new Rectangle(0, 0, result.Width, result.Height),
                ImageLockMode.WriteOnly,
                PixelFormat.Format32bppRgb);

            try
            {
                if (plan.ParallelCopy)
                {
                    try { Parallel.ForEach(displays, display => display.CopyInto(targetData, screenRect)); }
                    catch (AggregateException ex) { RethrowCaptureFailure(ex); }
                }
                else
                {
                    foreach (var display in displays) display.CopyInto(targetData, screenRect);
                }
            }
            finally { result.UnlockBits(targetData); }

            // Collect after the parallel copies finish. A newly acquired desktop
            // image can have an old timestamp if that display has been idle.
            if (reusedScreens is not null)
                foreach (var display in displays)
                    if (display.LastAction != FrameAction.Copy)
                        reusedScreens.Add(display.ScreenBounds);

            return result;
        }
        catch
        {
            result.Dispose();
            throw;
        }
    }

    // Preserve the single rebuild on access loss and the longer denial cooldown.
    private static void RethrowCaptureFailure(AggregateException ex)
    {
        var failures = ex.Flatten().InnerExceptions;
        ExceptionDispatchInfo.Capture(failures.FirstOrDefault(IsAccessDenied)
            ?? failures.FirstOrDefault(e => e is not DuplicationLostException)
            ?? failures[0]).Throw();
    }

    private static DisplayCapture GetDisplay(WF.Screen screen)
    {
        if (Displays.TryGetValue(screen.DeviceName, out var existing) &&
            existing.ScreenBounds == screen.Bounds)
        {
            return existing;
        }

        if (existing is not null)
        {
            Displays.Remove(screen.DeviceName);
            existing.Dispose();
            if (!Displays.Values.Any(display => display.Adapter == existing.Adapter))
            {
                Adapters.Remove(existing.Adapter.Luid);
                existing.Adapter.Dispose();
            }
        }

        using var factory = CreateDXGIFactory1<IDXGIFactory1>();
        for (uint a = 0; factory.EnumAdapters1(a, out var adapter).Found; a++)
        {
            using (adapter)
            {
                for (uint i = 0; adapter.EnumOutputs(i, out var output); i++)
                {
                    try
                    {
                        if (!GetOutputDesc(output).Matches(screen.DeviceName)) continue;
                        var shared = GetAdapter(Adapters, adapter);
                        var display = new DisplayCapture(screen, shared, output);
                        try { Displays.Add(screen.DeviceName, display); }
                        catch { display.Dispose(); throw; }
                        return display;
                    }
                    finally { ReleaseCom(ref output); }
                }
            }
        }
        throw new InvalidOperationException($"Display output not found: {screen.DeviceName}");
    }

    internal static AdapterDevice GetAdapter(Dictionary<long, AdapterDevice> cache, Adapter adapter)
    {
        long luid = adapter.Luid;
        if (cache.TryGetValue(luid, out var shared)) return shared;
        shared = new AdapterDevice(luid, adapter);
        try { cache.Add(luid, shared); }
        catch { shared.Dispose(); throw; }
        return shared;
    }

    internal sealed class AdapterDevice : IDisposable
    {
        // Stable identities for the two shared owners. Neither is created per frame.
        internal sealed class Handle
        {
            internal nint NativePointer;
        }

        public readonly long Luid;
        public readonly Handle Device = new();
        public readonly Handle Context = new();

        public AdapterDevice(long luid, Adapter adapter)
        {
            Luid = luid;
            CreateDevice(adapter.Pointer, out Device.NativePointer, out Context.NativePointer);
        }

        public void Dispose()
        {
            ReleaseCom(ref Context.NativePointer);
            ReleaseCom(ref Device.NativePointer);
        }
    }

    private static void Reset()
    {
        _plan = null;
        foreach (var display in Displays.Values)
            display.Dispose();
        Displays.Clear();
        foreach (var adapter in Adapters.Values)
            adapter.Dispose();
        Adapters.Clear();
    }

    internal enum FrameAction { Keep, Seed, Copy }

    internal static FrameAction NextFrame(string screen, bool hasFrame, uint error, long presentTime)
    {
        if (error != 0 && !KeepsLastFrame(error))
            throw new DuplicationLostException(screen, error);
        if (error == 0 && presentTime != 0)
            return FrameAction.Copy;
        return hasFrame ? FrameAction.Keep : FrameAction.Seed;
    }

    private sealed class DisplayCapture : IDisposable
    {
        public AdapterDevice Adapter { get; }
        private nint Context => Adapter.Context.NativePointer;
        private Duplication _duplication;
        private StagingTexture _staging;
        private bool _hasFrame;
        private readonly GpuDesktopSnapshot.Frame _gpuFrame = new();

        internal void Freeze(GpuDesktopSnapshot snapshot)
        {
            RefreshFrameIfAvailable(gpu: true);
            if (!_hasFrame) throw new InvalidOperationException("No desktop image available.");
            // An idle monitor may still have its last image in the CPU path's
            // staging resource. Promote it once without mapping it.
            nint device = Adapter.Device.NativePointer;
            if (_gpuFrame.Texture == 0) _gpuFrame.Copy(device, Context, ScreenBounds, _staging.Pointer);
            snapshot.Add(ScreenBounds, Adapter, device, Context, _gpuFrame.Texture, _gpuFrame);
        }

        public FrameAction LastAction { get; private set; }

        private readonly string _deviceName;

        public DisplayCapture(WF.Screen screen, AdapterDevice adapter, nint output)
        {
            ScreenBounds = screen.Bounds;
            _deviceName = screen.DeviceName;
            Adapter = adapter;
            try
            {
                _duplication = new Duplication(output, adapter.Device.NativePointer);
                var mode = _duplication.GetDesc().Mode;
                if (mode.Width != ScreenBounds.Width || mode.Height != ScreenBounds.Height)
                    throw new InvalidOperationException(
                        $"Display duplication size {mode.Width}x{mode.Height} does not match screen bounds {ScreenBounds.Size}.");

                _staging = new StagingTexture(adapter.Device.NativePointer, mode.Width, mode.Height,
                    mode.Format, writable: true);
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        public Rectangle ScreenBounds { get; }

        public void CopyInto(BitmapData target, Rectangle targetRegion)
        {
            // Only the CPU copies run concurrently on an adapter. A mapped
            // texture belongs exclusively to this display until Unmap.
            MappedSubresource mapped;
            lock (Adapter)
            {
                if (!_hasFrame) Seed();
                if (_gpuFrame.Texture != 0) CopyResource(Context, _staging.Pointer, _gpuFrame.Texture);
                mapped = Map(Context, _staging.Pointer);
            }
            try
            {
                CopyMappedRows(mapped.DataPointer, (int)mapped.RowPitch, target, targetRegion,
                    ScreenBounds, Rectangle.Intersect(ScreenBounds, targetRegion));
            }
            finally
            {
                lock (Adapter) Unmap(Context, _staging.Pointer);
            }
        }

        public void RefreshFrameIfAvailable(bool gpu = false)
        {
            int hr = _duplication.AcquireNextFrame(
                _hasFrame ? 0u : FirstFrameTimeoutMs, out var info, out var resource);
            nint texture = 0;
            try
            {
                LastAction = NextFrame(_deviceName, _hasFrame,
                    hr < 0 ? unchecked((uint)hr) : 0, info.LastPresentTime);
                if (LastAction == FrameAction.Copy)
                {
                    texture = QueryTexture(resource);
                    // Never overwrite a published texture. Subsequent CPU
                    // captures and other selectors may run during this session.
                    if (gpu) _gpuFrame.Copy(Adapter.Device.NativePointer, Context, ScreenBounds, texture);
                    else
                    {
                        CopyResource(Context, _staging.Pointer, texture);
                        _gpuFrame.Dispose();
                    }
                    _hasFrame = true;
                }
            }
            finally
            {
                ReleaseCom(ref texture);
                ReleaseCom(ref resource);
                if (hr >= 0)
                {
                    int release = _duplication.ReleaseFrame();
                    if (release < 0) throw new DuplicationLostException(_deviceName, unchecked((uint)release));
                }
            }
        }

        // A static output can lack a first image. Seed after all frames
        // have been released. The next present replaces this same texture.
        private void Seed()
        {
            var mapped = Map(Context, _staging.Pointer, write: true);
            try
            {
                CaptureService.CopyScreenTile(ScreenBounds, true, mapped.DataPointer, (int)mapped.RowPitch);
                _hasFrame = true;
            }
            finally { Unmap(Context, _staging.Pointer); }
        }

        public void Dispose()
        {
            _gpuFrame.Dispose();
            _staging.Dispose();
            _duplication.Dispose();
        }
    }

    /// <summary>
    /// A screen's duplication is gone for good and has to be built again. Not a failure of
    /// duplication as such, so it does not start a cooldown.
    /// </summary>
    internal sealed class DuplicationLostException : Exception
    {
        public DuplicationLostException(string screenName, uint hresult)
            : base($"Desktop duplication for {screenName} was lost (0x{hresult:X8}).")
        {
            HResult = unchecked((int)hresult);
        }
    }

    internal static unsafe void CopyMappedRows(IntPtr pixels, int pitch, BitmapData target,
        Rectangle targetRegion, Rectangle screenBounds, Rectangle intersection)
    {
        int bytes = checked(intersection.Width * 4);
        byte* src = (byte*)pixels + (intersection.Y - screenBounds.Y) * pitch
            + (intersection.X - screenBounds.X) * 4;
        byte* dst = (byte*)target.Scan0 + (intersection.Y - targetRegion.Y) * target.Stride
            + (intersection.X - targetRegion.X) * 4;
        if (pitch == bytes && target.Stride == bytes && intersection.Width == screenBounds.Width &&
            intersection.Width == targetRegion.Width)
        {
            long total = (long)bytes * intersection.Height;
            Buffer.MemoryCopy(src, dst, total, total);
            return;
        }

        for (int y = 0; y < intersection.Height; y++, src += pitch, dst += target.Stride)
            Buffer.MemoryCopy(src, dst, bytes, bytes);
    }
}
