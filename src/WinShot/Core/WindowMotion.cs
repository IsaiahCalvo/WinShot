using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Core;

/// <summary>
/// The WPF half of the window vocabulary, in one place because three windows were about to
/// grow their own copy: a shell that scales up from 92 % and fades in, the same move reversed
/// on the way out, and the slow breath that says a long operation is still running.
///
/// It works on a shell element inside the window rather than on the <see cref="Window"/>
/// itself: a Window's own RenderTransform is never applied, so the transform has to live on
/// the first child. For standard Win32-framed WPF windows, whole-window opacity is driven
/// through <c>WS_EX_LAYERED</c> + <c>SetLayeredWindowAttributes</c> during the motion so
/// title bar, border and client area arrive and leave together with zero opaque dark-box flash,
/// then <c>WS_EX_LAYERED</c> is removed once the window rests at full opacity.
/// </summary>
internal static class WindowMotion
{
    private const int GwlExStyle = -20;
    private const nint WsExLayered = 0x00080000;
    private const uint LwaAlpha = 0x00000002;
    private const uint WmStyleChanging = 0x007C;
    private const uint WmNcDestroy = 0x0082;
    private const int WmSysCommand = 0x0112;
    private static readonly SubclassProc PreserveLayeredStyle = KeepLayeredStyle;
    private const int ScClose = 0xF060;
    private const uint SwpNoSize = 0x0001;
    private const uint SwpNoZOrder = 0x0004;
    private const uint SwpNoActivate = 0x0010;

    private sealed class WindowMotionState
    {
        public IDisposable? AlphaTween;
        public bool AddedLayeredStyle;
        public double CurrentAlpha = 1.0;
        public HwndSourceHook? CloseHook;
        public HwndSource? CloseHookSource;
    }

    private sealed class FormMotionState
    {
        public IDisposable? OpacityTween;
    }

    private static readonly ConditionalWeakTable<Window, WindowMotionState> WindowStates = new();
    private static readonly ConditionalWeakTable<WF.Form, FormMotionState> FormStates = new();

    /// <summary>Grows the shell from its entrance scale and fades it in. No-op with animations off, except
    /// to put the shell at rest — a shell left at Opacity 0 is an invisible window.</summary>
    public static void PlayEntrance(FrameworkElement? root, ScaleTransform? scale, double startScale = 0.92)
    {
        if (root is null || scale is null)
            return;

        if (!Motion.AnimationsEnabled())
        {
            root.Opacity = 1;
            scale.ScaleX = scale.ScaleY = 1;
            return;
        }

        Duration duration = DurationFrom(root, "MotionEnter", Motion.EnterDurationMs);
        IEasingFunction ease = EaseFrom(root, "EaseOutCubic", EasingMode.EaseOut);

        root.Opacity = 0;
        scale.ScaleX = scale.ScaleY = startScale;
        var fadeIn = new DoubleAnimation(1, duration) { EasingFunction = ease };
        CacheWhileMoving(root, fadeIn);
        root.BeginAnimation(UIElement.OpacityProperty, fadeIn);
        var grow = new DoubleAnimation(1, duration) { EasingFunction = ease };
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, grow);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, grow);
    }

    /// <summary>
    /// Prepares a standard WPF window before its first paint so the whole OS window starts
    /// transparent (zero opaque dark-box flash) and at <paramref name="startScale"/>.
    /// Call from <c>SourceInitialized</c>.
    /// </summary>
    public static void PrepareWholeWindowEntrance(
        Window window,
        FrameworkElement? root,
        ScaleTransform? scale,
        double startScale = 0.92)
    {
        if (!Motion.AnimationsEnabled())
        {
            if (root is not null) root.Opacity = 1;
            if (scale is not null) scale.ScaleX = scale.ScaleY = 1;
            return;
        }

        if (scale is not null)
            scale.ScaleX = scale.ScaleY = startScale;

        IntPtr hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero)
        {
            if (root is not null) root.Opacity = 0;
            return;
        }

        var state = WindowStates.GetOrCreateValue(window);
        EnsureLayered(hwnd, state);
        SetWindowAlpha(hwnd, state, 0d);
    }

    /// <summary>
    /// Smooth 280 ms whole-window entrance: scales <paramref name="root"/> from
    /// <paramref name="startScale"/> (0.92) to 1.0 using <see cref="BitmapCache"/> while
    /// fading the whole HWND from 0 to 1 (<see cref="Motion.EaseOutCubic"/>).
    /// </summary>
    public static void PlayWholeWindowEntrance(
        Window window,
        FrameworkElement? root,
        ScaleTransform? scale,
        double startScale = 0.92)
    {
        if (root is null || scale is null)
            return;

        var state = WindowStates.GetOrCreateValue(window);
        state.AlphaTween?.Dispose();
        state.AlphaTween = null;

        IntPtr hwnd = new WindowInteropHelper(window).Handle;
        if (!Motion.AnimationsEnabled())
        {
            root.BeginAnimation(UIElement.OpacityProperty, null);
            root.Opacity = 1;
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
            scale.ScaleX = scale.ScaleY = 1;
            if (hwnd != IntPtr.Zero) RestoreOpaqueWindow(hwnd, state);
            return;
        }

        if (hwnd == IntPtr.Zero)
        {
            PlayEntrance(root, scale, startScale);
            return;
        }

        root.BeginAnimation(UIElement.OpacityProperty, null);
        root.Opacity = 1;

        Duration duration = DurationFrom(root, "MotionEnter", Motion.EnterDurationMs);
        IEasingFunction ease = EaseFrom(root, "EaseOutCubic", EasingMode.EaseOut);

        scale.ScaleX = scale.ScaleY = startScale;
        var grow = new DoubleAnimation(1, duration) { EasingFunction = ease };
        CacheWhileMoving(root, grow);
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, grow);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, grow);

        EnsureLayered(hwnd, state);
        double fromAlpha = state.CurrentAlpha < 0.99 ? state.CurrentAlpha : 0d;
        SetWindowAlpha(hwnd, state, fromAlpha);
        bool finished = false;
        IDisposable? tween = Motion.Run(
            Motion.EnterDurationMs,
            Motion.EaseOutCubic,
            progress =>
            {
                IntPtr h = new WindowInteropHelper(window).Handle;
                if (h == IntPtr.Zero) return;
                SetWindowAlpha(h, state, fromAlpha + ((1d - fromAlpha) * progress));
            },
            () =>
            {
                finished = true;
                state.AlphaTween = null;
                IntPtr h = new WindowInteropHelper(window).Handle;
                if (h != IntPtr.Zero) RestoreOpaqueWindow(h, state);
            });
        state.AlphaTween = finished ? null : tween;
    }

    /// <summary>
    /// Smooth 220 ms whole-window exit: scales <paramref name="root"/> from 1.0 to 0.96
    /// using <see cref="BitmapCache"/> while fading the whole HWND from current alpha to 0
    /// (<see cref="Motion.EaseInCubic"/>), then invokes <paramref name="onDone"/>.
    /// </summary>
    public static void PlayWholeWindowExit(
        Window window,
        FrameworkElement? root,
        ScaleTransform? scale,
        Action onDone)
    {
        if (root is null || scale is null || !Motion.AnimationsEnabled())
        {
            CancelWindowMotion(window);
            onDone();
            return;
        }

        IntPtr hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero)
        {
            PlayExit(root, scale, onDone);
            return;
        }

        var state = WindowStates.GetOrCreateValue(window);
        state.AlphaTween?.Dispose();
        state.AlphaTween = null;

        Duration duration = DurationFrom(root, "MotionSwap", Motion.SwapMs);
        IEasingFunction ease = EaseFrom(root, "EaseInCubic", EasingMode.EaseIn);

        var shrink = new DoubleAnimation(0.96, duration) { EasingFunction = ease };
        CacheWhileMoving(root, shrink);
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, shrink);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, shrink);

        EnsureLayered(hwnd, state);
        double fromAlpha = state.CurrentAlpha;
        bool finished = false;
        IDisposable? tween = Motion.Run(
            Motion.SwapMs,
            Motion.EaseInCubic,
            progress =>
            {
                IntPtr h = new WindowInteropHelper(window).Handle;
                if (h == IntPtr.Zero) return;
                SetWindowAlpha(h, state, fromAlpha * (1d - progress));
            },
            () =>
            {
                finished = true;
                state.AlphaTween = null;
                onDone();
            });
        state.AlphaTween = finished ? null : tween;
    }

    /// <summary>
    /// Smooth 220 ms minimize-and-fly exit into a target screen rectangle (e.g. a Quick Access
    /// card's bottom-right stack slot). Translates the HWND without triggering WPF layout while
    /// scaling the cached shell down and fading the whole window out (<see cref="Motion.EaseInCubic"/>).
    /// </summary>
    public static void PlayFlyToTargetExit(
        Window window,
        FrameworkElement? root,
        ScaleTransform? scale,
        SD.Rectangle targetScreenRect,
        Action onDone)
    {
        if (root is null || scale is null || !Motion.AnimationsEnabled())
        {
            CancelWindowMotion(window);
            onDone();
            return;
        }

        IntPtr hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero || !GetWindowRect(hwnd, out RECT startRect))
        {
            PlayWholeWindowExit(window, root, scale, onDone);
            return;
        }

        var state = WindowStates.GetOrCreateValue(window);
        state.AlphaTween?.Dispose();
        state.AlphaTween = null;

        int startW = Math.Max(1, startRect.Right - startRect.Left);
        int startH = Math.Max(1, startRect.Bottom - startRect.Top);
        double startCx = startRect.Left + (startW / 2d);
        double startCy = startRect.Top + (startH / 2d);
        double targetCx = targetScreenRect.Left + (targetScreenRect.Width / 2d);
        double targetCy = targetScreenRect.Top + (targetScreenRect.Height / 2d);
        double deltaX = targetCx - startCx;
        double deltaY = targetCy - startCy;
        double endScale = Math.Clamp(
            Math.Min(targetScreenRect.Width / (double)startW, targetScreenRect.Height / (double)startH),
            0.22,
            0.65);

        Duration duration = DurationFrom(root, "MotionSwap", Motion.SwapMs);
        IEasingFunction ease = EaseFrom(root, "EaseInCubic", EasingMode.EaseIn);

        var shrink = new DoubleAnimation(endScale, duration) { EasingFunction = ease };
        CacheWhileMoving(root, shrink);
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, shrink);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, shrink);

        EnsureLayered(hwnd, state);
        double fromAlpha = state.CurrentAlpha;
        bool finished = false;
        IDisposable? tween = Motion.Run(
            Motion.SwapMs,
            Motion.EaseInCubic,
            progress =>
            {
                IntPtr h = new WindowInteropHelper(window).Handle;
                if (h == IntPtr.Zero) return;
                int x = (int)Math.Round(startRect.Left + (deltaX * progress));
                int y = (int)Math.Round(startRect.Top + (deltaY * progress));
                SetWindowPos(h, IntPtr.Zero, x, y, 0, 0, SwpNoSize | SwpNoZOrder | SwpNoActivate);
                SetWindowAlpha(h, state, fromAlpha * (1d - progress));
            },
            () =>
            {
                finished = true;
                state.AlphaTween = null;
                onDone();
            });
        state.AlphaTween = finished ? null : tween;
    }

    /// <summary>
    /// Hooks <c>WM_SYSCOMMAND SC_CLOSE</c> (title-bar X and Alt+F4) so interactive closes play
    /// the smooth exit animation while programmatic <c>Window.Close()</c> stays synchronous.
    /// </summary>
    public static void AttachSystemCloseExit(Window window, Func<bool> canStartExit, Action startExit)
    {
        if (PresentationSource.FromVisual(window) is not HwndSource source)
            return;

        var state = WindowStates.GetOrCreateValue(window);
        if (state.CloseHook is not null)
            return;

        HwndSourceHook hook = (IntPtr _, int msg, IntPtr wParam, IntPtr _, ref bool handled) =>
        {
            if (msg == WmSysCommand
                && ((wParam.ToInt64() & 0xFFF0) == ScClose)
                && Motion.AnimationsEnabled()
                && window.IsVisible)
            {
                handled = true;
                if (canStartExit())
                    startExit();
            }
            return IntPtr.Zero;
        };
        state.CloseHook = hook;
        state.CloseHookSource = source;
        source.AddHook(hook);
    }

    /// <summary>Cancels any in-flight window motion tween and detaches hooks. Call from <c>Closed</c>.</summary>
    public static void CancelWindowMotion(Window window)
    {
        if (!WindowStates.TryGetValue(window, out var state))
            return;
        state.AlphaTween?.Dispose();
        state.AlphaTween = null;
        IntPtr hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd != IntPtr.Zero) RestoreOpaqueWindow(hwnd, state);
        if (state.CloseHook is not null && state.CloseHookSource is not null)
        {
            state.CloseHookSource.RemoveHook(state.CloseHook);
            state.CloseHook = null;
            state.CloseHookSource = null;
        }
    }

    /// <summary>Fades a WinForms window in over 280 ms (<see cref="Motion.EaseOutCubic"/>).</summary>
    public static void PlayFormEntrance(WF.Form form)
    {
        if (form.IsDisposed) return;
        form.Update();
        var state = FormStates.GetOrCreateValue(form);
        state.OpacityTween?.Dispose();
        state.OpacityTween = null;

        if (!Motion.AnimationsEnabled())
        {
            form.Opacity = 1d;
            return;
        }

        double from = form.Opacity;
        if (from >= 1d) return;
        bool finished = false;
        IDisposable? tween = Motion.Run(
            Motion.EnterDurationMs,
            Motion.EaseOutCubic,
            progress =>
            {
                if (!form.IsDisposed)
                    form.Opacity = from + ((1d - from) * progress);
            },
            () =>
            {
                finished = true;
                state.OpacityTween = null;
                if (!form.IsDisposed)
                    form.Opacity = 1d;
            });
        state.OpacityTween = finished ? null : tween;
    }

    /// <summary>Fades a WinForms window out over 220 ms (<see cref="Motion.EaseInCubic"/>) before <paramref name="onDone"/>.</summary>
    public static void PlayFormExit(WF.Form form, Action onDone)
    {
        if (form.IsDisposed || !Motion.AnimationsEnabled())
        {
            CancelFormMotion(form);
            onDone();
            return;
        }

        var state = FormStates.GetOrCreateValue(form);
        state.OpacityTween?.Dispose();
        state.OpacityTween = null;

        double from = form.Opacity;
        bool finished = false;
        IDisposable? tween = Motion.Run(
            Motion.SwapMs,
            Motion.EaseInCubic,
            progress =>
            {
                if (!form.IsDisposed)
                    form.Opacity = from * (1d - progress);
            },
            () =>
            {
                finished = true;
                state.OpacityTween = null;
                onDone();
            });
        state.OpacityTween = finished ? null : tween;
    }

    /// <summary>Stops any in-flight WinForms opacity tween so timer-resolution holders never leak.</summary>
    public static void CancelFormMotion(WF.Form form)
    {
        if (!FormStates.TryGetValue(form, out var state))
            return;
        state.OpacityTween?.Dispose();
        state.OpacityTween = null;
    }

    private static void EnsureLayered(IntPtr hwnd, WindowMotionState state)
    {
        nint ex = GetWindowLongPtr(hwnd, GwlExStyle);
        if ((ex & WsExLayered) == 0)
        {
            // WPF's HWND target clears WS_EX_LAYERED for its ordinary opaque render target
            // during WM_STYLECHANGING, including when it prepares to show or resize the window.
            // Keep the bit for the OS fade while letting WPF process the rest of the message.
            if (!SetWindowSubclass(hwnd, PreserveLayeredStyle, 0, 0))
                return;

            SetWindowLongPtr(hwnd, GwlExStyle, ex | WsExLayered);
            state.AddedLayeredStyle = true;
        }
    }

    private static nint KeepLayeredStyle(nint hwnd, uint message, nint wParam, nint lParam, nuint id, nuint data)
    {
        if (message == WmNcDestroy)
            RemoveWindowSubclass(hwnd, PreserveLayeredStyle, id);

        nint result = DefSubclassProc(hwnd, message, wParam, lParam);
        if (message == WmStyleChanging && wParam == GwlExStyle)
        {
            const int styleNewOffset = sizeof(int);
            Marshal.WriteInt32(lParam, styleNewOffset, Marshal.ReadInt32(lParam, styleNewOffset) | (int)WsExLayered);
        }
        return result;
    }

    private static void SetWindowAlpha(IntPtr hwnd, WindowMotionState state, double alpha)
    {
        double clamped = Math.Clamp(alpha, 0d, 1d);
        state.CurrentAlpha = clamped;
        byte value = (byte)Math.Round(clamped * 255d);
        SetLayeredWindowAttributes(hwnd, 0, value, LwaAlpha);
    }

    private static void RestoreOpaqueWindow(IntPtr hwnd, WindowMotionState state)
    {
        state.CurrentAlpha = 1d;
        nint ex = GetWindowLongPtr(hwnd, GwlExStyle);
        if ((ex & WsExLayered) != 0)
            SetLayeredWindowAttributes(hwnd, 0, 255, LwaAlpha);
        if (state.AddedLayeredStyle)
        {
            RemoveWindowSubclass(hwnd, PreserveLayeredStyle, 0);
            SetWindowLongPtr(hwnd, GwlExStyle, ex & ~WsExLayered);
            state.AddedLayeredStyle = false;
        }
    }

    internal static void AttachDialogEntrance(Window window)
    {
        if (!Motion.AnimationsEnabled() || window.Content is not FrameworkElement content)
            return;

        const double startScale = 0.98;
        var scale = new ScaleTransform(startScale, startScale);
        content.RenderTransform = scale;
        content.RenderTransformOrigin = new Point(0.5, 0.5);
        content.Opacity = 0;
        window.Loaded += (_, _) => PlayEntrance(content, scale, startScale);
    }

    /// <summary>
    /// The entrance played backwards, then <paramref name="onDone"/> — quicker than the
    /// entrance (SwapMs against EnterDurationMs), because leaving should not make the user
    /// wait, and eased the exit way so it reads as the mirror. Calls back synchronously when
    /// animations are off, so a caller can always close in the completion.
    /// </summary>
    public static void PlayExit(FrameworkElement? root, ScaleTransform? scale, Action onDone)
    {
        if (root is null || scale is null || !Motion.AnimationsEnabled())
        {
            onDone();
            return;
        }

        Duration duration = DurationFrom(root, "MotionSwap", Motion.SwapMs);
        IEasingFunction ease = EaseFrom(root, "EaseInCubic", EasingMode.EaseIn);

        var shrink = new DoubleAnimation(0.96, duration) { EasingFunction = ease };
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, shrink);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, shrink);

        var fade = new DoubleAnimation(0, duration) { EasingFunction = ease };
        CacheWhileMoving(root, fade);
        fade.Completed += (_, _) => onDone();
        root.BeginAnimation(UIElement.OpacityProperty, fade);
    }

    /// <summary>A slow breath on the control's own opacity: the one thing on screen that says
    /// work is still happening, without inventing a spinner the app has nowhere else.</summary>
    public static void StartWaitingPulse(UIElement element)
    {
        if (!Motion.AnimationsEnabled())
            return;

        var host = element as FrameworkElement;
        element.BeginAnimation(UIElement.OpacityProperty, new DoubleAnimation(1, 0.55,
            host?.TryFindResource("MotionPulse") as Duration? ?? new Duration(TimeSpan.FromMilliseconds(650)))
        {
            AutoReverse = true,
            RepeatBehavior = RepeatBehavior.Forever,
            EasingFunction = host?.TryFindResource("EaseInOutSine") as IEasingFunction
                             ?? new SineEase { EasingMode = EasingMode.EaseInOut },
        });
    }

    public static void StopWaitingPulse(UIElement element)
    {
        element.BeginAnimation(UIElement.OpacityProperty, null);
        element.Opacity = 1;
    }

    /// <summary>
    /// Scaling a whole window's tree re-tessellates every glyph and path on every frame,
    /// which is where a big window like Settings dropped frames on its way in. Cached as a
    /// bitmap for the length of the move, the GPU just scales one texture. The cache is
    /// dropped the moment the move finishes, so the resting window is drawn crisp as before.
    /// A shell that already carries its own cache is left alone.
    /// </summary>
    private static void CacheWhileMoving(FrameworkElement root, Timeline driver)
    {
        if (root.CacheMode is CacheMode existing && !OurCaches.TryGetValue(existing, out _))
            return;
        // At rest scale on the device's own pixel grid, so there is no blur at 1.0.
        var cache = new BitmapCache { RenderAtScale = 1, SnapsToDevicePixels = true };
        OurCaches.Add(cache, cache);
        root.CacheMode = cache;
        driver.Completed += (_, _) =>
        {
            if (ReferenceEquals(root.CacheMode, cache))
                root.ClearValue(UIElement.CacheModeProperty);
        };
    }

    /// <summary>The caches this class put on, so a later move may replace them.</summary>
    private static readonly ConditionalWeakTable<CacheMode, object> OurCaches = new();

    private static Duration DurationFrom(FrameworkElement host, string key, int fallbackMs) =>
        host.TryFindResource(key) as Duration? ?? new Duration(TimeSpan.FromMilliseconds(fallbackMs));

    private static IEasingFunction EaseFrom(FrameworkElement host, string key, EasingMode mode) =>
        host.TryFindResource(key) as IEasingFunction ?? new CubicEase { EasingMode = mode };

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left, Top, Right, Bottom;
    }

    private delegate nint SubclassProc(nint hwnd, uint message, nint wParam, nint lParam, nuint id, nuint data);

    [DllImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowSubclass(nint window, SubclassProc callback, nuint id, nuint data);

    [DllImport("comctl32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveWindowSubclass(nint window, SubclassProc callback, nuint id);

    [DllImport("comctl32.dll")]
    private static extern nint DefSubclassProc(nint window, uint message, nint wParam, nint lParam);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern nint GetWindowLongPtr64(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    private static extern int GetWindowLong32(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")]
    private static extern nint SetWindowLongPtr64(IntPtr hWnd, int nIndex, nint dwNewLong);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW")]
    private static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);

    private static nint GetWindowLongPtr(IntPtr hWnd, int nIndex) =>
        IntPtr.Size == 8 ? GetWindowLongPtr64(hWnd, nIndex) : GetWindowLong32(hWnd, nIndex);

    private static nint SetWindowLongPtr(IntPtr hWnd, int nIndex, nint value) =>
        IntPtr.Size == 8 ? SetWindowLongPtr64(hWnd, nIndex, value) : SetWindowLong32(hWnd, nIndex, (int)value);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(
        IntPtr hWnd, IntPtr insertAfter, int x, int y, int cx, int cy, uint flags);
}
