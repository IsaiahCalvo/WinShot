using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Recording;
using WinShot.Scrolling;
using SD = System.Drawing;

namespace WinShot.Capture;

/// <summary>Two click-through, per-pixel alpha windows. A separate window queue keeps
/// position changes independent of the selector's loupe painting and input processing.
/// The hooks and all selection state stay on the selector thread.</summary>
internal sealed class SelectorCrosshairOverlay : IDisposable
{
    private const uint Layered = 0x80000, Transparent = 0x20, Topmost = 8, NoActivate = 0x08000000, ToolWindow = 0x80;
    private const uint BaseFlags = 0x0001 | 0x0010 | 0x0200; // NOSIZE, NOACTIVATE, NOOWNERZORDER
    private const uint MoveFlags = BaseFlags | 0x0004; // NOZORDER only for ordinary moves
    private const uint RaiseFlags = BaseFlags | 0x0040; // SHOWWINDOW
    private const nint HwndTopmost = -1;
    internal const int ControlMessage = 0x8005; // WM_APP + 5
    private readonly nint _selector;
    private readonly Action<SD.Point>? _track;
    private readonly Hook _keyboardCallback;
    private nint _keyboardHook;
    private readonly Func<SD.Point, SD.Rectangle> _monitorAt;
    private readonly Hook _callback;
    private nint _hook;
    private readonly Thread _thread;
    private readonly AutoResetEvent _wake = new(false);
    private Action? _command;
    private volatile bool _closing;
    private SD.Rectangle _bounds;
    private SD.Point _position;
    private int _radius;
    private long _latestPoint;
    private int _moveQueued;
    private volatile bool _failed;

    internal nint Vertical { get; private set; }
    internal nint Horizontal { get; private set; }
    internal bool Visible { get; private set; }
    internal bool Hooked => _hook != 0;
    internal bool KeyboardHooked => _keyboardHook != 0;

    internal SelectorCrosshairOverlay(Func<SD.Point, SD.Rectangle> monitorAt, SD.Point initial,
        Action<SD.Point>? track = null, nint selector = 0)
    {
        _monitorAt = monitorAt;
        _callback = MouseInput;
        _selector = selector;
        _track = track;
        _keyboardCallback = KeyboardInput;
        _thread = new Thread(Run) { IsBackground = true, Name = "Selector crosshairs" };
        _thread.SetApartmentState(ApartmentState.STA);
        _thread.Start();
        try
        {
            // Prepare even in Ctrl-only mode so the first key press only shows the windows.
            if (Prepare(initial))
            {
                var module = GetModuleHandleW(null);
                _hook = SetWindowsHookExW(14, _callback, module, 0); // WH_MOUSE_LL
                if (_selector != 0)
                    _keyboardHook = SetWindowsHookExW(13, _keyboardCallback, module, 0); // WH_KEYBOARD_LL
            }
            else
                Dispose();
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    // A kernel event wakes the window thread without posting into USER32 while
    // the compositor holds the desktop lock. Pump messages between moves so
    // these windows also respond normally to synchronous system notifications.
    private void Run()
    {
        try
        {
            Vertical = CreateStrip();
            Horizontal = CreateStrip();
            nint signal = _wake.SafeWaitHandle.DangerousGetHandle();
            while (!_closing)
            {
                uint wait = MsgWaitForMultipleObjectsEx(1, ref signal, uint.MaxValue, 0x04ff, 4); // QS_ALLINPUT, MWMO_INPUTAVAILABLE
                if (wait == uint.MaxValue) break;
                if (_closing) break;
                if (wait == 0)
                {
                    if (Interlocked.Exchange(ref _command, null) is { } command) command();
                    else if (Interlocked.Exchange(ref _moveQueued, 0) != 0) MoveLatest();
                }
                while (PeekMessageW(out var message, 0, 0, 0, 1)) // PM_REMOVE
                    DispatchMessageW(ref message);
            }
        }
        finally
        {
            if (Vertical != 0) DestroyWindow(Vertical);
            if (Horizontal != 0) DestroyWindow(Horizontal);
            Vertical = Horizontal = 0;
        }
    }

    // Only transitions need a reply. A resize or hide supersedes any queued move.
    private bool Invoke(Func<bool> action)
    {
        var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        Interlocked.Exchange(ref _moveQueued, 0);
        Interlocked.Exchange(ref _command, () =>
        {
            try { done.SetResult(action()); }
            catch (Exception ex) { done.SetException(ex); }
        });
        _wake.Set();
        while (!done.Task.Wait(100))
            if (!_thread.IsAlive) return false;
        return done.Task.GetAwaiter().GetResult();
    }

    private static nint CreateStrip()
    {
        nint window = CreateWindowExW(Layered | Transparent | Topmost | NoActivate | ToolWindow,
            "STATIC", null, 0x80000000, 0, 0, 1, 1, 0, 0, 0, 0); // WS_POPUP
        if (window != 0) CaptureExclusion.Apply(window);
        return window;
    }

    private nint KeyboardInput(int code, nint message, nint data)
    {
        // The hook runs before the async key state changes. Forward only Ctrl edges,
        // without waiting for the window thread or consuming the user's keystroke.
        if (code >= 0 && Marshal.ReadInt32(data) is 0x11 or 0xA2 or 0xA3)
            PostMessageW(_selector, ControlMessage, message, 0);
        return CallNextHookEx(0, code, message, data);
    }

    private nint MouseInput(int code, nint message, nint data)
    {
        if (code >= 0 && message == 0x0200) // WM_MOUSEMOVE, MSLLHOOKSTRUCT starts with POINT
        {
            try
            {
                var point = new SD.Point(Marshal.ReadInt32(data), Marshal.ReadInt32(data, 4));
                if (_track != null) _track(point);
                else if (Visible) ShowAt(point);
            }
            catch (Exception) { Hide(); } // Never propagate an exception through the hook chain.
        }
        return CallNextHookEx(0, code, message, data);
    }

    private bool Prepare(SD.Point point)
    {
        var bounds = _monitorAt(point);
        int radius = Math.Max(2, RecordingMonitorDpi.Px(2, RecordingMonitorDpi.ScaleFor(bounds)));
        int thickness = 2 * radius + 1;
        if (!Invoke(() => Vertical != 0 && Horizontal != 0 &&
            Upload(Vertical, new(thickness, bounds.Height), new(point.X - radius, bounds.Top), true) &&
            Upload(Horizontal, new(bounds.Width, thickness), new(bounds.Left, point.Y - radius), false)))
            return false;
        _bounds = bounds;
        _radius = radius;
        _position = point;
        return true;
    }

    // For tests on non-input desktops where Windows denies screen DC readback.
    internal static Action<nint, AlphaOverlayWindow.ReusableFrame>? FramePresented;

    private static bool Upload(nint window, SD.Size size, SD.Point origin, bool vertical)
    {
        using var frame = new AlphaOverlayWindow.ReusableFrame();
        var graphics = frame.Begin(size);
        if (graphics is null) return false;
        int center = (vertical ? size.Width : size.Height) / 2;
        using var halo = new SD.SolidBrush(SD.Color.FromArgb(155, SD.Color.Black));
        if (vertical)
        {
            graphics.FillRectangle(halo, center - 1, 0, 3, size.Height);
            graphics.FillRectangle(SD.Brushes.White, center, 0, 1, size.Height);
        }
        else
        {
            graphics.FillRectangle(halo, 0, center - 1, size.Width, 3);
            graphics.FillRectangle(SD.Brushes.White, 0, center, size.Width, 1);
        }
        if (!frame.Present(window, size, origin)) return false;
        FramePresented?.Invoke(window, frame);
        return true;
    }

    internal void ShowAt(SD.Point point)
    {
        if (Vertical == 0) return;
        if (_failed)
        {
            Dispose();
            return;
        }
        if (Visible && point == _position) return;
        bool changedMonitor = !_bounds.Contains(point);
        if (changedMonitor && !Prepare(point))
        {
            // Return drawing to the selector if the new monitor cannot be uploaded.
            Dispose();
            return;
        }
        if (Visible && !changedMonitor)
        {
            // Even an async SetWindowPos can wait on the other strip's desktop lock.
            // Keep at most one outstanding pair, so a high polling rate never builds a backlog.
            _position = point;
            Volatile.Write(ref _latestPoint, ((long)point.X << 32) | (uint)point.Y);
            if (Interlocked.Exchange(ref _moveQueued, 1) == 0) _wake.Set();
            return;
        }
        if (!Invoke(() => Position(point, RaiseFlags)))
        {
            Dispose();
            return;
        }
        _position = point;
        Visible = true;
    }

    internal void RaiseAbove()
    {
        if (Visible && !Invoke(() => Position(_position, RaiseFlags)))
            Dispose();
    }

    private void MoveLatest()
    {
        long packed = Volatile.Read(ref _latestPoint);
        if (!Position(new SD.Point((int)(packed >> 32), (int)packed), MoveFlags))
            _failed = true;
    }

    private bool Position(SD.Point point, uint flags) =>
        SetWindowPos(Vertical, HwndTopmost, point.X - _radius, _bounds.Top, 0, 0, flags) &&
        SetWindowPos(Horizontal, HwndTopmost, _bounds.Left, point.Y - _radius, 0, 0, flags);

    internal void Hide()
    {
        if (!Visible) return;
        Visible = false;
        Invoke(() =>
        {
            ShowWindow(Vertical, 0);
            ShowWindow(Horizontal, 0);
            return true;
        });
    }

    public void Dispose()
    {
        Visible = false;
        if (_hook != 0) UnhookWindowsHookEx(_hook);
        _hook = 0;
        if (_keyboardHook != 0) UnhookWindowsHookEx(_keyboardHook);
        _keyboardHook = 0;
        if (_closing) return;
        _closing = true;
        _wake.Set();
        _thread.Join();
        _wake.Dispose();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Message
    {
        public nint Window;
        public uint Id;
        public nuint WParam;
        public nint LParam;
        public uint Time;
        public int X, Y;
        public uint Private;
    }

    [DllImport("user32.dll")] private static extern uint MsgWaitForMultipleObjectsEx(uint count, ref nint handles, uint timeout, uint mask, uint flags);
    [DllImport("user32.dll")] private static extern bool PeekMessageW(out Message message, nint window, uint min, uint max, uint remove);
    [DllImport("user32.dll")] private static extern nint DispatchMessageW(ref Message message);
    [DllImport("user32.dll")] private static extern bool PostMessageW(nint window, int id, nint wParam, nint lParam);
    private delegate nint Hook(int code, nint message, nint data);
    [DllImport("user32.dll")] private static extern nint SetWindowsHookExW(int id, Hook hook, nint module, uint thread);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(nint hook);
    [DllImport("user32.dll")] private static extern nint CallNextHookEx(nint hook, int code, nint message, nint data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint GetModuleHandleW(string? name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint CreateWindowExW(uint exStyle, string cls, string? title, uint style,
        int x, int y, int width, int height, nint owner, nint menu, nint instance, nint param);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after, int x, int y, int w, int h, uint flags);
    [DllImport("user32.dll")] private static extern bool ShowWindow(nint window, int command);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint window);
}
