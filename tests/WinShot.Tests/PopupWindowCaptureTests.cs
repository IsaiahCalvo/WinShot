using System.Drawing;
using System.Runtime.InteropServices;
using WinShot.Core;
using Xunit;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("SnapProbeWindows")]
public class PopupWindowCaptureTests
{
    [Fact]
    public void OwnedDialogIsAheadOfItsOwnerInBothListsAndAtThePointer()
    {
        using var dpi = new PhysicalPixels();
        using var owner = ShowOwner();
        using var dialog = new WF.Form
        {
            Text = "WinShot test dialog",
            FormBorderStyle = WF.FormBorderStyle.FixedDialog,
            StartPosition = WF.FormStartPosition.Manual,
            ShowInTaskbar = false,
            Bounds = new Rectangle(60, 60, 230, 150)
        };
        using var button = new WF.Button { Bounds = new Rectangle(20, 20, 110, 35), Text = "OK" };
        dialog.Controls.Add(button);
        dialog.Show(owner);
        owner.Enabled = false; // Match the disabled owner of a modal dialog.
        WF.Application.DoEvents();

        AssertAheadOfOwner(dialog.Handle, owner.Handle);
        Assert.Equal(dialog.Handle, WindowEnumerator.TopLevelWindowFromPoint(
            button.PointToScreen(new Point(10, 10))));
    }

    [Fact]
    public void UntitledBorderlessNoActivateFlyoutIsAheadOfItsOwnerInBothLists()
    {
        using var dpi = new PhysicalPixels();
        using var owner = ShowOwner();
        using var popup = new PopupForm(0x08000080) // WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE
        {
            Bounds = new Rectangle(65, 65, 220, 140)
        };
        popup.Show(owner);
        WF.Application.DoEvents();

        Assert.Empty(popup.Text);
        Assert.Equal(0, GetWindowRgnBox(popup.Handle, out _));
        AssertAheadOfOwner(popup.Handle, owner.Handle);
    }

    [Fact]
    public void SmallFlyoutIsSelectableUntilItBecomesFullyTransparent()
    {
        using var dpi = new PhysicalPixels();
        using var owner = ShowOwner();
        using var tip = new PopupForm(0x08000080) { Bounds = new Rectangle(100, 100, 20, 16) };
        tip.Show(owner);
        WF.Application.DoEvents();
        AssertAheadOfOwner(tip.Handle, owner.Handle);
        tip.Opacity = 0;
        WF.Application.DoEvents();
        Assert.DoesNotContain(WindowEnumerator.GetTopLevelWindows(), w => w.Handle == tip.Handle);
        Assert.DoesNotContain(WindowEnumerator.GetSnapRectangles(), r => r.Handle == tip.Handle);
    }

    [Fact]
    public void VisibleCloakedHelperIsExcludedFromBothLists()
    {
        using var dpi = new PhysicalPixels();
        using var owner = ShowOwner();
        using var helper = new PopupForm(0) { Text = "Cloaked helper" };
        helper.Show(owner);
        WF.Application.DoEvents();
        Assert.Contains(WindowEnumerator.GetTopLevelWindows(), w => w.Handle == helper.Handle);

        Assert.Equal(0, DwmSetWindowAttribute(helper.Handle, 13, 1, sizeof(int))); // DWMWA_CLOAK
        Assert.Equal(0, DwmGetWindowAttribute(helper.Handle, 14, out int cloaked, sizeof(int)));
        Assert.NotEqual(0, cloaked);
        Assert.True(helper.Visible);
        Assert.DoesNotContain(WindowEnumerator.GetTopLevelWindows(), w => w.Handle == helper.Handle);
        Assert.DoesNotContain(WindowEnumerator.GetSnapRectangles(), r => r.Handle == helper.Handle);
    }

    [Fact]
    public void DesktopShellAndInvisibleOrClickThroughHelpersAreExcludedFromBothLists()
    {
        using var dpi = new PhysicalPixels();
        using var owner = ShowOwner();
        using var overlay = new PopupForm(0x00080020) { Text = "Click-through overlay", Opacity = 0.8 };
        using var hidden = new PopupForm(0) { Text = "Hidden helper" };
        using var empty = new PopupForm(0) { Text = "Helper with empty region" };
        using var shell = new PopupForm(0) { Text = "Program Manager" };
        overlay.Show(owner);
        _ = hidden.Handle;
        empty.Show(owner);
        empty.Region = new Region(Rectangle.Empty);
        shell.Show(owner);
        WF.Application.DoEvents();

        var windows = WindowEnumerator.GetTopLevelWindows();
        var snaps = WindowEnumerator.GetSnapRectangles();
        Assert.Contains(windows, w => w.Handle == owner.Handle);
        Assert.Contains(snaps, r => r.IsWindow && r.Handle == owner.Handle);
        foreach (var helper in new WF.Form[] { overlay, hidden, empty, shell })
        {
            Assert.DoesNotContain(windows, w => w.Handle == helper.Handle);
            Assert.DoesNotContain(snaps, r => r.Handle == helper.Handle);
        }
    }

    private static void AssertAheadOfOwner(IntPtr popup, IntPtr owner)
    {
        var windows = WindowEnumerator.GetTopLevelWindows();
        var snaps = WindowEnumerator.GetSnapRectangles();
        int popupWindow = windows.FindIndex(w => w.Handle == popup);
        int ownerWindow = windows.FindIndex(w => w.Handle == owner);
        int popupSnap = snaps.FindIndex(r => r.IsWindow && r.Handle == popup);
        int ownerSnap = snaps.FindIndex(r => r.IsWindow && r.Handle == owner);
        Assert.True(popupWindow >= 0 && popupWindow < ownerWindow,
            $"Window capture must list the popup ({popupWindow}) ahead of its owner ({ownerWindow}).");
        Assert.True(popupSnap >= 0 && popupSnap < ownerSnap,
            $"Region capture must list the popup ({popupSnap}) ahead of its owner ({ownerSnap}).");
        var bounds = windows[popupWindow].Bounds;
        var point = new Point(bounds.Left + bounds.Width / 2, bounds.Top + bounds.Height / 2);
        Assert.Equal(popup, windows.First(w => w.Bounds.Contains(point)).Handle);
        Assert.Equal(popup, snaps.First(r => r.IsWindow && r.Bounds.Contains(point)).Handle);
    }

    private static WF.Form ShowOwner()
    {
        var owner = new WF.Form
        {
            Text = "WinShot test owner",
            StartPosition = WF.FormStartPosition.Manual,
            ShowInTaskbar = false,
            Bounds = new Rectangle(0, 0, 500, 400),
            TopMost = true
        };
        owner.Show();
        return owner;
    }

    private sealed class PopupForm : WF.Form
    {
        private readonly int _extendedStyle;

        public PopupForm(int extendedStyle)
        {
            _extendedStyle = extendedStyle;
            FormBorderStyle = WF.FormBorderStyle.None;
            StartPosition = WF.FormStartPosition.Manual;
            ShowInTaskbar = false;
            Bounds = new Rectangle(70, 70, 180, 100);
        }

        protected override bool ShowWithoutActivation => (_extendedStyle & 0x08000000) != 0;

        protected override WF.CreateParams CreateParams
        {
            get
            {
                var parameters = base.CreateParams;
                parameters.ExStyle |= _extendedStyle;
                return parameters;
            }
        }
    }

    private sealed class PhysicalPixels : IDisposable
    {
        private readonly IntPtr _previous = SetThreadDpiAwarenessContext(new IntPtr(-4));
        public void Dispose() => SetThreadDpiAwarenessContext(_previous);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")]
    private static extern int GetWindowRgnBox(IntPtr hwnd, out NativeRect bounds);

    [DllImport("user32.dll")]
    private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, in int value, int size);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr hwnd, int attribute, out int value, int size);
}
