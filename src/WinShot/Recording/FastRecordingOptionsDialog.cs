using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Recording;

public sealed class FastRecordingOptionsDialog : WF.Form
{
    private static readonly SD.Color Back = ThemePalette.ToolbarBg;
    private static readonly SD.Color FieldBack = ThemePalette.SurfaceAlt;
    private static readonly SD.Color TextColor = ThemePalette.TextPrimary;
    private static readonly SD.Color MutedText = ThemePalette.TextSecondary;
    // TextSecondary, not a grey typed in by hand: 170/170/170 is off the palette by six
    // channels and reads 6.5:1 where the token beside it reads 8.1, so the two muted greys on
    // this one card were visibly different weights of the same idea.
    private static readonly SD.Color HintText = ThemePalette.TextSecondary;

    // AccentDeep, not Accent: ActionButton puts a WHITE label on this fill, and white on the raw
    // accent is 3.65:1 — under the 4.5:1 text floor, on the button that starts the recording.
    // ThemePalette says so where AccentDeep is declared; this was the last WinForms fill that
    // had not read it.
    private static readonly SD.Color Accent = ThemePalette.AccentDeep;

    // Design-unit layout grid (96-DPI logical pixels, scaled by _scale everywhere).
    private const int DialogWidth = 286;
    private const int PadX = 18;
    private const int LabelWidth = 96;
    private const int FieldX = 120;
    private const int FieldWidth = 148;

    private readonly DarkSegmented _format;
    private readonly DarkDropDown _aspect;
    private readonly WF.Label _pixels;
    private Settings _settings;
    private SD.Rectangle _bounds;
    private SD.Rectangle? _editedRegion;

    internal event Action<SD.Rectangle, double?>? PreviewRegionChanged;

    internal static IReadOnlyList<RecordingAspectPreset> Presets => RecordingAspectPresets.All;

    internal static RecordingRegionSelection Fit(SD.Rectangle area, SD.Rectangle bounds, RecordingAspectPreset preset)
    {
        var rect = preset.Ratio is double ratio
            ? RecordingAspectPresets.Apply(area, ratio, bounds)
            : SD.Rectangle.Intersect(area, bounds);
        return RecordingRegionSelection.FromScreenSelection(rect);
    }

    internal RecordingRegionSelection Selection =>
        Fit(_editedRegion ?? _bounds, _bounds, Presets[Math.Max(0, _aspect.SelectedIndex)]);

    internal void SetDisplayBounds(SD.Rectangle bounds)
    {
        _bounds = bounds;
        _editedRegion = null;
        UpdatePixels();
    }

    internal void SetEditedRegion(SD.Rectangle screenRect)
    {
        _editedRegion = SD.Rectangle.Intersect(screenRect, _bounds);
        UpdatePixels(notifyPreview: false);
    }

    internal void ConfirmStartRecording() => Complete(WF.DialogResult.OK);

    private void UpdatePixels(bool notifyPreview = true)
    {
        var preset = Presets[Math.Max(0, _aspect.SelectedIndex)];
        var rect = Selection.ScreenRect;
        _pixels.Text = RecordingHudLayout.OutputLabel(rect, _settings, IsGif);
        if (notifyPreview)
            PreviewRegionChanged?.Invoke(rect, preset.Ratio);
    }
    private readonly WF.CheckBox _audioCheck;
    private readonly WF.Label _micDeviceLabel;
    private readonly DarkDropDown _micDeviceCombo;
    private readonly WF.CheckBox _systemAudioCheck;
    private readonly WF.Label _webcamLabel;
    private readonly DarkDropDown _webcamCombo;
    private readonly WF.Label _webcamDeviceLabel;
    private readonly DarkDropDown _webcamDeviceCombo;
    private readonly WF.Label _webcamSizeLabel;
    private readonly DarkNumberBox _webcamSizeBox;
    private readonly WF.Label _webcamSizeHint;

    // DeviceName values parallel to the combo items (index 0 = "Default", which
    // maps to the first real device). Populated lazily from RecordingDevices.
    private readonly List<string?> _micDeviceNames = new();
    private readonly List<string?> _webcamDeviceNames = new();
    private readonly WF.CheckBox _cursorCheck;
    private readonly WF.CheckBox _clickHighlightCheck;
    private readonly WF.CheckBox _keystrokeCheck;
    private readonly DarkNumberBox _countdownBox;
    private readonly DarkDropDown _fpsCombo;
    private readonly DarkDropDown _qualityCombo;
    private readonly WF.Label _fpsLabel;
    private readonly WF.Label _qualityLabel;
    private readonly WF.Label _gifFpsLabel;
    private readonly DarkDropDown _gifFpsCombo;
    private static FastRecordingOptionsDialog? _cached;
    private TaskCompletionSource<WF.DialogResult>? _completion;

    /// <summary>One vertical slot in the dialog. A row whose predicate is false is
    /// skipped entirely, so toggling options never leaves dead gaps. (A predicate,
    /// not Control.Visible: that getter reads false for everything while the form
    /// itself is still hidden.) Offsets and heights are design units.</summary>
    private readonly record struct Row(
        int GapBefore,
        int Height,
        Func<bool>? IsShown,
        (WF.Control Control, int OffsetY)[] Controls);

    private readonly List<Row> _rows = new();

    // Point-based fonts render at the monitor's DPI, but this layout is designed in
    // 96-DPI pixels — so every coordinate is multiplied by the cursor monitor's scale
    // or labels truncate on 125%/150% displays. (AutoScaleMode.Dpi can't do this: it
    // only reacts to DPI *changes*, never the monitor the form first appears on.)
    private readonly double _scale;

    private int S(int logical) => (int)Math.Round(logical * _scale);

    public FastRecordingOptionsDialog(Settings settings) : this(settings, MonitorPlacement.Active()) { }

    private FastRecordingOptionsDialog(Settings settings, MonitorPlacement target)
    {
        _settings = settings;
        _bounds = WF.Screen.FromRectangle(target.WorkingArea).Bounds;
        _scale = target.Scale;
        AutoScaleMode = WF.AutoScaleMode.None;
        BackColor = Back;
        // Inherited by every combo, checkbox, number box and button below: none sets its own.
        Font = ThemePalette.ScaledUiFont(ThemePalette.TextBodyPt, _scale);
        ClientSize = new SD.Size(S(DialogWidth), S(400)); // height is owned by Reflow()
        FormBorderStyle = WF.FormBorderStyle.None;
        PopupChrome.AttachNativeCorners(this);
        KeyPreview = true;
        MaximizeBox = false;
        MinimizeBox = false;
        ShowInTaskbar = false;
        StartPosition = WF.FormStartPosition.Manual;
        Location = target.WorkingArea.Location;
        TopMost = true;

        SetStyle(
            WF.ControlStyles.AllPaintingInWmPaint |
            WF.ControlStyles.OptimizedDoubleBuffer |
            WF.ControlStyles.ResizeRedraw |
            WF.ControlStyles.UserPaint,
            true);

        var title = Label("Record screen", PadX, 250, bold: true, size: ThemePalette.TextTitlePt);

        _format = new DarkSegmented
        {
            Scale = _scale,
            Options = ["MP4 video", "GIF animation"],
            Location = new SD.Point(S(PadX), 0),
            Size = new SD.Size(S(DialogWidth - PadX * 2), S(30)),
        };

        _aspect = Combo();
        _aspect.Items.AddRange(Presets.Select(p => p.Label));
        _aspect.SelectedIndex = 0;
        _pixels = Label("", FieldX, FieldWidth, color: HintText, size: ThemePalette.TextCaptionPt);
        _aspect.SelectedIndexChanged += (_, _) => UpdatePixels();

        // FPS + Quality. The GIF FPS row takes Quality's slot when GIF is selected
        // (Quality is meaningless for GIF here).
        _fpsLabel = Label("Frame rate", PadX, LabelWidth);
        _fpsCombo = Combo();
        _fpsCombo.Items.AddRange(["60 fps", "30 fps", "15 fps"]);
        _fpsCombo.SelectedIndex = 1;

        _qualityLabel = Label("Quality", PadX, LabelWidth);
        _qualityCombo = Combo();
        _qualityCombo.Items.AddRange(["High", "Medium", "Low"]);
        _qualityCombo.SelectedIndex = 1;

        _gifFpsLabel = Label("GIF frame rate", PadX, LabelWidth);
        _gifFpsCombo = Combo();
        _gifFpsCombo.Items.AddRange(["30 fps", "25 fps", "20 fps", "15 fps", "12 fps", "10 fps", "8 fps", "5 fps"]);
        _gifFpsCombo.SelectedIndex = 2;

        _audioCheck = Check("Record microphone", isChecked: false);
        _micDeviceLabel = Label("Mic device", PadX, LabelWidth);
        _micDeviceCombo = Combo();
        _systemAudioCheck = Check("Record system audio", isChecked: false);

        _webcamLabel = Label("Webcam", PadX, LabelWidth);
        _webcamCombo = Combo();
        _webcamCombo.Items.AddRange(["Off", "Top left", "Top right", "Bottom left", "Bottom right", "Fullscreen"]);
        _webcamCombo.SelectedIndex = 0;
        _webcamCombo.SelectedIndexChanged += (_, _) => UpdateMp4DependentState();

        _webcamDeviceLabel = Label("Camera", PadX, LabelWidth);
        _webcamDeviceCombo = Combo();

        _webcamSizeLabel = Label("Webcam size", PadX, LabelWidth);
        _webcamSizeBox = NumberBox(RecordingOptions.DefaultWebcamSizePercent.ToString());
        _webcamSizeHint = Label("10–45%", FieldX + 56, 90, color: HintText, size: ThemePalette.TextCaptionPt);

        _cursorCheck = Check("Capture cursor", isChecked: false);
        _clickHighlightCheck = Check("Highlight mouse clicks", isChecked: false);
        _keystrokeCheck = Check("Show keystrokes", isChecked: false);

        var countdownLabel = Label("Countdown (s)", PadX, LabelWidth);
        _countdownBox = NumberBox("0");
        var countdownHint = Label("0 = off", FieldX + 56, 90, color: HintText, size: ThemePalette.TextCaptionPt);

        var video = ActionButton("Record video", Accent);
        var gif = ActionButton("Record GIF", FieldBack);
        var cancel = ActionButton("Cancel", FieldBack);
        void Record(int format)
        {
            _format.SelectedIndex = format;
            Complete(WF.DialogResult.OK);
        }
        video.Click += (_, _) => Record(0);
        gif.Click += (_, _) => Record(1);
        cancel.Click += (_, _) => Complete(WF.DialogResult.Cancel);
        AcceptButton = video;
        CancelButton = cancel;

        // Rows in visual order. Labels sit 4 design px below their field's top so
        // their baselines align with combo text.
        bool Mp4() => IsMp4;
        bool MicOn() => IsMp4 && _audioCheck.Checked;
        bool WebcamOn() => IsMp4 && _webcamCombo.SelectedIndex > 0;
        AddRow(0, 24, null, (title, 0));
        AddRow(14, 30, null, (_format, 0));
        AddRow(10, 26, null, (Label("Aspect ratio", PadX, LabelWidth), 4), (_aspect, 0));
        AddRow(2, 20, null, (Label("Output", PadX, LabelWidth, color: HintText, size: ThemePalette.TextCaptionPt), 0), (_pixels, 0));
        AddRow(8, 26, Mp4, (_fpsLabel, 4), (_fpsCombo, 0));
        AddRow(8, 26, Mp4, (_qualityLabel, 4), (_qualityCombo, 0));
        AddRow(16, 26, () => !IsMp4, (_gifFpsLabel, 4), (_gifFpsCombo, 0));
        AddRow(16, 22, Mp4, (_audioCheck, 0));
        AddRow(8, 26, MicOn, (_micDeviceLabel, 4), (_micDeviceCombo, 0));
        AddRow(8, 22, Mp4, (_systemAudioCheck, 0));
        AddRow(16, 26, Mp4, (_webcamLabel, 4), (_webcamCombo, 0));
        AddRow(8, 26, WebcamOn, (_webcamDeviceLabel, 4), (_webcamDeviceCombo, 0));
        AddRow(8, 26, WebcamOn, (_webcamSizeLabel, 4), (_webcamSizeBox, 0), (_webcamSizeHint, 5));
        AddRow(16, 22, null, (_cursorCheck, 0));
        AddRow(4, 22, null, (_clickHighlightCheck, 0));
        AddRow(4, 22, null, (_keystrokeCheck, 0));
        AddRow(16, 26, null, (countdownLabel, 4), (_countdownBox, 0), (countdownHint, 5));
        AddRow(14, 32, null, (cancel, 0), (gif, 0), (video, 0));
        // CleanShot renders its shortcuts on the action rows themselves; the dialog is the
        // only place either key is discoverable, so it says both once under the buttons.
        var shortcutHint = Label(
            "Enter: video    Alt+Enter: GIF    Esc: cancel",
            PadX,
            DialogWidth - PadX * 2,
            color: HintText,
            size: ThemePalette.TextCaptionPt);
        shortcutHint.TextAlign = SD.ContentAlignment.MiddleCenter;
        AddRow(6, 18, null, (shortcutHint, 0));

        cancel.SetBounds(S(PadX), 0, S(60), S(32));
        gif.SetBounds(S(PadX + 64), 0, S(86), S(32));
        video.SetBounds(S(PadX + 154), 0, S(96), S(32));
        Reflow();

        _audioCheck.CheckedChanged += (_, _) => UpdateMp4DependentState();
        _format.SelectedIndexChanged += (_, _) => { UpdateMp4DependentState(); UpdatePixels(); };
        LoadDevices();
        ApplySettings(settings);
        Location = target.CenterPixels(Size);

        MouseDown += (_, e) =>
        {
            if (e.Button == WF.MouseButtons.Left)
                Native.ReleaseCaptureAndDrag(Handle);
        };
    }

    private void AddRow(int gapBefore, int height, Func<bool>? isShown, params (WF.Control, int)[] controls)
    {
        _rows.Add(new Row(gapBefore, height, isShown, controls));
        foreach ((WF.Control control, _) in controls)
            Controls.Add(control);
    }

    /// <summary>
    /// Stacks the visible rows top to bottom and sizes the dialog to fit, so the
    /// action row always sits a full padding above the bottom edge and hidden
    /// option rows collapse instead of leaving holes.
    /// </summary>
    private void Reflow()
    {
        int y = 18;
        foreach (Row row in _rows)
        {
            bool shown = row.IsShown?.Invoke() ?? true;
            if (shown)
                y += row.GapBefore;
            foreach ((WF.Control control, int offset) in row.Controls)
            {
                control.Visible = shown;
                if (shown)
                    control.Top = S(y + offset);
            }
            if (shown)
                y += row.Height;
        }

        int height = S(y + 18);
        if (ClientSize.Height != height)
            ClientSize = new SD.Size(S(DialogWidth), height);
    }

    /// <summary>
    /// Populates the microphone and webcam device pickers from RecordingDevices.
    /// Item 0 of each combo is "Default" (mapped to a null DeviceName so the
    /// recorder uses the system default); real devices follow. Best-effort: if
    /// enumeration fails the combos simply show "Default" only.
    /// </summary>
    private void LoadDevices()
    {
        _micDeviceCombo.Items.Clear();
        _micDeviceNames.Clear();
        _micDeviceCombo.Items.Add("Default");
        _micDeviceNames.Add(null);
        foreach (var device in RecordingDevices.Microphones())
        {
            _micDeviceCombo.Items.Add(Truncate(device.Label));
            _micDeviceNames.Add(device.DeviceName);
        }
        // When exactly one real device exists, default to it; otherwise leave on
        // "Default" so the recorder picks the system default microphone.
        _micDeviceCombo.SelectedIndex = _micDeviceCombo.Items.Count == 2 ? 1 : 0;

        _webcamDeviceCombo.Items.Clear();
        _webcamDeviceNames.Clear();
        foreach (var camera in RecordingDevices.Cameras())
        {
            _webcamDeviceCombo.Items.Add(Truncate(camera.Label));
            _webcamDeviceNames.Add(camera.DeviceName);
        }
        if (_webcamDeviceCombo.Items.Count == 0)
        {
            _webcamDeviceCombo.Items.Add("No camera found");
            _webcamDeviceNames.Add(null);
        }
        _webcamDeviceCombo.SelectedIndex = 0;
    }

    private static string Truncate(string text) =>
        text.Length <= 28 ? text : text[..27] + "…";

    /// <summary>Re-selects previously chosen devices by DeviceName after a re-enumeration,
    /// falling back to the pickers' defaults when a device is gone.</summary>
    private void RestoreDeviceSelection(string? micDeviceName, string? webcamDeviceName)
    {
        int micIndex = micDeviceName is null ? -1 : _micDeviceNames.IndexOf(micDeviceName);
        if (micIndex >= 0)
            _micDeviceCombo.SelectedIndex = micIndex;
        int camIndex = webcamDeviceName is null ? -1 : _webcamDeviceNames.IndexOf(webcamDeviceName);
        if (camIndex >= 0)
            _webcamDeviceCombo.SelectedIndex = camIndex;
    }

    public static FastRecordingOptionsDialog Create(Settings settings)
    {
        var target = MonitorPlacement.Active();
        var dialog = Interlocked.Exchange(ref _cached, null);
        // A cached dialog keeps the layout scale of the monitor it was built for;
        // rebuild when the cursor has moved to a monitor with a different scale.
        if (dialog is { IsDisposed: false } &&
            dialog._scale != target.Scale)
        {
            dialog.Dispose();
            dialog = null;
        }
        if (dialog is { IsDisposed: false })
        {
            // Re-enumerate devices on every open — the cached dialog otherwise shows
            // the hardware set from first open forever (a webcam plugged in later
            // would stay invisible). ApplySettings then re-selects the persisted picks
            // where those devices still exist.
            dialog.LoadDevices();
            dialog.ApplySettings(settings);
            dialog.ShowInTaskbar = false;
            dialog.Location = target.CenterPixels(dialog.Size);
            return dialog;
        }

        return new FastRecordingOptionsDialog(settings, target);
    }

    public static void Return(FastRecordingOptionsDialog dialog)
    {
        if (dialog.IsDisposed)
            return;

        dialog.DialogResult = WF.DialogResult.None;
        dialog._completion = null;
        dialog.Hide();
        if (_cached is null)
            _cached = dialog;
        else
            dialog.Dispose();
    }

    public Task<WF.DialogResult> ShowAsync()
    {
        _completion = new TaskCompletionSource<WF.DialogResult>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        Show();
        Activate();
        Focus();
        return _completion.Task;
    }

    private bool IsMp4 => _format.SelectedIndex == 0;

    public bool IsGif => !IsMp4;

    public bool RecordMicrophone => _audioCheck.Checked && IsMp4;

    public bool RecordSystemAudio => _systemAudioCheck.Checked && IsMp4;

    public bool CaptureCursor => _cursorCheck.Checked;

    public bool ShowClickHighlights => _clickHighlightCheck.Checked;

    public bool ShowKeystrokes => _keystrokeCheck.Checked;

    public int CountdownSeconds =>
        int.TryParse(_countdownBox.Text.Trim(), out int seconds)
            ? RecordingOptions.ClampCountdownSeconds(seconds)
            : RecordingOptions.MinCountdownSeconds;

    public string WebcamPosition => IsMp4
        ? _webcamCombo.SelectedIndex switch
        {
            1 => "top-left",
            2 => "top-right",
            3 => "bottom-left",
            4 => "bottom-right",
            5 => "fullscreen",
            _ => "off",
        }
        : "off";

    public int WebcamSizePercent =>
        int.TryParse(_webcamSizeBox.Text.Trim(), out int percent)
            ? RecordingOptions.ClampWebcamSizePercent(percent)
            : RecordingOptions.DefaultWebcamSizePercent;

    /// <summary>
    /// DeviceName of the chosen microphone, or <c>null</c> to use the system
    /// default. Only meaningful when <see cref="RecordMicrophone"/> is true.
    /// </summary>
    public string? MicrophoneDeviceName =>
        SelectedDeviceName(_micDeviceCombo, _micDeviceNames);

    /// <summary>
    /// DeviceName of the chosen webcam, or <c>null</c> when none is available.
    /// Only meaningful when <see cref="WebcamPosition"/> is not "off".
    /// </summary>
    public string? WebcamDeviceName =>
        SelectedDeviceName(_webcamDeviceCombo, _webcamDeviceNames);

    private static string? SelectedDeviceName(DarkDropDown combo, List<string?> names)
    {
        int index = combo.SelectedIndex;
        return index >= 0 && index < names.Count ? names[index] : null;
    }

    /// <summary>Chosen MP4 frame rate (fps). Applies to the H.264 recorder.</summary>
    public int RecordingFps => _fpsCombo.SelectedIndex switch
    {
        0 => 60,
        2 => 15,
        _ => 30,
    };

    /// <summary>Chosen GIF frame rate (fps). Only meaningful when <see cref="IsGif"/>.</summary>
    public int GifFps => _gifFpsCombo.SelectedIndex switch
    {
        0 => 30, 1 => 25, 2 => 20, 3 => 15, 5 => 10, 6 => 8, 7 => 5, _ => 12,
    };

    /// <summary>H.264 quality (0–100) mapped from the High/Medium/Low picker.</summary>
    public int VideoQuality => _qualityCombo.SelectedIndex switch
    {
        0 => 85,
        2 => 50,
        _ => 70,
    };

    protected override void OnKeyDown(WF.KeyEventArgs e)
    {
        if (e.KeyCode == WF.Keys.Escape)
        {
            Complete(WF.DialogResult.Cancel);
            return;
        }

        // Alt+Enter is the one-key path to a GIF: it switches the format picker over
        // (so the choice is visible for the frame before the dialog hides) and starts.
        if (e.KeyCode == WF.Keys.Enter && e.Alt)
        {
            SelectGifFormat();
            e.Handled = true;
            e.SuppressKeyPress = true;
            Complete(WF.DialogResult.OK);
            return;
        }

        base.OnKeyDown(e);
    }

    /// <summary>Switches the format picker to GIF. Internal so the Alt+Enter path is
    /// testable without a message loop.</summary>
    internal void SelectGifFormat()
    {
        if (_format.SelectedIndex != 1)
            _format.SelectedIndex = 1;
    }

    protected override void OnFormClosing(WF.FormClosingEventArgs e)
    {
        if (_completion is not null)
        {
            e.Cancel = true;
            Complete(WF.DialogResult.Cancel);
            return;
        }

        base.OnFormClosing(e);
    }

    private void Complete(WF.DialogResult result)
    {
        DialogResult = result;
        Hide();
        _completion?.TrySetResult(result);
        _completion = null;
    }

    private void ApplySettings(Settings settings)
    {
        _settings = settings;
        _aspect.SelectedIndex = 0;
        _format.SelectedIndex = 0;
        UpdatePixels();
        _audioCheck.Checked = settings.RecordAudio;
        _systemAudioCheck.Checked = settings.RecordSystemAudio;
        _cursorCheck.Checked = settings.CaptureCursor;
        _clickHighlightCheck.Checked = settings.ShowClickHighlights;
        _keystrokeCheck.Checked = settings.ShowKeystrokes;
        _countdownBox.Text = RecordingOptions.ClampCountdownSeconds(settings.RecordingCountdownSeconds).ToString();
        _webcamSizeBox.Text = RecordingOptions.ClampWebcamSizePercent(settings.WebcamOverlaySizePercent).ToString();
        _fpsCombo.SelectedIndex = settings.RecordingFps switch
        {
            >= 60 => 0,
            <= 15 => 2,
            _ => 1,
        };
        _gifFpsCombo.SelectedIndex = settings.GifFps switch
        {
            >= 30 => 0, >= 25 => 1, >= 20 => 2, >= 14 => 3,
            <= 5 => 7, <= 9 => 6, 10 => 5, _ => 4,
        };
        _qualityCombo.SelectedIndex = RecordingOptions.ClampVideoQuality(settings.RecordingVideoQuality) switch
        {
            >= 85 => 0,
            <= 50 => 2,
            _ => 1,
        };
        // The pickers open on whatever was chosen last, from Settings rather than a
        // process-local cache, so a device pick survives a restart.
        RestoreDeviceSelection(settings.RecordingMicrophoneDevice, settings.RecordingWebcamDevice);
        _webcamCombo.SelectedIndex = RecordingOptions.NormalizeWebcamPosition(settings.WebcamOverlayPosition) switch
        {
            "top-left" => 1,
            "top-right" => 2,
            "bottom-left" => 3,
            "bottom-right" => 4,
            "fullscreen" => 5,
            _ => 0,
        };
        UpdateMp4DependentState();
    }

    // Row predicates own which options apply (MP4 vs GIF, mic on, webcam on);
    // Reflow applies them and restacks in one pass.
    private void UpdateMp4DependentState() => Reflow();

    private WF.Label Label(
        string text,
        int x,
        int width,
        bool bold = false,
        float size = ThemePalette.TextBodyPt,
        SD.Color? color = null) =>
        new()
        {
            AutoSize = false,
            Font = ThemePalette.ScaledUiFont(size, _scale, bold ? SD.FontStyle.Bold : SD.FontStyle.Regular),
            ForeColor = color ?? MutedText,
            Location = new SD.Point(S(x), 0),
            // 12 pt Segoe UI Bold needs ~22 px of line box, so the title step gets its own
            // row height; the 22 px shared row clipped the descender in "Record screen".
            Size = new SD.Size(S(width), S(size >= ThemePalette.TextTitlePt ? 24 : 22)),
            Text = text,
        };

    private DarkDropDown Combo() =>
        new()
        {
            Scale = _scale,
            BackColor = Back,
            Location = new SD.Point(S(FieldX), 0),
            Size = new SD.Size(S(FieldWidth), S(26)),
        };

    private DarkNumberBox NumberBox(string text) =>
        new()
        {
            Scale = _scale,
            BackColor = Back,
            Location = new SD.Point(S(FieldX), 0),
            Size = new SD.Size(S(48), S(26)),
            Text = text,
        };

    private WF.CheckBox Check(string text, bool isChecked) =>
        new DarkCheckBox
        {
            Scale = _scale,
            Checked = isChecked,
            Location = new SD.Point(S(PadX), 0),
            Text = text,
        };

    private DarkButton ActionButton(string text, SD.Color fillColor) =>
        new()
        {
            Scale = _scale,
            BackColor = Back,
            FillColor = fillColor,
            Location = new SD.Point(0, 0),
            Size = new SD.Size(S(88), S(32)),
            Text = text,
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

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern bool ReleaseCapture();

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
    }
}
