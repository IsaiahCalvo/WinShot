using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Scrolling;

/// <summary>
/// Marks a window so it stays visible on screen but is skipped by screen capture
/// (WGC / Desktop Duplication). Essential for the scrolling chrome: the dim overlay and
/// controls must NOT end up in the frames the capture loop stitches.
/// </summary>
internal static class CaptureExclusion
{
    private const uint WDA_EXCLUDEFROMCAPTURE = 0x11;
    private const uint LWA_ALPHA = 0x2;
    internal const int WS_EX_LAYERED = 0x00080000;
    internal const int WS_EX_NOACTIVATE = 0x08000000;

    public static void Apply(IntPtr hwnd)
    {
        try { SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE); }
        catch { /* pre-2004 Windows: no exclusion available; non-fatal */ }
    }

    /// <summary>
    /// Display affinity covers WGC/Desktop Duplication but is not guaranteed for plain
    /// BitBlt — which is exactly what the scrolling frame grab uses. The grab omits
    /// CAPTUREBLT, so LAYERED windows are skipped by construction: marking the chrome
    /// layered (at full opacity) makes its exclusion from the stitch deterministic.
    /// Call from OnHandleCreated on a form whose CreateParams include WS_EX_LAYERED.
    /// </summary>
    public static void ApplyLayeredOpaque(IntPtr hwnd)
    {
        Apply(hwnd);
        SetLayeredAlpha(hwnd, 255);
    }

    /// <summary>
    /// Sets a layered window's constant alpha directly (255 = opaque). The selectors use
    /// this instead of Form.Opacity for the live→frozen swap: Form.Opacity's layered-style
    /// bookkeeping recreates the window handle, which costs 150-500 ms on a full-screen
    /// TopMost surface and would hitch the open selector.
    /// </summary>
    public static void SetLayeredAlpha(IntPtr hwnd, byte alpha)
    {
        try { SetLayeredWindowAttributes(hwnd, 0, alpha, LWA_ALPHA); }
        catch { /* worst case the window keeps its current alpha */ }
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    [DllImport("user32.dll")]
    private static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);
}

/// <summary>
/// The scrolling chrome's show/hide ramp. All three surfaces are layered windows, so their
/// alpha is set directly rather than through Form.Opacity -- which recreates the handle, and
/// on a full-monitor TopMost surface costs more than the ramp is worth. The exit runs the
/// mirror ease so leaving reads as arriving played backwards.
/// </summary>
internal static class ScrollChromeFade
{
    /// <summary>From the vocabulary: the dim, the controls bar and the preview panel are
    /// three windows arriving on screen, which is what <see cref="Motion.EnterDurationMs"/>
    /// names -- QuickMs is for hover fills and other same-place tint changes.</summary>
    public const int DurationMs = Motion.EnterDurationMs;

    public static IDisposable? In(Action<byte> apply)
    {
        apply(0);
        return Motion.Run(DurationMs, Motion.EaseOutCubic, p => apply(Alpha(p)));
    }

    /// <summary>
    /// Fades out and completes when it is gone. The cancel handle comes back too: the caller
    /// closes its form on a timeout race, and a discarded handle left an uncancellable tween
    /// holding Motion.Acquire() with its form already destroyed.
    ///
    /// The task completes only when the fade RUNS OUT. Disposing the handle cancels the tween,
    /// which by Motion's contract skips the completion -- so the task never completes, and the
    /// deliberate behaviour a test in BreakerProbes pins ("a cancelled tween must not report
    /// that it finished"). Never simply await this: race it against a timeout the way
    /// ScrollingStatusWindow does, or the cancel path waits for the rest of the session.
    ///
    /// <paramref name="from"/> is the alpha the surface is actually at, and has no default on
    /// purpose: every exit here can start inside the entrance (Escape during the 280 ms ramp),
    /// and a fade that assumed 255 wrote full opacity on its first frame -- the whole-monitor
    /// dim brightened to solid before it left. Every other ramp on these surfaces reads its
    /// live value; this one has to be told.
    /// </summary>
    public static Task Out(Action<byte> apply, byte from, out IDisposable? handle)
    {
        double start = from / 255d;
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        handle = Motion.Run(DurationMs, Motion.EaseInCubic, p => apply(Alpha(start * (1d - p))),
            () => done.TrySetResult());
        return done.Task;
    }

    private static byte Alpha(double amount) => (byte)Math.Clamp(Math.Round(amount * 255d), 0d, 255d);
}

/// <summary>
/// Full-monitor dim with the capture region punched out as a bright, accent-framed hole,
/// so during a scrolling capture the user sees exactly what's being captured while still
/// scrolling the live content underneath. Click-through (WS_EX_TRANSPARENT) so all input
/// passes to the content, and excluded from capture so it never taints the stitched frames.
/// </summary>
public sealed class ScrollDimOverlay : WF.Form
{
    private const int WS_EX_LAYERED = 0x00080000;
    private const int WS_EX_TRANSPARENT = 0x00000020;
    private const int WS_EX_NOACTIVATE = 0x08000000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int ULW_ALPHA = 0x02;
    private const byte AC_SRC_OVER = 0x00;
    private const byte AC_SRC_ALPHA = 0x01;

    private readonly SD.Rectangle _monitor;
    private readonly SD.Rectangle _holeLocal;
    private SD.Bitmap? _surface;
    private IDisposable? _fade;
    private byte _alpha;

    public ScrollDimOverlay(SD.Rectangle regionScreen)
    {
        _monitor = WF.Screen.FromRectangle(regionScreen).Bounds;
        var hole = SD.Rectangle.Intersect(regionScreen, _monitor);
        _holeLocal = new SD.Rectangle(hole.X - _monitor.X, hole.Y - _monitor.Y, hole.Width, hole.Height);

        FormBorderStyle = WF.FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = WF.FormStartPosition.Manual;
        Bounds = _monitor;
        TopMost = true;
    }

    protected override bool ShowWithoutActivation => true;

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW;
            return cp;
        }
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        CaptureExclusion.Apply(Handle);
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        try
        {
            RenderLayered();
            _fade = ScrollChromeFade.In(SetAlpha);
        }
        catch (Exception ex) { Log.Error("Scroll dim overlay render failed (non-fatal)", ex); }
    }

    /// <summary>Fades the dim out and completes once it is gone; the caller then closes.</summary>
    public Task FadeOutAsync()
    {
        if (IsDisposed || _surface is null) return Task.CompletedTask;
        _fade?.Dispose();
        return ScrollChromeFade.Out(SetAlpha, _alpha, out _fade);
    }

    private void SetAlpha(byte alpha)
    {
        _alpha = alpha; // what the exit fades down from when it starts inside the entrance
        if (IsDisposed || _surface is null || !IsHandleCreated) return;
        PushLayered(_surface, alpha);
    }

    protected override void OnFormClosed(WF.FormClosedEventArgs e)
    {
        _fade?.Dispose();
        _fade = null;
        _surface?.Dispose();
        _surface = null;
        base.OnFormClosed(e);
    }

    /// <summary>
    /// A form disposed without being closed never raises FormClosed, and an in-flight fade
    /// holds Motion's process-wide high-resolution clock for the rest of the process. Both
    /// teardown paths have to release it.
    /// </summary>
    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _fade?.Dispose();
            _fade = null;
        }
        base.Dispose(disposing);
    }

    private void RenderLayered()
    {
        int w = Math.Max(1, _monitor.Width), h = Math.Max(1, _monitor.Height);
        var bmp = new SD.Bitmap(w, h, SD.Imaging.PixelFormat.Format32bppPArgb);
        using (var g = SD.Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.None;
            using (var dim = new SD.SolidBrush(SD.Color.FromArgb(110, 0, 0, 0)))
                g.FillRectangle(dim, 0, 0, w, h);

            if (_holeLocal.Width > 0 && _holeLocal.Height > 0)
            {
                g.CompositingMode = CompositingMode.SourceCopy;
                using (var clear = new SD.SolidBrush(SD.Color.FromArgb(0, 0, 0, 0)))
                    g.FillRectangle(clear, _holeLocal);

                g.CompositingMode = CompositingMode.SourceOver;
                using var pen = new SD.Pen(SD.Color.FromArgb(255, ThemePalette.Accent), 2f);
                g.DrawRectangle(pen, _holeLocal.X - 2, _holeLocal.Y - 2, _holeLocal.Width + 3, _holeLocal.Height + 3);
            }
        }
        _surface?.Dispose();
        _surface = bmp;
        PushLayered(bmp, 0);
    }

    private void PushLayered(SD.Bitmap bmp, byte constantAlpha)
    {
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memDc = CreateCompatibleDC(screenDc);
        IntPtr hBmp = bmp.GetHbitmap(SD.Color.FromArgb(0));
        IntPtr old = SelectObject(memDc, hBmp);
        try
        {
            var size = new SIZE { cx = bmp.Width, cy = bmp.Height };
            var src = new POINT { x = 0, y = 0 };
            var dst = new POINT { x = _monitor.X, y = _monitor.Y };
            var blend = new BLENDFUNCTION
            {
                BlendOp = AC_SRC_OVER,
                BlendFlags = 0,
                SourceConstantAlpha = constantAlpha,
                AlphaFormat = AC_SRC_ALPHA,
            };
            UpdateLayeredWindow(Handle, screenDc, ref dst, ref size, memDc, ref src, 0, ref blend, ULW_ALPHA);
        }
        finally
        {
            SelectObject(memDc, old);
            DeleteObject(hBmp);
            DeleteDC(memDc);
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int x; public int y; }
    [StructLayout(LayoutKind.Sequential)] private struct SIZE { public int cx; public int cy; }
    [StructLayout(LayoutKind.Sequential)] private struct BLENDFUNCTION { public byte BlendOp; public byte BlendFlags; public byte SourceConstantAlpha; public byte AlphaFormat; }

    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateCompatibleDC(IntPtr hDC);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(IntPtr hDC);
    [DllImport("gdi32.dll")] private static extern IntPtr SelectObject(IntPtr hDC, IntPtr hObject);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr hObject);
    [DllImport("user32.dll")] private static extern bool UpdateLayeredWindow(
        IntPtr hwnd, IntPtr hdcDst, ref POINT pptDst, ref SIZE psize,
        IntPtr hdcSrc, ref POINT pptSrc, int crKey, ref BLENDFUNCTION pblend, int dwFlags);
}

/// <summary>
/// CleanShot-style controls bar shown next to the capture region. Before capture:
/// Start Capture / Auto-Scroll / Cancel. During: live status (or a persistent amber hint),
/// the Auto-Scroll toggle, Done and Cancel. Placed just below the region; flips above when
/// the region runs to the bottom of the screen, and tucks inside the bottom of the region
/// when it spans the full screen height. Never activates (wheel keeps reaching the content)
/// and is excluded from capture. Done keeps the stitched result; Cancel and Esc discard it.
/// </summary>
public sealed class ScrollControlsBar : WF.Form
{
    public event Action? CancelRequested;
    public event Action? DoneRequested;
    public event Action? StartRequested;
    /// <summary>Reports a change between manual and automatic scrolling.</summary>
    public event Action<bool>? AutoScrollToggled;

    private readonly WF.Label _status;
    private readonly DarkButton _start;
    private readonly DarkButton _auto;
    private readonly WF.FlowLayoutPanel _directions;
    private readonly ScrollHeading _preset;
    private string _progress = "Scroll to begin";
    private readonly DarkButton _done;
    private readonly DarkButton _pause;
    private readonly DarkButton _speed;
    internal ScrollingCaptureService.Controls Session { get; } = new();
    private readonly SD.Rectangle _region;
    private bool _started;
    private bool _autoOn;
    private readonly WinShot.Capture.RectangleTween _reveal = new();
    private IDisposable? _revealTween;
    private IDisposable? _fade;
    private byte _alpha;
    private ScrollHint _hint = ScrollHint.None; // a persistent hint overrides live status text

    // Point-based fonts render at the monitor's DPI, so the fixed-pixel layout has to be
    // scaled for the target monitor or the status label and buttons clip on a 125%/150%
    // display. AutoScaleMode.Dpi cannot do this: it only reacts to DPI *changes*, so on
    // the monitor a window is born on it never scales at all. Same treatment as every
    // other WinForms surface in the app (FastRecordingControlBar, the selectors, ...).
    private readonly double _scale;

    private int S(int logical) => WinShot.Recording.RecordingMonitorDpi.Px(logical, _scale);

    public ScrollControlsBar(SD.Rectangle regionScreen, ScrollDirection? preset = null, bool reverse = false)
    {
        _preset = ScrollCaptureCommand.Heading(preset, reverse);
        SD.Rectangle targetScreen = WF.Screen.FromRectangle(regionScreen).Bounds;
        _scale = WinShot.Recording.RecordingMonitorDpi.ScaleFor(targetScreen);
        // Born ON the target monitor: a window created at (0,0) on the primary and moved
        // later gets WM_DPICHANGED on the move and rescales on top of the pre-applied
        // _scale, which double-scales the bar on a mixed-DPI setup.
        Location = targetScreen.Location;
        AutoScaleMode = WF.AutoScaleMode.None;
        FormBorderStyle = WF.FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = WF.FormStartPosition.Manual;
        TopMost = true;
        BackColor = ThemePalette.Elevated;
        Padding = new WF.Padding(S(12), S(8), S(12), S(8));

        // Fixed width so the live status text ("12 frames — 4000px") never grows the
        // bar mid-capture (which would otherwise leave the rounded region stale and clip Done).
        _status = new StatusPill
        {
            Name = "ScrollCaptureStatus",
            AutoSize = false,
            Size = new SD.Size(S(310), S(28)),
            BackColor = ThemePalette.SurfaceAlt,
            AutoEllipsis = true,
            ForeColor = ThemePalette.TextSecondary,
            Font = ThemePalette.ScaledUiFont(ThemePalette.TextBodyPt, _scale),
            Text = _progress,
            Visible = false,
            TextAlign = SD.ContentAlignment.MiddleCenter,
            Anchor = WF.AnchorStyles.None,
            AccessibleName = "Scrolling capture status",
            AccessibleDescription = "Live capture progress and recovery guidance.",
            AccessibleRole = WF.AccessibleRole.StaticText,
        };

        var cancel = MakeButton("Cancel · Esc", "ScrollCaptureCancel", "Cancel scrolling capture",
            "Discard the capture. Keyboard shortcut: Alt+X or Escape.",
            ThemePalette.SurfaceAlt, ThemePalette.TextPrimary);
        cancel.Click += (_, _) => PerformAction(ScrollChromeAction.Cancel);

        _auto = MakeButton("Auto-Scroll", "ScrollCaptureAuto", "Toggle automatic scrolling",
            "Switch between manual and automatic scrolling. Auto-scroll runs only while the pointer is over the region. Keyboard shortcut: Alt+A.",
            ThemePalette.SurfaceAlt, ThemePalette.TextPrimary);
        _directions = new WF.FlowLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = WF.AutoSizeMode.GrowAndShrink,
            WrapContents = false,
            Anchor = WF.AnchorStyles.None,
            Margin = new WF.Padding(0, S(8), 0, 0),
            Visible = false,
        };
        foreach (var (heading, arrow) in new[] { (ScrollHeading.Down, "↓"), (ScrollHeading.Up, "↑"),
                     (ScrollHeading.Right, "→"), (ScrollHeading.Left, "←") })
        {
            var button = MakeButton($"{arrow} {heading}", $"ScrollCapture{heading}",
                $"Auto-scroll {heading}", "Start automatic scrolling in this direction.",
                ThemePalette.SurfaceAlt, ThemePalette.TextPrimary);
            button.Click += (_, _) =>
            {
                if (Session.Detected != ScrollHeading.Detect) return;
                Session.Requested = heading;
                ToggleAuto();
            };
            _directions.Controls.Add(button);
        }
        _auto.Click += (_, _) =>
        {
            if (!_autoOn && _preset == ScrollHeading.Detect && Session.Detected == ScrollHeading.Detect)
                _directions.Visible = !_directions.Visible;
            else
                ToggleAuto();
        };
        UpdateAutoLabel();

        // AccentDeep, not Accent: these two carry a WHITE label, and white on the raw accent is
        // 3.65:1 — under the text floor, on the only two affirmative buttons this surface has.
        _start = MakeButton("Start capture", "ScrollCaptureStart", "Start scrolling capture",
            "Begin capturing without moving focus from the captured app. Keyboard shortcut: Alt+S.",
            ThemePalette.AccentDeep, SD.Color.White);
        _start.Click += (_, _) => PerformAction(ScrollChromeAction.Start);

        _pause = MakeButton("Pause", "ScrollCapturePause", "Pause or resume capture",
            "Hold the current capture and stop automatic scrolling. Alt+P resumes.",
            ThemePalette.SurfaceAlt, ThemePalette.TextPrimary);
        _pause.Visible = false;
        _pause.Click += (_, _) => PerformAction(ScrollChromeAction.Pause);
        _speed = MakeButton("Fast", "ScrollCaptureSpeed", "Automatic scroll speed",
            "Cycle the maximum wheel step between fast, slow and medium.",
            ThemePalette.SurfaceAlt, ThemePalette.TextPrimary);
        _speed.Visible = false;
        _speed.Click += (_, _) =>
        {
            Session.MaxNotches = Session.MaxNotches switch { 8 => 1, 1 => 3, _ => 8 };
            _speed.Text = Session.MaxNotches switch { 1 => "Slow", 3 => "Medium", _ => "Fast" };
        };
        _done = MakeButton("Done · Enter", "ScrollCaptureDone", "Finish scrolling capture",
            "Keep the captured result. Keyboard shortcut: Enter or Alt+D.",
            ThemePalette.AccentDeep, SD.Color.White);
        _done.Visible = false;
        _done.Click += (_, _) => PerformAction(ScrollChromeAction.Done);

        // Leave room for the widest live labels (Auto-Scroll Right,
        // Medium, Resume) even on a narrow or high-DPI display.
        bool compact = targetScreen.Width < S(960);
        var table = new WF.TableLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = WF.AutoSizeMode.GrowAndShrink,
            ColumnCount = 7,
            RowCount = compact ? 3 : 2,
            Dock = WF.DockStyle.Fill,
            BackColor = ThemePalette.Elevated,
        };
        table.Controls.Add(_status, 0, 0);
        if (compact) table.SetColumnSpan(_status, table.ColumnCount);
        int row = compact ? 1 : 0;
        table.Controls.Add(_auto, 1, row);
        table.Controls.Add(_start, 2, row);
        table.Controls.Add(_speed, 3, row);
        table.Controls.Add(_pause, 4, row);
        table.Controls.Add(_done, 5, row);
        table.Controls.Add(cancel, 6, row);
        table.Controls.Add(_directions, 0, row + 1);
        table.SetColumnSpan(_directions, table.ColumnCount);

        Controls.Add(table);
        AutoSize = true;
        AutoSizeMode = WF.AutoSizeMode.GrowAndShrink;

        _region = regionScreen;
        Shown += (_, _) =>
        {
            PositionNear(_region);
        };
        // Keep the bar on screen when the chooser opens or a label changes.
        SizeChanged += (_, _) =>
        {
            if (!_reveal.IsActive) PositionNear(_region); // the glide owns the position while it runs
        };
    }

    protected override bool ShowWithoutActivation => true;

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= CaptureExclusion.WS_EX_LAYERED | CaptureExclusion.WS_EX_NOACTIVATE;
            return cp;
        }
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        PopupChrome.TryApplyNativeCorners(Handle);
        CaptureExclusion.ApplyLayeredOpaque(Handle);
        CaptureExclusion.SetLayeredAlpha(Handle, 0); // the fade in OnShown brings it up
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        _fade = ScrollChromeFade.In(SetChromeAlpha);
    }

    /// <summary>Fades the bar out and completes once it is gone; the caller then closes.</summary>
    public Task FadeOutAsync()
    {
        if (IsDisposed || !IsHandleCreated) return Task.CompletedTask;
        _fade?.Dispose();
        return ScrollChromeFade.Out(SetChromeAlpha, _alpha, out _fade);
    }

    private void SetChromeAlpha(byte alpha)
    {
        _alpha = alpha; // what the exit fades down from when it starts inside the entrance
        if (IsDisposed || !IsHandleCreated) return;
        CaptureExclusion.SetLayeredAlpha(Handle, alpha);
    }

    private void Start()
    {
        if (_started) return;
        _started = true;
        _directions.Visible = false;
        _start.Visible = false;
        _done.Visible = _pause.Visible = _speed.Visible = true;
        RevealCaptureControls();
        StartRequested?.Invoke();
    }

    /// <summary>
    /// Grows the capsule into the full capture bar. The controls appear at their final size
    /// and the window glides from the capsule's rect to the bar's, re-centred on the region,
    /// so the bar reads as expanding rather than being replaced.
    /// </summary>
    private void RevealCaptureControls()
    {
        if (IsDisposed) return;
        if (!IsHandleCreated)
        {
            _status.Visible = true;
            return;
        }

        SD.Rectangle from = Bounds;
        AutoSize = false; // the glide sets Size itself; AutoSize would snap it back
        _status.Visible = true;
        PerformLayout();
        SD.Size grown = PreferredSize;
        SD.Rectangle to = new(PositionFor(_region, grown), grown);

        _revealTween?.Dispose();
        _reveal.Retarget(from, to);
        _revealTween = Motion.Run(Motion.SwapMs, Motion.EaseOutCubic,
            p =>
            {
                if (IsDisposed) return;
                _reveal.Update((float)p);
                Bounds = _reveal.Current;
            },
            () =>
            {
                _reveal.Stop();
                if (IsDisposed) return;
                AutoSize = true;
                PositionNear(_region);
            });
    }

    private sealed class StatusPill : WF.Label
    {
        protected override void OnPaintBackground(WF.PaintEventArgs e)
        {
            e.Graphics.Clear(Parent?.BackColor ?? ThemePalette.Elevated);
            PopupChrome.DrawFace(e.Graphics, ClientRectangle, Height / 2, BackColor);
        }
    }

    private ScrollHeading _shownHeading;

    private void UpdateAutoLabel()
    {
        _shownHeading = Session.Detected;
        var heading = _shownHeading != ScrollHeading.Detect ? _shownHeading : _preset;
        _auto.Text = _autoOn ? "Manual" : heading == ScrollHeading.Detect ? "Auto-Scroll ▾" : $"Auto-Scroll {heading}";
        _auto.AccessibleName = _autoOn ? "Switch to manual scrolling" :
            heading == ScrollHeading.Detect ? "Choose automatic scroll direction" : _auto.Text;
    }

    private void ToggleAuto()
    {
        _directions.Visible = false;
        _autoOn = !_autoOn;
        UpdateAutoLabel();
        if (_autoOn && !_started)
            Start();
        AutoScrollToggled?.Invoke(_autoOn);
        if (!_autoOn) Session.Requested = ScrollHeading.Detect;
    }

    /// <summary>Runs a scoped keyboard command without activating the controls window.</summary>
    internal void PerformAction(ScrollChromeAction action)
    {
        switch (action)
        {
            case ScrollChromeAction.Start:
                Start();
                break;
            case ScrollChromeAction.ToggleAuto:
                ToggleAuto();
                break;
            case ScrollChromeAction.Pause when _started:
                Session.Paused = !Session.Paused;
                _pause.Text = Session.Paused ? "Resume" : "Pause";
                break;
            case ScrollChromeAction.Done when _started:
                DoneRequested?.Invoke();
                break;
            case ScrollChromeAction.Cancel:
                CancelRequested?.Invoke();
                break;
        }
    }

    /// <summary>Programmatic start for the scroll-region automation command.</summary>
    public void StartAutomatically(bool auto)
    {
        if (auto && !_autoOn) ToggleAuto();
        else Start();
    }

    public void SetStatus(string text)
    {
        if (IsDisposed) return;
        _progress = text;
        if (Session.Detected != ScrollHeading.Detect && Session.Detected != _shownHeading)
        {
            _directions.Visible = false;
            UpdateAutoLabel();
        }
        if (_hint != ScrollHint.None && !Session.Paused)
        {
            SetHint(_hint);
            return;
        }
        _status.ForeColor = ThemePalette.TextSecondary;
        _status.Text = text;
        Announce(text);
    }

    /// <summary>Shows a persistent hint that overrides the live status text until the service
    /// clears it (the next <see cref="SetStatus"/> repaints normal text once cleared). Amber
    /// for the nudges, body text for the pointer gate -- see ScrollHintText.ColorFor.</summary>
    public void SetHint(ScrollHint hint)
    {
        if (IsDisposed) return;
        _hint = hint;
        if (hint == ScrollHint.None || Session.Paused)
        {
            SetStatus(_progress);
            return;
        }
        _status.ForeColor = ScrollHintText.ColorFor(hint);
        var heading = Session.Detected == ScrollHeading.Detect ? Session.Requested : Session.Detected;
        _status.Text = hint == ScrollHint.MoveCursorHere && heading != ScrollHeading.Detect
            ? $"{heading}  ·  Move the pointer into the area"
            : ScrollHintText.For(hint) ?? _status.Text;
        Announce(_status.Text);
    }

    /// <summary>
    /// A DarkButton, not a WF.Button with FlatStyle.Flat. Flat cannot round a corner, so this
    /// bar shipped four hard-edged rectangles — including a square blue Done — in an app whose
    /// every other button is a 6 px rounded one, and it was the only WinForms surface still
    /// doing it. DarkButton also owns the hover and press ladder rather than having it handed
    /// in, which is how the neutral buttons here used to hover to a different shade from every
    /// other neutral WinForms surface, and how press used to be pixel-identical to hover.
    /// </summary>
    private DarkButton MakeButton(string text, string name, string accessibleName,
        string accessibleDescription, SD.Color fill, SD.Color fore)
    {
        return new DarkButton
        {
            Name = name,
            Text = text,
            Scale = _scale,
            AutoSize = true,
            BackColor = ThemePalette.Elevated,
            FillColor = fill,
            ForeColor = fore,
            Padding = new WF.Padding(S(14), S(6), S(14), S(6)),
            Margin = new WF.Padding(S(8), 0, 0, 0),
            Anchor = WF.AnchorStyles.None,
            Font = ThemePalette.ScaledUiFont(ThemePalette.TextBodyLgPt, _scale, SD.FontStyle.Bold),
            MinimumSize = new SD.Size(0, S(40)),
            AccessibleName = accessibleName,
            AccessibleDescription = accessibleDescription,
        };
    }

    private void Announce(string text)
    {
        if (!IsHandleCreated || string.IsNullOrWhiteSpace(text)) return;
        try
        {
            _status.AccessibilityObject.RaiseAutomationNotification(
                WF.Automation.AutomationNotificationKind.Other,
                WF.Automation.AutomationNotificationProcessing.MostRecent,
                text);
        }
        catch
        {
            // UI Automation is optional; visible status remains the fallback.
        }
    }

    protected override void OnFormClosed(WF.FormClosedEventArgs e)
    {
        _revealTween?.Dispose();
        _revealTween = null;
        _fade?.Dispose();
        _fade = null;
        _reveal.Stop();
        base.OnFormClosed(e);
    }

    /// <summary>
    /// A form disposed without being closed never raises FormClosed, and an in-flight fade
    /// holds Motion's process-wide high-resolution clock for the rest of the process. Both
    /// teardown paths have to release it.
    /// </summary>
    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _revealTween?.Dispose();
            _revealTween = null;
            _fade?.Dispose();
            _fade = null;
            _reveal.Stop();
        }
        base.Dispose(disposing);
    }

    private void PositionNear(SD.Rectangle region) => Location = PositionFor(region, Size);

    private SD.Point PositionFor(SD.Rectangle region, SD.Size size)
    {
        var mon = WF.Screen.FromRectangle(region).Bounds;
        int gap = S(14), pad = S(8);
        int x = region.Left + (region.Width - size.Width) / 2;

        int below = region.Bottom + gap;
        int above = region.Top - size.Height - gap;
        int y;
        if (below + size.Height <= mon.Bottom - pad)
            y = below;                                  // room below the region
        else if (above >= mon.Top + pad)
            y = above;                                  // else above the region
        else
            y = region.Bottom - size.Height - gap;           // full-height region: tuck inside the bottom

        x = Math.Clamp(x, mon.Left + pad, Math.Max(mon.Left + pad, mon.Right - size.Width - pad));
        y = Math.Clamp(y, mon.Top + pad, Math.Max(mon.Top + pad, mon.Bottom - size.Height - pad));
        return new SD.Point(x, y);
    }

}

internal enum ScrollChromeAction { Start, ToggleAuto, Done, Cancel, Pause }

internal static class ScrollKeyboardShortcuts
{
    public const string Start = "Alt+S";
    public const string ToggleAuto = "Alt+A";
    public const string Done = "Alt+D";
    public const string Cancel = "Alt+X";
}

/// <summary>User-facing text for the persistent capture hints, shared by the controls bar
/// and the preview panel (the user watches the bottom-right preview, so warnings must show
/// there too, not only on the bar).</summary>
internal static class ScrollHintText
{
    public static string? For(ScrollHint hint) => hint switch
    {
        ScrollHint.SlowDown => "Uncertain join · Scroll back a little",
        ScrollHint.AlreadyCaptured => "Already captured — scroll past the captured area",
        ScrollHint.MoveCursorHere => "Move the pointer over the region to keep scrolling",
        _ => null,
    };

    /// <summary>
    /// Amber is for the two nudges that mean something went wrong. MoveCursorHere is
    /// Auto-Scroll's ordinary paused state -- and the state the user is in the instant they
    /// press the button, since the controls bar sits outside the region -- so a warning
    /// colour there fires during normal use and stops meaning "warning".
    /// </summary>
    public static SD.Color ColorFor(ScrollHint hint) =>
        hint == ScrollHint.MoveCursorHere ? ThemePalette.TextSecondary : ThemePalette.Warn;
}

/// <summary>
/// Live preview panel pinned to the bottom-right of the region's monitor, showing the
/// stitched image growing as the capture proceeds (CleanShot shows the same). Excluded from
/// capture so it never appears in the stitch; never activates.
/// </summary>
public sealed class ScrollPreviewPanel : WF.Form
{
    private readonly WF.PictureBox _pic;
    private readonly WF.Label _caption;
    private bool _hintShowing;
    private string _progress = "Ready";
    private IDisposable? _fade;
    private byte _alpha;

    // Same reason as ScrollControlsBar: AutoScaleMode.Dpi never fires on the monitor a
    // window is born on, so the panel laid out at 96-dpi metrics while its point-sized
    // caption rendered at the real DPI.
    private readonly double _scale;

    private int S(int logical) => WinShot.Recording.RecordingMonitorDpi.Px(logical, _scale);

    public ScrollPreviewPanel(SD.Rectangle regionScreen)
    {
        SD.Rectangle targetScreen = WF.Screen.FromRectangle(regionScreen).Bounds;
        _scale = WinShot.Recording.RecordingMonitorDpi.ScaleFor(targetScreen);
        Location = targetScreen.Location;
        AutoScaleMode = WF.AutoScaleMode.None;
        FormBorderStyle = WF.FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = WF.FormStartPosition.Manual;
        TopMost = true;
        BackColor = ThemePalette.Elevated;
        Padding = new WF.Padding(S(8));
        Size = new SD.Size(S(220), S(300));

        _caption = new WF.Label
        {
            Name = "ScrollPreviewStatus",
            Dock = WF.DockStyle.Bottom,
            Height = S(32), // two lines, so the "slow down" warning fits
            ForeColor = ThemePalette.TextSecondary,
            Font = ThemePalette.ScaledUiFont(ThemePalette.TextCaptionPt, _scale),
            Text = _progress,
            TextAlign = SD.ContentAlignment.MiddleCenter,
            AccessibleName = "Scrolling capture preview status",
            AccessibleDescription = "Live capture progress and recovery guidance.",
            AccessibleRole = WF.AccessibleRole.StaticText,
        };
        _pic = new WF.PictureBox
        {
            Name = "ScrollCapturePreview",
            Dock = WF.DockStyle.Fill,
            SizeMode = WF.PictureBoxSizeMode.Zoom,
            BackColor = ThemePalette.WindowBg,
            AccessibleName = "Scrolling capture preview",
            AccessibleDescription = "A local preview of the stitched screenshot.",
            AccessibleRole = WF.AccessibleRole.Graphic,
        };
        Controls.Add(_pic);
        Controls.Add(_caption);

        Shown += (_, _) => PositionBottomRight(regionScreen);
    }

    protected override bool ShowWithoutActivation => true;

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= CaptureExclusion.WS_EX_LAYERED | CaptureExclusion.WS_EX_NOACTIVATE;
            return cp;
        }
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        PopupChrome.TryApplyNativeCorners(Handle);
        CaptureExclusion.ApplyLayeredOpaque(Handle);
        CaptureExclusion.SetLayeredAlpha(Handle, 0); // the fade in OnShown brings it up
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        _fade = ScrollChromeFade.In(SetChromeAlpha);
    }

    /// <summary>Fades the preview out and completes once it is gone; the caller then closes.</summary>
    public Task FadeOutAsync()
    {
        if (IsDisposed || !IsHandleCreated) return Task.CompletedTask;
        _fade?.Dispose();
        return ScrollChromeFade.Out(SetChromeAlpha, _alpha, out _fade);
    }

    private void SetChromeAlpha(byte alpha)
    {
        _alpha = alpha; // what the exit fades down from when it starts inside the entrance
        if (IsDisposed || !IsHandleCreated) return;
        CaptureExclusion.SetLayeredAlpha(Handle, alpha);
    }

    // At most one frame waits for the UI. Closing the window can discard a
    // pending BeginInvoke, so disposal also takes ownership of that frame.
    private SD.Bitmap? _pending;

    internal void QueueImage(SD.Bitmap image)
    {
        var replaced = Interlocked.Exchange(ref _pending, image);
        if (replaced is not null)
        {
            replaced.Dispose();
            return;
        }
        try
        {
            if (IsHandleCreated && !IsDisposed && !Disposing)
            {
                BeginInvoke(new Action(() =>
                {
                    if (Interlocked.Exchange(ref _pending, null) is { } latest)
                        SetImage(latest);
                }));
                return;
            }
        }
        catch (InvalidOperationException) { /* Handle closed during dispatch. */ }
        Interlocked.Exchange(ref _pending, null)?.Dispose();
    }

    /// <summary>Takes ownership of <paramref name="image"/> (disposes the previous one).</summary>
    public void SetImage(SD.Bitmap image, string? caption = null)
    {
        if (IsDisposed) { image.Dispose(); return; }
        var old = _pic.Image;
        _pic.Image = image;
        old?.Dispose();
        if (caption is not null) SetCaption(caption);
    }

    /// <summary>Live progress text under the preview ("12 frames — 4000px").</summary>
    public void SetCaption(string text)
    {
        if (IsDisposed) return;
        _progress = text;
        if (_hintShowing) return;
        _caption.ForeColor = ThemePalette.TextSecondary;
        _caption.Text = text;
    }

    /// <summary>The hint shown under the preview, mirroring the controls bar — the user is
    /// usually watching this panel while scrolling.</summary>
    public void SetHint(ScrollHint hint)
    {
        if (IsDisposed) return;
        _hintShowing = hint != ScrollHint.None;
        if (!_hintShowing)
        {
            _caption.Text = _progress;
            _caption.ForeColor = ThemePalette.TextSecondary;
            return;
        }
        _caption.ForeColor = ScrollHintText.ColorFor(hint);
        _caption.Text = ScrollHintText.For(hint) ?? _caption.Text;
    }

    protected override void OnFormClosed(WF.FormClosedEventArgs e)
    {
        _fade?.Dispose();
        _fade = null;
        _pic.Image?.Dispose();
        _pic.Image = null;
        base.OnFormClosed(e);
    }

    /// <summary>
    /// A form disposed without being closed never raises FormClosed, and an in-flight fade
    /// holds Motion's process-wide high-resolution clock for the rest of the process. Both
    /// teardown paths have to release it.
    /// </summary>
    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _fade?.Dispose();
            _fade = null;
            Interlocked.Exchange(ref _pending, null)?.Dispose();
            _pic.Image?.Dispose();
            _pic.Image = null;
        }
        base.Dispose(disposing);
    }

    private void PositionBottomRight(SD.Rectangle region)
    {
        var mon = WF.Screen.FromRectangle(region).Bounds;
        int inset = S(20);
        Location = new SD.Point(mon.Right - Width - inset, mon.Bottom - Height - inset);
    }
}
