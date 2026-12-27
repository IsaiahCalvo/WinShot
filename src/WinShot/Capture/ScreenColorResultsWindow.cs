using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Recording;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

internal sealed class ScreenColorResultsWindow : WF.Form
{
    private readonly double _scale;
    private readonly SD.Font _uiFont;
    private readonly SD.Font _iconFont;
    private readonly SD.Font _codeFont;
    private readonly WF.ToolTip _tips = new();
    private readonly WF.Panel _history;
    private readonly List<SwatchButton> _swatches = [];
    private readonly WF.TextBox[] _values;
    private readonly WF.Label _status;
    private readonly WF.Label _contrastLabel;
    private readonly RoundedPanel _sample;
    private readonly RoundedPanel _bgSwatch;
    private SD.Color _selected;
    private SD.Color _background = SD.Color.White;
    private int _selectionGeneration;
    private bool _canCloak = true;
    private bool _parked;
    private bool _hiding;
    private nint _previousForeground;
    private const int ClientHeight = 304;
    private const int CmykIndex = 3;
    private static readonly string[] Formats = ["HEX", "RGB", "HSL", "CMYK"];

    internal SD.Color ContrastBackground => _background;
    internal string ContrastReadoutText => _contrastLabel.Text;

    internal static string FormatContrastReadout(SD.Color foreground, SD.Color background)
    {
        double wcag = ColorMath.ContrastRatio(foreground, background);
        double apca = ColorMath.ApcaLc(foreground, background);
        string sign = apca >= 0 ? "+" : "";
        return string.Create(
            System.Globalization.CultureInfo.InvariantCulture,
            $"WCAG {wcag:0.00}:1   APCA {sign}{apca:0.00} Lc");
    }

    internal static ScreenColorResultsWindow Acquire(ScreenColorResultsWindow? cached,
        MonitorPlacement target, Action pickAnother, Action openSettings)
    {
        if (cached is { IsDisposed: false } && cached._scale == target.Scale)
            return cached;

        // All child controls and fonts use fixed pixels. A parked handle cannot
        // be rescaled by moving it and letting WM_DPICHANGED stretch the form.
        cached?.Dispose();
        return new ScreenColorResultsWindow(pickAnother, openSettings, target);
    }

    internal ScreenColorResultsWindow(Action pickAnother, Action openSettings)
        : this(pickAnother, openSettings, MonitorPlacement.Active()) { }

    private ScreenColorResultsWindow(Action pickAnother, Action openSettings, MonitorPlacement target)
    {
        _scale = target.Scale;
        _uiFont = ThemePalette.UiFontPx(S(13));
        _iconFont = ThemePalette.IconFontPx(S(14));
        _codeFont = new SD.Font("Consolas", S(13), SD.GraphicsUnit.Pixel);

        AutoScaleMode = WF.AutoScaleMode.None;
        StartPosition = WF.FormStartPosition.Manual;
        Text = "WinShot Color Picker";
        Font = _uiFont;
        BackColor = ThemePalette.WindowBg;
        ForeColor = ThemePalette.TextPrimary;
        FormBorderStyle = WF.FormBorderStyle.FixedDialog;
        ShowInTaskbar = false;
        MaximizeBox = false;
        MinimizeBox = false;
        ClientSize = new SD.Size(S(440), S(ClientHeight));
        Location = target.CenterPixels(Size);
        HandleCreated += (_, _) =>
        {
            DarkTitleBar.ApplyToHandle(Handle);
            PopupChrome.TryApplyNativeCorners(Handle);
        };

        var pick = Button("New", "New color", 14, 10, 63, 24, ThemePalette.AccentDeep, pickAnother);
        pick.TextAlign = SD.ContentAlignment.MiddleLeft;
        pick.Padding = new WF.Padding(S(8), 0, 0, 0);
        var eyedropper = new WF.Label
        {
            Bounds = Box(37, 0, 22, 24), Font = _iconFont, ForeColor = SD.Color.White,
            BackColor = SD.Color.Transparent, Text = "\uEF3C", TextAlign = SD.ContentAlignment.MiddleCenter,
        };
        eyedropper.Click += (_, _) => pick.PerformClick();
        pick.Controls.Add(eyedropper);
        Button("\uE713", "Color picker settings", 394, 8, 32, 28, BackColor, openSettings, _iconFont);

        _history = new WF.Panel { Bounds = Box(83, 8, 304, 28), AccessibleName = "Recent colors" };
        Controls.Add(_history);
        _sample = new RoundedPanel(S(7), drawHairline: true) { Bounds = Box(14, 54, 26, 160) };
        Controls.Add(_sample);

        _values = new WF.TextBox[Formats.Length];
        for (int i = 0; i < Formats.Length; i++)
        {
            int index = i;
            string format = Formats[i];
            var row = new RoundedPanel(S(7)) { Bounds = Box(50, 54 + 41 * i, 376, 37), BackColor = ThemePalette.SurfaceAlt };
            row.Controls.Add(new WF.Label
            {
                Bounds = Box(11, 0, 48, 37), Text = format, TextAlign = SD.ContentAlignment.MiddleLeft,
                ForeColor = ThemePalette.TextSecondary,
            });
            var value = new WF.TextBox
            {
                Bounds = Box(60, 9, 270, 20), Font = _codeFont, BorderStyle = WF.BorderStyle.None,
                ReadOnly = true, BackColor = ThemePalette.SurfaceAlt, ForeColor = ForeColor, AccessibleName = format,
            };
            _values[i] = value;
            row.Controls.Add(value);
            Button("\uE8C8", index == CmykIndex ? "Copy CMYK (Ctrl+Shift+C)" : $"Copy {format}", 340, 3, 31, 30,
                ThemePalette.SurfaceAlt, async () => await CopyAsync(_values[index].Text), _iconFont, row);
            Controls.Add(row);
        }

        // Built-in WCAG + APCA contrast checker bar matching macOS Color Picker results.
        var contrastRow = new RoundedPanel(S(7)) { Bounds = Box(14, 222, 412, 42), BackColor = ThemePalette.SurfaceAlt };
        _bgSwatch = new RoundedPanel(S(4), drawHairline: true)
        {
            Bounds = Box(10, 10, 22, 22), BackColor = _background, AccessibleName = "Contrast background color",
        };
        contrastRow.Controls.Add(_bgSwatch);
        _contrastLabel = new WF.Label
        {
            Bounds = Box(38, 0, 214, 42), Font = _codeFont, ForeColor = ThemePalette.TextPrimary,
            BackColor = ThemePalette.SurfaceAlt, TextAlign = SD.ContentAlignment.MiddleLeft,
            AccessibleName = "Contrast readout",
        };
        contrastRow.Controls.Add(_contrastLabel);
        Button("Set Background", "Set Background", 254, 7, 100, 28, ThemePalette.WindowBg, SetContrastBackground, parent: contrastRow);
        Button("Swap", "Swap", 358, 7, 46, 28, ThemePalette.WindowBg, SwapContrastColors, parent: contrastRow);
        Controls.Add(contrastRow);

        _status = new WF.Label { Bounds = Box(14, 272, 412, 24), ForeColor = ThemePalette.TextSecondary };
        Controls.Add(_status);
        Controls.Add(new WF.Panel { Bounds = Box(0, 44, 440, 1), BackColor = ThemePalette.SurfaceAlt });
    }

    private void SetContrastBackground()
    {
        _background = _selected;
        UpdateContrastReadout();
    }

    private void SwapContrastColors()
    {
        SD.Color previousSelected = _selected;
        _background = previousSelected;
        SelectColor(_bgSwatch.BackColor);
    }

    private void UpdateContrastReadout()
    {
        _bgSwatch.BackColor = _background;
        _bgSwatch.Invalidate();
        _contrastLabel.Text = FormatContrastReadout(_selected, _background);
    }

    private sealed class RoundedPanel(int radius, bool drawHairline = false) : WF.Panel
    {
        protected override void OnPaintBackground(WF.PaintEventArgs e)
        {
            e.Graphics.Clear(Parent?.BackColor ?? ThemePalette.WindowBg);
            PopupChrome.DrawFace(e.Graphics, ClientRectangle, radius, BackColor);
            if (!drawHairline || ClientRectangle.Width <= 1 || ClientRectangle.Height <= 1)
                return;
            var prev = e.Graphics.SmoothingMode;
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            var rect = new SD.Rectangle(0, 0, ClientRectangle.Width - 1, ClientRectangle.Height - 1);
            using var path = GdiPaths.RoundedRect(rect, Math.Max(1, radius));
            using var hairline = new SD.Pen(SD.Color.FromArgb(64, 255, 255, 255), 1f);
            e.Graphics.DrawPath(hairline, path);
            e.Graphics.SmoothingMode = prev;
        }
    }

    private int S(int value) => RecordingMonitorDpi.Px(value, _scale);
    private SD.Rectangle Box(int x, int y, int width, int height) => new(S(x), S(y), S(width), S(height));

    protected override bool ShowWithoutActivation => true;

    internal bool IsPresented => !_parked && !_hiding && IsHandleCreated && IsWindowVisible(Handle);

    internal static SD.Rectangle Place(SD.Rectangle area, SD.Size size)
    {
        size = new SD.Size(Math.Min(area.Width, size.Width), Math.Min(area.Height, size.Height));
        return new SD.Rectangle(area.Left + (area.Width - size.Width) / 2,
            area.Top + (area.Height - size.Height) / 2, size.Width, size.Height);
    }

    internal void PresentOn(SD.Rectangle area)
    {
        // Measure the native frame while hidden. Restore the full client size
        // when a cached result leaves a work area that forced it to shrink.
        _ = Handle;
        var size = SizeFromClientSize(new SD.Size(S(440), S(ClientHeight)));
        Bounds = Place(area, size);
        ShowResults();
    }

    internal void ShowResults()
    {
        bool wasHidden = _parked || !Visible;
        bool resumeFade = wasHidden || _hiding;
        _hiding = false;
        WindowMotion.CancelFormMotion(this);
        nint foreground = GetForegroundWindow();
        if (wasHidden && Motion.AnimationsEnabled())
            Opacity = 0d;
        else if (!Motion.AnimationsEnabled())
            Opacity = 1d;

        if (!_parked)
        {
            if (Visible)
                ShowWindow(Handle, SwShowNoActivate);
            else
                Show();
        }
        else
        {
            RedrawWindow(Handle, IntPtr.Zero, IntPtr.Zero, UpdateChildrenNow);
            SetWindowPos(Handle, IntPtr.Zero, 0, 0, 0, 0, RaiseWithoutActivation);
            if (!SetCloaked(false))
            {
                // A show request cannot clear a failed cloak. Give the form a
                // fresh handle and use ordinary show/hide for this session.
                _canCloak = _parked = false;
                RecreateHandle();
            }
            if (!IsWindowVisible(Handle))
                ShowWindow(Handle, SwShowNoActivate);
        }
        if (resumeFade)
            WindowMotion.PlayFormEntrance(this);
        if (foreground != Handle)
            _previousForeground = foreground;
        BeginInvoke(() =>
        {
            if (IsPresented && GetForegroundWindow() == foreground)
                Activate();
        });
    }

    internal void HideResults()
    {
        if (_hiding)
            return;
        _hiding = true;
        WindowMotion.PlayFormExit(this, CompleteHideResults);
    }

    private void CompleteHideResults()
    {
        if (IsDisposed || !_hiding)
            return;
        _hiding = false;
        bool hadFocus = GetForegroundWindow() == Handle;
        if (!SetCloaked(true))
            ShowWindow(Handle, SwHide);
        if (hadFocus && GetForegroundWindow() == Handle
            && (!IsWindow(_previousForeground) || !SetForegroundWindow(_previousForeground)))
            ShowWindow(Handle, SwHide);
        if (!IsDisposed)
            Opacity = 1d;
    }

    private bool SetCloaked(bool cloak)
    {
        if (!_canCloak)
            return false;
        int enabled = cloak ? 1 : 0;
        if (DwmSetWindowAttribute(Handle, DwmwaCloak, ref enabled, sizeof(int)) < 0)
            return false;
        _parked = cloak;
        return true;
    }

    private const int SwHide = 0;
    private const int SwShowNoActivate = 4;
    private const int DwmwaCloak = 13;
    private const uint UpdateChildrenNow = 0x0100 | 0x0080; // UPDATENOW | ALLCHILDREN
    // Keep the current bounds and owner order. Raise only this window.
    private const uint RaiseWithoutActivation = 0x0001 | 0x0002 | 0x0010 | 0x0200 | 0x0400;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint window, int attribute, ref int value, int size);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint flags);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RedrawWindow(nint window, nint updateRect, nint updateRegion, uint flags);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShowWindow(nint window, int command);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsWindowVisible(nint window);

    [DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern bool IsWindow(nint window);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint window);

    internal void Prepare()
    {
        static void CreateHandles(WF.Control control)
        {
            _ = control.Handle;
            foreach (WF.Control child in control.Controls)
                CreateHandles(child);
        }
        CreateHandles(this);
        // Leave the first show to ShowResults so the initial recent-color
        // controls are populated before Windows maps the form. Once shown,
        // HideResults keeps it composed for subsequent picks.
    }

    private DarkButton Button(string text, string name, int x, int y, int width, int height,
        SD.Color fill, Action action, SD.Font? font = null, WF.Control? parent = null)
    {
        var button = new DarkButton
        {
            Text = text, AccessibleName = name, Bounds = Box(x, y, width, height), Scale = _scale,
            CornerRadius = 7, BackColor = parent?.BackColor ?? BackColor, ForeColor = ForeColor,
            Font = font ?? _uiFont, FillColor = fill, TabStop = true,
        };
        button.Click += (_, _) => action();
        _tips.SetToolTip(button, name);
        (parent ?? this).Controls.Add(button);
        return button;
    }

    internal void Display(SD.Color color, IReadOnlyList<SD.Color> recentColors)
    {
        int index = 0;
        foreach (var recent in recentColors.Reverse())
        {
            if (index == _swatches.Count)
            {
                var chip = new SwatchButton(_scale) { Bounds = Box(index * 29, 2, 26, 24), BackColor = BackColor };
                chip.Click += (_, _) => SelectColor(chip.SwatchColor);
                chip.MouseHover += (_, _) => _tips.Show(ScreenColorFormats.Hex(chip.SwatchColor),
                    chip, chip.Width / 2, chip.Height, 3000);
                chip.MouseLeave += (_, _) => _tips.Hide(chip);
                _swatches.Add(chip);
                _history.Controls.Add(chip);
            }
            var swatch = _swatches[index++];
            swatch.SwatchColor = recent;
            swatch.Visible = true;
        }
        for (; index < _swatches.Count; index++) _swatches[index].Hide();
        SelectColor(color);
    }

    private void SelectColor(SD.Color color)
    {
        _selected = color;
        _selectionGeneration++;
        _sample.BackColor = color;
        _values[0].Text = ScreenColorFormats.Hex(color);
        _values[1].Text = ScreenColorFormats.Rgb(color);
        _values[2].Text = ScreenColorFormats.Hsl(color);
        _values[CmykIndex].Text = ScreenColorFormats.Cmyk(color);
        foreach (SwatchButton chip in _history.Controls)
            chip.Checked = chip.SwatchColor.ToArgb() == color.ToArgb();
        UpdateContrastReadout();
        _status.Text = "";
    }

    internal Task FinishInitialCopyAsync(string text, Task copy) => CopyAsync(text, copy);

    private async Task CopyAsync(string text, Task? pending = null)
    {
        int generation = _selectionGeneration;
        string status;
        try
        {
            await (pending ?? CaptureService.CopyColorTextAsync(text));
            status = $"Copied {text}";
        }
        catch (Exception ex)
        {
            Log.Error("Screen color clipboard write failed", ex);
            status = "Clipboard unavailable. Try Copy again.";
        }
        if (!IsDisposed && generation == _selectionGeneration)
            _status.Text = status;
    }

    protected override bool ProcessDialogKey(WF.Keys keyData)
    {
        if (keyData != WF.Keys.Escape)
            return base.ProcessDialogKey(keyData);
        Close();
        return true;
    }

    protected override bool ProcessCmdKey(ref WF.Message msg, WF.Keys keyData)
    {
        if (keyData != (WF.Keys.Control | WF.Keys.Shift | WF.Keys.C))
            return base.ProcessCmdKey(ref msg, keyData);
        _ = CopyAsync(_values[CmykIndex].Text);
        return true;
    }

    protected override void OnFormClosing(WF.FormClosingEventArgs e)
    {
        if (e.CloseReason == WF.CloseReason.UserClosing)
        {
            e.Cancel = true;
            HideResults();
        }
        base.OnFormClosing(e);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
            WindowMotion.CancelFormMotion(this);
        base.Dispose(disposing);
        if (!disposing)
            return;
        _tips.Dispose();
        _uiFont.Dispose();
        _iconFont.Dispose();
        _codeFont.Dispose();
    }

    internal sealed class SwatchButton : WF.Button
    {
        private readonly double _scale;
        private bool _checked;
        private SD.Color _color;
        internal SD.Color SwatchColor
        {
            get => _color;
            set
            {
                if (_color.ToArgb() == value.ToArgb()) return;
                _color = value;
                AccessibleName = $"Select {ScreenColorFormats.Hex(value)}";
                Invalidate();
            }
        }
        internal bool Checked
        {
            get => _checked;
            set { if (_checked != value) { _checked = value; Invalidate(); } }
        }

        internal SwatchButton(double scale)
        {
            _scale = scale;
            Cursor = WF.Cursors.Hand;
        }

        protected override void OnPaint(WF.PaintEventArgs e)
        {
            var g = e.Graphics;
            g.Clear(BackColor);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            float cx = Width / 2f, cy = Height / 2f;
            float radius = 8 * (float)_scale;
            using var fill = new SD.SolidBrush(SwatchColor);
            g.FillEllipse(fill, cx - radius, cy - radius, 2 * radius, 2 * radius);
            // Crisp 1 px hairline around every swatch circle so dark colors stand out on #1C1C1E.
            using var hairline = new SD.Pen(SD.Color.FromArgb(72, 255, 255, 255), 1f);
            g.DrawEllipse(hairline, cx - radius, cy - radius, 2 * radius, 2 * radius);
            using var ring = new SD.Pen(Checked ? SwatchColor : ThemePalette.BorderStrong, 1.5f * (float)_scale);
            if (Checked || Focused && ShowFocusCues)
            {
                float outer = 10 * (float)_scale;
                g.DrawEllipse(ring, cx - outer, cy - outer, 2 * outer, 2 * outer);
            }
            if (!Checked)
                return;
            double luminance = ThemePalette.ColorLuminance(SwatchColor.R, SwatchColor.G, SwatchColor.B);
            var ink = luminance > 0.45 ? SD.Color.FromArgb(11, 13, 18) : SD.Color.White;
            using var check = new SD.Pen(ink, 1.15f * (float)_scale)
            {
                StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round,
            };
            float d = (float)_scale;
            g.DrawLines(check, [new SD.PointF(cx - 3 * d, cy), new SD.PointF(cx - d, cy + 2 * d),
                new SD.PointF(cx + 3 * d, cy - 2 * d)]);
        }
    }
}
