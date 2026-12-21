using System.Drawing;
using System.Runtime.InteropServices;

namespace WinShot.Core;

public record WindowInfo(IntPtr Handle, string Title, Rectangle Bounds);

/// <summary>One snappable rectangle: a top-level window, its client area, or a child control.</summary>
public readonly record struct SnapRect(IntPtr Handle, Rectangle Bounds, bool IsWindow);

/// <summary>
/// Enumerates visible top-level windows in z-order (front to back) with their
/// extended frame bounds in physical screen pixels. Used for window snapping.
/// </summary>
public static class WindowEnumerator
{
    private const int DwmwaExtendedFrameBounds = 9;
    private const int DwmwaCloaked = 14;

    private const int GaRoot = 2;

    private const int GwlExStyle = -20;
    private const long WsExTransparent = 0x00000020;
    private const long WsExLayered = 0x00080000;
    private const long WsExToolWindow = 0x00000080;
    private const long WsExNoActivate = 0x08000000;

    // Window classes that enumerate exactly like an ordinary top-level app but are never
    // something a user points at. "CEF-OSC-WIDGET" is NVIDIA's GeForce overlay: it is a
    // real visible top-level window, so nothing below filters it and it has to be named.
    private static readonly string[] IgnoreClassNames = { "CEF-OSC-WIDGET" };

    /// <summary>
    /// Returns the top-level (root) window handle under <paramref name="screenPoint"/>
    /// using the real z-order (WindowFromPoint), or <see cref="IntPtr.Zero"/> if none.
    /// Unlike a bounds scan, this correctly resolves a small foreground window sitting
    /// on top of a larger background one.
    /// </summary>
    public static IntPtr TopLevelWindowFromPoint(Point screenPoint)
    {
        IntPtr hwnd = WindowFromPoint(new PointStruct { X = screenPoint.X, Y = screenPoint.Y });
        if (hwnd == IntPtr.Zero)
            return IntPtr.Zero;

        IntPtr root = GetAncestor(hwnd, GaRoot);
        return root != IntPtr.Zero ? root : hwnd;
    }

    public static unsafe List<WindowInfo> GetTopLevelWindows(HashSet<IntPtr>? exclude = null)
    {
        var windows = new List<WindowInfo>();

        EnumWindows((hwnd, _) =>
        {
            if (!IsWindowVisible(hwnd)) return true;
            if (exclude is not null && exclude.Contains(hwnd)) return true;

            // Skip UWP/ghost windows that are "cloaked" (invisible but enumerable).
            if (DwmGetWindowAttributeInt(hwnd, DwmwaCloaked, out int cloaked, sizeof(int)) == 0 && cloaked != 0)
                return true;

            // Skip click-through overlays (layered + transparent, e.g. dictation HUDs, game
            // overlays): they can never receive input, so they are never a meaningful capture
            // target — and being TOPMOST they would otherwise shadow the real window
            // underneath in the selectors' bounds fallback (ResolveWindow).
            long exStyle = GetWindowLongPtr(hwnd, GwlExStyle).ToInt64();
            if ((exStyle & WsExTransparent) != 0 && (exStyle & WsExLayered) != 0)
                return true;

            const int capacity = 256;
            char* buffer = stackalloc char[capacity];
            int length = GetWindowText(hwnd, buffer, capacity);
            // A borderless card can have a shape but no caption. Keep those
            // targets without promoting every untitled desktop helper.
            if (FrameBoundsOf(hwnd, out bool shaped) is not Rectangle bounds ||
                (length == 0 && !shaped) || bounds.Width < 30 || bounds.Height < 30)
                return true;
            string title;
            int full = length == capacity - 1 ? GetWindowTextLength(hwnd) : length;
            if (full > length)
            {
                var longTitle = new char[full + 1];
                fixed (char* text = longTitle)
                    title = new string(text, 0, GetWindowText(hwnd, text, longTitle.Length));
            }
            else title = new string(buffer, 0, length);
            if (title == "Program Manager") return true;

            windows.Add(new WindowInfo(hwnd, title, bounds));
            return true;
        }, IntPtr.Zero);

        return windows;
    }

    /// <summary>
    /// Every snappable rectangle on screen, deepest-first: child controls before their
    /// parent, each window's client area (frame excluded) before the window itself, in
    /// z-order front to back. Hover detection is then a plain first-contains-point scan,
    /// which lands on the innermost element under the cursor.
    ///
    /// The shape of this list — deepest-first, cloaked and non-interactive windows filtered
    /// out, a window's client area listed before its frame — matches what ShareX's region
    /// selector produces, because that is what the Win32 window model makes correct. ShareX
    /// (GPL-3) was studied for behaviour only; no ShareX code is included here. See
    /// THIRD_PARTY_NOTICES.md.
    ///
    /// HWND-level only: apps that draw their whole UI into one window (Chromium, Electron,
    /// WPF) expose just the window and its client area here; the MSAA/UIA and pixel tiers
    /// refine those.
    /// </summary>
    public static List<SnapRect> GetSnapRectangles(HashSet<IntPtr>? exclude = null, int timeoutMs = 400)
    {
        var scan = new SnapScan(exclude, timeoutMs);

        try
        {
            EnumWindows((hwnd, _) => scan.CollectTopLevel(hwnd), IntPtr.Zero);
        }
        catch (Exception)
        {
            // A provider crashing mid-enumeration must never take the selector with it.
        }

        return DropCoveredControls(scan.Rects);
    }

    /// <summary>
    /// A control rect is dropped when something already accepted covers it completely. The
    /// list is built deepest-first, so "already accepted" means "deeper", and a control that
    /// exactly fills its parent would otherwise sit behind it and be unreachable to the
    /// first-contains-point hover scan. Window rects are never dropped — the ladder always
    /// needs a rung for the window itself.
    /// </summary>
    private static List<SnapRect> DropCoveredControls(List<SnapRect> rects)
    {
        var kept = new List<SnapRect>(rects.Count);
        // Index short controls by the horizontal strip containing their top.
        // A containing control either starts in the same strip or spans a strip
        // boundary. Always check those spanning controls, including windows.
        const int spanning = 64;
        Span<int> heads = stackalloc int[spanning + 1];
        heads.Fill(-1);
        Span<int> next = rects.Count <= 512 ? stackalloc int[rects.Count] : new int[rects.Count];
        foreach (var rect in rects)
        {
            var bounds = rect.Bounds;
            int strip = (bounds.Top >> 7) & (spanning - 1);
            var accepted = CollectionsMarshal.AsSpan(kept);
            if (!rect.IsWindow && (Covered(accepted, next, heads[strip], bounds) ||
                Covered(accepted, next, heads[spanning], bounds))) continue;

            int bucket = (bounds.Top >> 7) == ((bounds.Bottom - 1) >> 7) ? strip : spanning;
            next[kept.Count] = heads[bucket];
            heads[bucket] = kept.Count;
            kept.Add(rect);
        }
        return kept;

        static bool Covered(ReadOnlySpan<SnapRect> kept, ReadOnlySpan<int> next, int start, Rectangle bounds)
        {
            for (int i = start; i >= 0; i = next[i])
                if (kept[i].Bounds.Contains(bounds)) return true;
            return false;
        }
    }

    /// <summary>
    /// One pass of the snap-rect walk. Top-level windows and child controls are collected by
    /// two separate entry points because they answer to different rules: a window is filtered
    /// on its class and extended styles and measured by its DWM frame, a control is neither
    /// filtered nor measured that way and is always clipped to its parent. The whole walk
    /// shares one elapsed-time budget and one descended-into set.
    /// </summary>
    private sealed class SnapScan
    {
        public readonly List<SnapRect> Rects = new();

        private readonly HashSet<IntPtr> _descended = new();
        private readonly HashSet<IntPtr>? _exclude;
        private readonly System.Diagnostics.Stopwatch _clock = System.Diagnostics.Stopwatch.StartNew();
        private readonly int _budgetMs;
        private readonly EnumWindowsProc _childCallback;
        private Rectangle _parentBounds;

        public SnapScan(HashSet<IntPtr>? exclude, int budgetMs)
        {
            _exclude = exclude;
            _budgetMs = budgetMs;
            _childCallback = (child, _) => CollectChild(child, _parentBounds);
        }

        /// <summary>Top-level window. False stops the enumeration; true means "carry on".</summary>
        public bool CollectTopLevel(IntPtr hwnd)
        {
            if (_clock.ElapsedMilliseconds > _budgetMs)
                return false;
            if (Skip(hwnd) || !IsCapturableWindow(hwnd))
                return true;
            if (FrameBoundsOf(hwnd) is not Rectangle frame || frame.Width <= 0 || frame.Height <= 0)
                return true;

            Descend(hwnd, frame);

            // The client area is a rung of its own wherever the frame adds chrome around it.
            if (ClientRectOf(hwnd) is Rectangle client)
            {
                client.Intersect(frame);
                if (client != frame && client.Width > 0 && client.Height > 0)
                    Rects.Add(new SnapRect(hwnd, client, IsWindow: false));
            }

            Rects.Add(new SnapRect(hwnd, frame, IsWindow: true));
            return true;
        }

        /// <summary>Child control, clipped to the parent rect it was found under.</summary>
        private bool CollectChild(IntPtr hwnd, Rectangle parent)
        {
            if (_clock.ElapsedMilliseconds > _budgetMs)
                return false;
            if (Skip(hwnd))
                return true;
            if (!GetWindowRect(hwnd, out Rect r))
                return true;

            var bounds = Rectangle.Intersect(
                Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom), parent);
            if (bounds.Width <= 0 || bounds.Height <= 0)
                return true;

            Descend(hwnd, bounds);
            Rects.Add(new SnapRect(hwnd, bounds, IsWindow: false));
            return true;
        }

        /// <summary>
        /// Emits everything below <paramref name="hwnd"/> before <paramref name="hwnd"/> itself,
        /// which is what leaves the finished list reading deepest-first. Each handle is descended
        /// into at most once, so a window reachable by two routes can't loop the walk.
        /// </summary>
        private void Descend(IntPtr hwnd, Rectangle bounds)
        {
            if (!_descended.Add(hwnd))
                return;
            // Enumeration is synchronous. Restore the parent after nested
            // callbacks so one delegate can serve the entire walk.
            var previous = _parentBounds;
            _parentBounds = bounds;
            try { EnumChildWindows(hwnd, _childCallback, IntPtr.Zero); }
            catch (Exception) { }
            finally { _parentBounds = previous; }
        }

        private bool Skip(IntPtr hwnd) =>
            (_exclude is not null && _exclude.Contains(hwnd)) || !IsWindowVisible(hwnd);
    }

    /// <summary>
    /// Whether a visible top-level window can be what the user is pointing at. Cloaked windows
    /// (UWP ghosts) are enumerable but not on screen. Two extended-style pairs also disqualify
    /// one outright: WS_EX_TOOLWINDOW with WS_EX_NOACTIVATE can never take focus, and
    /// WS_EX_TRANSPARENT with WS_EX_LAYERED can never take a click. Either way the pixels the
    /// cursor is over belong to the window underneath.
    /// </summary>
    private static bool IsCapturableWindow(IntPtr hwnd)
    {
        if (DwmGetWindowAttributeInt(hwnd, DwmwaCloaked, out int cloaked, sizeof(int)) == 0 && cloaked != 0)
            return false;
        if (IgnoredClass(hwnd))
            return false;

        long exStyle = GetWindowLongPtr(hwnd, GwlExStyle).ToInt64();
        if ((exStyle & WsExToolWindow) != 0 && (exStyle & WsExNoActivate) != 0)
            return false;
        if ((exStyle & WsExTransparent) != 0 && (exStyle & WsExLayered) != 0)
            return false;

        return true;
    }

    /// <summary>
    /// The window's visible frame: the DWM extended frame bounds, which exclude the invisible
    /// resize border, falling back to GetWindowRect where DWM has no answer. Null if neither
    /// call succeeds.
    /// </summary>
    internal static Rectangle? FrameBoundsOf(IntPtr hwnd) => FrameBoundsOf(hwnd, out _);

    private static unsafe Rectangle? FrameBoundsOf(IntPtr hwnd, out bool shaped)
    {
        // Clip once, after applying the window shape and before SnapScan descends.
        // Client and child rectangles then inherit the same physical screen limit.
        if (VisibleFrameOf(hwnd, out shaped) is not Rectangle frame) return null;
        const int nearest = 2; // MONITOR_DEFAULTTONEAREST
        var info = new MonitorInfo { Size = sizeof(MonitorInfo) };
        if (!GetMonitorInfoW(MonitorFromWindow(hwnd, nearest), ref info)) return frame;
        Rectangle monitor = info.Monitor.Bounds;
        if (monitor.Contains(frame)) return frame;

        char* buffer = stackalloc char[256];
        int length = GetClassName(hwnd, buffer, 256);
        return ClampFrameToMonitor(frame, monitor, IsZoomed(hwnd), new ReadOnlySpan<char>(buffer, length));
    }

    internal static Rectangle ClampFrameToMonitor(Rectangle frame, Rectangle monitor,
        bool maximized, ReadOnlySpan<char> className)
    {
        Rectangle inside = Rectangle.Intersect(frame, monitor);
        if (maximized || className.Equals("Shell_TrayWnd", StringComparison.OrdinalIgnoreCase) ||
            className.Equals("Shell_SecondaryTrayWnd", StringComparison.OrdinalIgnoreCase))
            return inside;

        // Borderless apps can cover a display without setting IsZoomed. Require
        // both a thin overhang and 95% coverage to preserve real spanning windows.
        const int margin = 16;
        return inside.Width > 0 && inside.Height > 0 &&
            inside.Left - frame.Left <= margin && inside.Top - frame.Top <= margin &&
            frame.Right - inside.Right <= margin && frame.Bottom - inside.Bottom <= margin &&
            (long)inside.Width * inside.Height * 20 >= (long)frame.Width * frame.Height * 19
            ? inside : frame;
    }

    private static Rectangle? VisibleFrameOf(IntPtr hwnd, out bool shaped)
    {
        shaped = false;
        if (System.Windows.Forms.Control.FromHandle(hwnd) is LayeredCardForm { HasCaptureSurface: false })
            return null;
        Rectangle? frame = DwmGetWindowAttributeRect(hwnd, DwmwaExtendedFrameBounds,
            out Rect dwm, Marshal.SizeOf<Rect>()) == 0 && dwm.Right > dwm.Left && dwm.Bottom > dwm.Top
            ? dwm.Bounds : null;
        if (!GetWindowRect(hwnd, out Rect raw)) return frame;

        // All three RECTs have exclusive right/bottom edges. HRGN coordinates
        // start at the raw window origin, including any invisible resize border.
        int kind = GetWindowRgnBox(hwnd, out Rect box);
        if (kind == 1) return null; // NULLREGION: no visible pixels
        shaped = kind is 2 or 3;
        return VisibleBounds(raw.Bounds, frame, shaped ? box.Bounds : null);
    }

    internal static Rectangle VisibleBounds(Rectangle raw, Rectangle? frame, Rectangle? localRegion)
    {
        var bounds = frame is Rectangle visible ? Rectangle.Intersect(raw, visible) : raw;
        if (localRegion is Rectangle box)
        {
            box.Offset(raw.Location);
            bounds.Intersect(box);
        }
        return bounds;
    }

    internal static Region? WindowRegionInCapture(IntPtr hwnd, Rectangle capture)
    {
        if (!GetWindowRect(hwnd, out Rect raw)) return null;
        IntPtr region = CreateRectRgn(0, 0, 0, 0);
        if (region == IntPtr.Zero) return null;
        try
        {
            if (GetWindowRgn(hwnd, region) is not (2 or 3)) return null;
            using var shape = Region.FromHrgn(region);
            shape.Translate(raw.Left - capture.Left, raw.Top - capture.Top);
            return shape.Clone();
        }
        finally { DeleteObject(region); }
    }

    internal static int CornerRadius(IntPtr hwnd)
    {
        const int cornerPreference = 33, round = 2, roundSmall = 3;
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000) ||
            IsZoomed(hwnd) || IsWindowArranged(hwnd))
            return 0;

        // A custom frame may explicitly opt into DWM rounding without WS_CAPTION.
        if (DwmGetWindowAttributeInt(hwnd, cornerPreference, out int preference, sizeof(int)) == 0 &&
            preference is round or roundSmall)
        {
            int dip = preference == roundSmall ? WindowShadowTrim.RoundSmallRadiusDip : WindowShadowTrim.RoundRadiusDip;
            int dpi = GetDpiForWindow(hwnd);
            return (int)Math.Round(dip * (dpi > 0 ? dpi : 96) / 96d);
        }
        return WindowShadowTrim.RadiusFor(hwnd);
    }

    [DllImport("user32.dll")]
    private static extern bool IsWindowArranged(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern bool IsZoomed(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern int GetDpiForWindow(IntPtr hwnd);

    private static Rectangle? ClientRectOf(IntPtr hwnd)
    {
        if (!GetClientRect(hwnd, out Rect c))
            return null;
        var origin = new PointStruct { X = c.Left, Y = c.Top };
        if (!ClientToScreen(hwnd, ref origin))
            return null;
        return new Rectangle(origin.X, origin.Y, c.Right - c.Left, c.Bottom - c.Top);
    }

    private static unsafe bool IgnoredClass(IntPtr hwnd)
    {
        char* buffer = stackalloc char[256];
        int length = GetClassName(hwnd, buffer, 256);
        var name = new ReadOnlySpan<char>(buffer, length);
        foreach (string ignored in IgnoreClassNames)
            if (name.Equals(ignored, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect
    {
        public int Left, Top, Right, Bottom;
        public readonly Rectangle Bounds => Rectangle.FromLTRB(Left, Top, Right, Bottom);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo
    {
        public int Size;
        public Rect Monitor, Work;
        public int Flags;
    }

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromWindow(IntPtr hwnd, int flags);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool GetMonitorInfoW(IntPtr monitor, ref MonitorInfo info);

    [StructLayout(LayoutKind.Sequential)]
    private struct PointStruct
    {
        public int X;
        public int Y;
    }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    /// <summary>
    /// The friendly app name behind a window ("Notepad", "Chrome"), for the pill the window
    /// selector floats over its target. Resolved for the ONE hovered window on demand, never
    /// for the whole enumeration — opening every process in the list would cost more than the
    /// enumeration itself. Falls back to the window title, then to nothing.
    ///
    /// NEVER call this on the UI thread. Like the rest of this class it opens the target
    /// process and reads its PE version resource off disk, and for a protected or elevated
    /// process it throws before it fails. Callers on a hover path resolve it in the
    /// background and cache the answer per window handle.
    /// </summary>
    public static string AppNameFor(IntPtr hwnd, string fallbackTitle)
    {
        try
        {
            GetWindowThreadProcessId(hwnd, out uint pid);
            if (pid != 0)
            {
                using var process = System.Diagnostics.Process.GetProcessById((int)pid);
                string? description = process.MainModule?.FileVersionInfo.FileDescription;
                if (!string.IsNullOrWhiteSpace(description))
                    return description.Trim();
                if (!string.IsNullOrWhiteSpace(process.ProcessName))
                    return process.ProcessName;
            }
        }
        catch
        {
            // Access denied (elevated or protected process), or it exited between the hover
            // and this call. The title is a fine answer and this runs on the paint path.
        }
        return fallbackTitle ?? string.Empty;
    }

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern unsafe int GetWindowText(IntPtr hWnd, char* lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out Rect lpRect);

    [DllImport("user32.dll")]
    private static extern int GetWindowRgnBox(IntPtr hwnd, out Rect box);

    [DllImport("user32.dll")]
    private static extern int GetWindowRgn(IntPtr hwnd, IntPtr region);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateRectRgn(int left, int top, int right, int bottom);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr region);

    [DllImport("user32.dll")]
    private static extern bool EnumChildWindows(IntPtr hWndParent, EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool GetClientRect(IntPtr hWnd, out Rect lpRect);

    [DllImport("user32.dll")]
    private static extern bool ClientToScreen(IntPtr hWnd, ref PointStruct point);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern unsafe int GetClassName(IntPtr hWnd, char* lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(PointStruct point);

    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hwnd, int flags);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);

    [DllImport("dwmapi.dll", EntryPoint = "DwmGetWindowAttribute")]
    private static extern int DwmGetWindowAttributeInt(IntPtr hwnd, int attribute, out int value, int size);

    [DllImport("dwmapi.dll", EntryPoint = "DwmGetWindowAttribute")]
    private static extern int DwmGetWindowAttributeRect(IntPtr hwnd, int attribute, out Rect value, int size);
}
