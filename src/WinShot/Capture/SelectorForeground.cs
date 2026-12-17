using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

/// <summary>Restores keyboard focus when a global hotkey opens a selector over another app.</summary>
internal static class SelectorForeground
{
    private const uint SwpNoSize = 0x0001;
    private const uint SwpNoMove = 0x0002;
    private const uint SwpNoActivate = 0x0010;
    private static readonly IntPtr HwndTopmost = new(-1);

    public static void KeepAboveOnCreate(WF.Form form)
    {
        // WinForms reapplies Form.TopMost when it creates the handle, and that call can
        // activate the window even when ShowWithoutActivation is true.
        form.HandleCreated += (_, _) => RaiseWithoutActivation(form.Handle);
    }

    /// <summary>
    /// True when the window under the cursor is not one of the selector's own surfaces -
    /// i.e. something is sitting ABOVE the overlay and will swallow clicks inside its rect.
    /// </summary>
    internal static bool IsCovered(IntPtr windowUnderCursor, IReadOnlyList<IntPtr> surfaces)
    {
        if (windowUnderCursor == IntPtr.Zero)
            return false;
        for (int i = 0; i < surfaces.Count; i++)
        {
            if (surfaces[i] == windowUnderCursor)
                return false;
        }
        return true;
    }

    /// <summary>
    /// Re-raises the selector surfaces to the top of the topmost band when something has
    /// covered them. Raising a window only wins the band at that moment: a window that
    /// raises itself afterwards (a crash dialog, an always-on-top utility) lands above the
    /// overlay and eats every click inside its rect. The hover highlight keeps tracking
    /// regardless because it runs off the cursor-follow timer, so the selector looks alive
    /// while clicking the highlighted window does nothing and only a drag started outside
    /// it works. Cheap: one WindowFromPoint per tick, SetWindowPos only when actually
    /// covered. Surfaces are re-raised in order, so pass the toolbar last.
    /// </summary>
    public static void KeepOnTop(IReadOnlyList<IntPtr> surfaces, SD.Point cursor,
        SelectorCrosshairOverlay? guides = null)
    {
        IntPtr under = WindowEnumerator.TopLevelWindowFromPoint(cursor);
        if (!IsCovered(under, surfaces))
        {
            // A pane can itself be on top after activation. WindowFromPoint looks
            // through the click-through strips, so check their actual stacking order.
            if (guides is { Visible: true } && GuidesBuried(surfaces, guides))
                guides.RaiseAbove();
            return;
        }

        for (int i = 0; i < surfaces.Count; i++)
        {
            var window = surfaces[i];
            if (window != IntPtr.Zero && window != guides?.Vertical && window != guides?.Horizontal)
                RaiseWithoutActivation(window);
        }
        // Move both strips from their owning thread, after the opaque panes.
        guides?.RaiseAbove();
    }

    private static bool GuidesBuried(IReadOnlyList<IntPtr> surfaces, SelectorCrosshairOverlay guides)
    {
        bool vertical = false, horizontal = false;
        nint window = GetTopWindow(0);
        // Bound the walk in case another process is changing the order concurrently.
        for (int i = 0; window != 0 && i < 128; i++, window = GetWindow(window, 2)) // GW_HWNDNEXT
        {
            if (window == guides.Vertical) vertical = true;
            else if (window == guides.Horizontal) horizontal = true;
            else if (!IsCovered(window, surfaces)) return true;
            if (vertical && horizontal) return false;
        }
        return false;
    }

    [DllImport("user32.dll")] private static extern nint GetTopWindow(nint parent);
    [DllImport("user32.dll")] private static extern nint GetWindow(nint window, uint direction);

    private static void RaiseWithoutActivation(IntPtr handle) =>
        SetWindowPos(handle, HwndTopmost, 0, 0, 0, 0, SwpNoMove | SwpNoSize | SwpNoActivate);

    public static void Restore(WF.Form form)
    {
        IntPtr hwnd = form.Handle;
        if (hwnd == IntPtr.Zero)
            return;

        IntPtr foreground = GetForegroundWindow();
        uint currentThread = GetCurrentThreadId();
        uint foregroundThread = foreground != IntPtr.Zero
            ? GetWindowThreadProcessId(foreground, out _)
            : 0u;
        bool attached = ShouldAttachInput(currentThread, foregroundThread) &&
            AttachThreadInput(currentThread, foregroundThread, true);
        try
        {
            SetForegroundWindow(hwnd);
            SetActiveWindow(hwnd);
        }
        finally
        {
            if (attached)
                AttachThreadInput(currentThread, foregroundThread, false);
        }
    }

    internal static bool ShouldAttachInput(uint currentThread, uint foregroundThread) =>
        foregroundThread != 0 && foregroundThread != currentThread;

    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern IntPtr SetActiveWindow(IntPtr hWnd);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int x, int y, int cx, int cy, uint flags);
}
