using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

public sealed class FastDisplayPickerDialog : WF.Form
{
    private static readonly SD.Color Back = ThemePalette.ToolbarBg;
    private static readonly SD.Color ButtonBack = ThemePalette.SurfaceAlt;
    // AccentDeep: the Record button is a DarkButton, which puts a WHITE label on a saturated
    // fill, and white on the raw accent is 3.65:1 — under the 4.5:1 text floor.
    private static readonly SD.Color Accent = ThemePalette.AccentDeep;
    private static readonly SD.Color TextColor = ThemePalette.TextPrimary;

    // Point fonts render at the monitor's DPI, so the fixed-pixel layout scales with
    // the cursor monitor or labels truncate on 125%/150% displays.
    private readonly double _scale;

    private int S(int logical) => (int)Math.Round(logical * _scale);

    internal FastDisplayPickerDialog(bool forRecording)
    {
        var target = MonitorPlacement.Active();
        _scale = target.Scale;
        AutoScaleMode = WF.AutoScaleMode.None;
        AutoSize = true;
        AutoSizeMode = WF.AutoSizeMode.GrowAndShrink;
        BackColor = Back;
        FormBorderStyle = WF.FormBorderStyle.None;
        KeyPreview = true;
        Padding = new WF.Padding(S(18));
        ShowInTaskbar = false;
        StartPosition = WF.FormStartPosition.Manual;
        Location = target.WorkingArea.Location;
        TopMost = true;

        var panel = new WF.FlowLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = WF.AutoSizeMode.GrowAndShrink,
            BackColor = Back,
            FlowDirection = WF.FlowDirection.TopDown,
            Margin = WF.Padding.Empty,
            Padding = WF.Padding.Empty,
            WrapContents = false,
        };

        panel.Controls.Add(new WF.Label
        {
            AutoSize = false,
            Font = ThemePalette.ScaledUiFont(ThemePalette.TextBodyLgPt, _scale, SD.FontStyle.Bold),
            ForeColor = TextColor,
            Height = S(24),
            Margin = new WF.Padding(0, 0, 0, S(8)),
            Text = forRecording ? "Choose displays to record" : "Choose displays to capture",
            Width = S(260),
        });

        var screens = WF.Screen.AllScreens;
        var selected = new HashSet<int>();
        DarkButton confirm = Button(forRecording ? "Record" : "Capture", 74, ButtonBack);
        confirm.Enabled = false;
        confirm.EnabledChanged += (_, _) =>
        {
            confirm.FillColor = confirm.Enabled ? Accent : ButtonBack;
            confirm.Invalidate();
        };

        for (int i = 0; i < screens.Length; i++)
        {
            int index = i;
            var screen = screens[i];
            var bounds = screen.Bounds;
            var button = Button(
                $"Display {i + 1}{(screen.Primary ? " · primary" : "")} · {bounds.Width}×{bounds.Height}",
                260,
                ButtonBack);
            button.Click += (_, _) =>
            {
                if (!selected.Add(index))
                    selected.Remove(index);
                button.FillColor = selected.Contains(index) ? Accent : ButtonBack;
                button.Invalidate();
                confirm.Enabled = selected.Count > 0;
            };
            panel.Controls.Add(button);
        }

        var all = Button(forRecording ? "Record all displays" : "Capture all displays", 260, ButtonBack);
        all.Click += (_, _) =>
        {
            SelectedDisplays = screens.Select(s => s.Bounds).ToArray();
            DialogResult = WF.DialogResult.OK;
        };
        panel.Controls.Add(all);

        var bottom = new WF.FlowLayoutPanel
        {
            BackColor = Back,
            FlowDirection = WF.FlowDirection.RightToLeft,
            Margin = new WF.Padding(0, S(10), 0, 0),
            Padding = WF.Padding.Empty,
            Size = new SD.Size(S(260), S(36)),
            WrapContents = false,
        };

        var cancel = Button("Cancel", 74, ButtonBack);
        cancel.Click += (_, _) => DialogResult = WF.DialogResult.Cancel;
        // The action pair reads as buttons, not list rows: centered labels, a gap between.
        confirm.TextAlign = SD.ContentAlignment.MiddleCenter;
        confirm.Padding = WF.Padding.Empty;
        confirm.Margin = new WF.Padding(S(8), 0, 0, S(6));
        cancel.TextAlign = SD.ContentAlignment.MiddleCenter;
        cancel.Padding = WF.Padding.Empty;
        confirm.Click += (_, _) =>
        {
            if (selected.Count == 0)
                return;
            SelectedDisplays = selected.OrderBy(i => i).Select(i => screens[i].Bounds).ToArray();
            DialogResult = WF.DialogResult.OK;
        };
        bottom.Controls.Add(confirm);
        bottom.Controls.Add(cancel);
        panel.Controls.Add(bottom);

        Controls.Add(panel);
        // A form's Padding feeds AutoSize but does NOT position non-docked children —
        // without this the list hugs the top-left and all the padding lands bottom-right.
        panel.Location = new SD.Point(S(18), S(18));
        AcceptButton = confirm;
        CancelButton = cancel;

        MouseDown += (_, e) =>
        {
            if (e.Button == WF.MouseButtons.Left)
                Native.ReleaseCaptureAndDrag(Handle);
        };
        panel.MouseDown += (_, e) =>
        {
            if (e.Button == WF.MouseButtons.Left)
                Native.ReleaseCaptureAndDrag(Handle);
        };

        UpdateWindowRegion();
        Location = target.CenterPixels(PreferredSize);
        Load += (_, _) => Location = target.CenterPixels(Size);
        PopupChrome.AttachEntrance(this);
    }

    public SD.Rectangle[]? SelectedDisplays { get; private set; }

    /// <summary>Bounds of the chosen displays, or null on cancel.</summary>
    public static SD.Rectangle[]? ChooseDisplays(bool forRecording)
    {
        var screens = WF.Screen.AllScreens;
        if (screens.Length == 1)
            return [screens[0].Bounds];

        using var dialog = new FastDisplayPickerDialog(forRecording);
        PerfLog.TrackFirstShown(dialog, "display picker");
        return dialog.ShowDialog() == WF.DialogResult.OK ? dialog.SelectedDisplays : null;
    }

    protected override void OnKeyDown(WF.KeyEventArgs e)
    {
        if (e.KeyCode == WF.Keys.Escape)
        {
            DialogResult = WF.DialogResult.Cancel;
            Close();
            return;
        }

        base.OnKeyDown(e);
    }

    protected override void OnResize(EventArgs e)
    {
        base.OnResize(e);
        UpdateWindowRegion();
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        UpdateWindowRegion();
    }

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ClassStyle |= 0x00020000; // CS_DROPSHADOW, matching the Quick Access card
            return cp;
        }
    }

    protected override void OnPaint(WF.PaintEventArgs e)
    {
        base.OnPaint(e);
        PopupChrome.DrawBorder(e.Graphics, ClientSize, S(14));
    }

    private void UpdateWindowRegion()
    {
        PopupChrome.ApplyRegion(this, S(14));
    }

    private DarkButton Button(string text, int width, SD.Color fillColor) =>
        new()
        {
            Scale = _scale,
            BackColor = Back,
            CornerRadius = 8,
            FillColor = fillColor,
            Height = S(30),
            Margin = new WF.Padding(0, 0, 0, S(6)),
            Padding = new WF.Padding(S(10), 0, 0, 0),
            Text = text,
            TextAlign = SD.ContentAlignment.MiddleLeft,
            Width = S(width),
        };

    private static class Native
    {
        private const int WmNclbuttondown = 0x00A1;
        private static readonly IntPtr HtCaption = new(2);

        public static void ReleaseCaptureAndDrag(IntPtr handle)
        {
            ReleaseCapture();
            SendMessage(handle, WmNclbuttondown, HtCaption, IntPtr.Zero);
        }

        [System.Runtime.InteropServices.DllImport("gdi32.dll")]
        public static extern IntPtr CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);

        [System.Runtime.InteropServices.DllImport("gdi32.dll")]
        public static extern bool DeleteObject(IntPtr handle);

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern bool ReleaseCapture();

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    }
}
