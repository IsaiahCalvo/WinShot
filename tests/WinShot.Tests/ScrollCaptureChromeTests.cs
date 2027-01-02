using System.Reflection;
using WinShot.Core;
using WinShot.Scrolling;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public class ScrollCaptureChromeTests
{
    [Fact]
    public void KeyboardActions_CompletePrimaryFlowWithoutFormActivation()
    {
        using var controls = new ScrollControlsBar(new SD.Rectangle(10, 10, 900, 600));
        int starts = 0, done = 0, cancelled = 0, autoChanges = 0;
        controls.StartRequested += () => starts++;
        controls.DoneRequested += () => done++;
        controls.CancelRequested += () => cancelled++;
        controls.AutoScrollToggled += _ => autoChanges++;

        controls.PerformAction(ScrollChromeAction.Start);
        controls.PerformAction(ScrollChromeAction.Done);
        controls.PerformAction(ScrollChromeAction.ToggleAuto);
        controls.PerformAction(ScrollChromeAction.Cancel);

        Assert.Equal(1, starts);
        Assert.Equal(1, done);
        Assert.Equal(1, autoChanges);
        Assert.Equal(1, cancelled);

        var createParams = (WF.CreateParams)typeof(WF.Control)
            .GetProperty("CreateParams", BindingFlags.Instance | BindingFlags.NonPublic)!
            .GetValue(controls)!;
        Assert.NotEqual(0, createParams.ExStyle & CaptureExclusion.WS_EX_NOACTIVATE);
    }

    [Theory]
    [InlineData(ScrollKeyboardShortcuts.Start)]
    [InlineData(ScrollKeyboardShortcuts.ToggleAuto)]
    [InlineData(ScrollKeyboardShortcuts.Done)]
    [InlineData(ScrollKeyboardShortcuts.Cancel)]
    public void ScopedKeyboardShortcut_IsAValidGlobalGesture(string gesture)
        => Assert.True(HotkeyManager.TryParseGesture(gesture, out _, out _));

    [Fact]
    public void PrimaryControls_HaveAccessibleNamesAndHelp()
    {
        using var controls = new ScrollControlsBar(new SD.Rectangle(10, 10, 900, 600));
        foreach (string name in new[]
        {
            "ScrollCaptureStart", "ScrollCaptureAuto", "ScrollCaptureDone", "ScrollCaptureCancel",
        })
        {
            var control = Assert.Single(controls.Controls.Find(name, searchAllChildren: true));
            Assert.False(string.IsNullOrWhiteSpace(control.AccessibleName));
            Assert.False(string.IsNullOrWhiteSpace(control.AccessibleDescription));
        }

        var status = Assert.Single(controls.Controls.Find("ScrollCaptureStatus", searchAllChildren: true));
        Assert.Equal(WF.AccessibleRole.StaticText, status.AccessibleRole);
        Assert.False(string.IsNullOrWhiteSpace(status.AccessibleName));
    }

    /// <summary>
    /// MouseDownBackColor was set to the hover colour, so holding any of the four buttons down
    /// was pixel-identical to pointing at it and the bar's commit actions — two of them the
    /// accent affirmatives — acknowledged nothing at all on click. The press step comes from
    /// the same function DarkButton paints with, so the bar presses the direction every other
    /// WinForms surface does: neutrals darken past their hover lift, the accent dips to
    /// AccentPressed rather than lightening its white label out.
    /// </summary>
    [Fact]
    public void PrimaryControls_PressToSomethingOtherThanTheirHover()
    {
        using var controls = new ScrollControlsBar(new SD.Rectangle(10, 10, 900, 600));
        foreach (string name in new[]
        {
            "ScrollCaptureStart", "ScrollCaptureAuto", "ScrollCaptureDone", "ScrollCaptureCancel",
        })
        {
            // A DarkButton, not a WF.Button: Flat cannot round a corner, so these four used to
            // be the only hard-edged rectangles in an app of 6 px rounded ones, and the ladder
            // below was three hand-passed colours instead of one function.
            var b = Assert.IsType<DarkButton>(
                Assert.Single(controls.Controls.Find(name, searchAllChildren: true)));
            SD.Color over = DarkControlPalette.StateFill(b.FillColor, 1d, 0d);
            SD.Color down = DarkControlPalette.StateFill(b.FillColor, 1d, 1d);

            Assert.True(over.ToArgb() != down.ToArgb(), $"{name} presses to its own hover colour");
            // Press darkens, whichever track the button is on.
            Assert.True(
                Luminance(down) < Luminance(over),
                $"{name} lightens on press ({down}) instead of darkening from hover ({over})");
        }

        var start = Assert.IsType<DarkButton>(
            Assert.Single(controls.Controls.Find("ScrollCaptureStart", searchAllChildren: true)));
        Assert.Equal(ThemePalette.AccentPressed, DarkControlPalette.StateFill(start.FillColor, 1d, 1d));
    }

    private static double Luminance(SD.Color c) => (0.2126d * c.R) + (0.7152d * c.G) + (0.0722d * c.B);

    /// <summary>
    /// AutoScaleMode.Dpi only reacts to DPI *changes*, so a window born on a 150% monitor
    /// never scales at all: the layout stays at 96-dpi metrics while the point-sized fonts
    /// render at the real DPI, and the status label clips. Both scroll surfaces scale
    /// manually now, like every other WinForms surface in the app.
    /// </summary>
    [Fact]
    public void ScrollChrome_ScalesManually_NotWithAutoScaleModeDpi()
    {
        using var controls = new ScrollControlsBar(new SD.Rectangle(10, 10, 900, 600));
        using var preview = new ScrollPreviewPanel(new SD.Rectangle(10, 10, 900, 600));

        Assert.Equal(WF.AutoScaleMode.None, controls.AutoScaleMode);
        Assert.Equal(WF.AutoScaleMode.None, preview.AutoScaleMode);
    }

    [Fact]
    public void PreCaptureBar_OffersAutoScrollAndGrowsIntoTheCaptureControls()
    {
        Assert.Equal(0, Motion.Holders);
        using var controls = new ScrollControlsBar(new SD.Rectangle(200, 200, 900, 600));
        controls.StartPosition = WF.FormStartPosition.Manual;
        controls.Location = new SD.Point(-20_000, -20_000);
        controls.Show();
        controls.Location = new SD.Point(-20_000, -20_000);
        WF.Application.DoEvents();

        var status = Assert.Single(controls.Controls.Find("ScrollCaptureStatus", true));
        var auto = Assert.Single(controls.Controls.Find("ScrollCaptureAuto", true));
        var start = Assert.Single(controls.Controls.Find("ScrollCaptureStart", true));
        Assert.False(status.Visible);
        Assert.True(auto.Visible);
        Assert.True(start.Visible);
        int capsuleWidth = controls.Width;

        controls.PerformAction(ScrollChromeAction.Start);
        PumpUntil(() => Motion.Holders == 0);

        Assert.True(status.Visible);
        Assert.True(auto.Visible);
        Assert.False(start.Visible);
        Assert.True(controls.Width > capsuleWidth,
            $"the bar should grow past the capsule ({capsuleWidth}px), got {controls.Width}px");
        Assert.Equal(0, Motion.Holders);
        controls.Hide();
    }

    [Fact]
    public void ScrollingControlsKeepCancelInsideTheBarAtTheWidestLabels()
    {
        using var bar = new ScrollControlsBar(new SD.Rectangle(10, 10, 900, 600));
        bar.Show();
        bar.StartAutomatically(false);
        bar.Session.Detected = ScrollHeading.Right;
        bar.SetStatus("Right  ·  2800 × 600 px");
        bar.PerformAction(ScrollChromeAction.Pause);
        Assert.Empty(bar.Controls.Find("ScrollCaptureSpeed", true));
        foreach (var direction in new[] { "Down", "Up", "Right", "Left" })
            Assert.True(Assert.Single(bar.Controls.Find("ScrollCapture" + direction, true)).Visible);
        PumpUntil(() => Motion.Holders == 0);
        var cancel = Assert.Single(bar.Controls.Find("ScrollCaptureCancel", true));
        Assert.True(cancel.Right <= cancel.Parent!.ClientSize.Width,
            $"Cancel ends at {cancel.Right} in {cancel.Parent.ClientSize.Width} px, bar width {bar.Width}, " +
            $"monitor {WF.Screen.FromControl(bar).Bounds.Width}");
        Assert.True(WF.Screen.FromControl(bar).Bounds.Contains(bar.Bounds));
    }

    /// <summary>Closing the bar mid-reveal must not strand the timer-resolution hold.</summary>
    [Fact]
    public void ClosingTheBarMidReveal_ReleasesTheMotionHold()
    {
        Assert.Equal(0, Motion.Holders);
        var controls = new ScrollControlsBar(new SD.Rectangle(200, 200, 900, 600));
        controls.StartPosition = WF.FormStartPosition.Manual;
        controls.Location = new SD.Point(-20_000, -20_000);
        controls.Show();
        WF.Application.DoEvents();

        controls.PerformAction(ScrollChromeAction.Start);
        controls.Close();
        controls.Dispose();
        PumpUntil(() => Motion.Holders == 0);

        Assert.Equal(0, Motion.Holders);
    }

    /// <summary>
    /// All three scroll surfaces are layered windows, and each one ramps its alpha on show
    /// and on hide. The ramp must always finish -- an in-flight tween holds the process-wide
    /// high-resolution timer -- and the fade-out task must complete even for a window that
    /// was never shown, or the teardown in ScrollingStatusWindow would hang on it.
    /// </summary>
    [Fact]
    public void EveryScrollSurface_FadesInAndOutAndReleasesTheMotionHold()
    {
        Assert.Equal(0, Motion.Holders);
        var region = new SD.Rectangle(300, 300, 700, 500);

        using (var overlay = new ScrollDimOverlay(region))
        using (var preview = new ScrollPreviewPanel(region))
        using (var controls = new ScrollControlsBar(region))
        {
            // Never shown: the fade-out still completes rather than waiting on a tween
            // that will never tick.
            Assert.True(Task.WhenAll(controls.FadeOutAsync(), preview.FadeOutAsync(), overlay.FadeOutAsync())
                .Wait(TimeSpan.FromSeconds(2)));
        }

        Assert.Equal(0, Motion.Holders);

        using (var preview = new ScrollPreviewPanel(region))
        {
            preview.StartPosition = WF.FormStartPosition.Manual;
            preview.Location = new SD.Point(-20_000, -20_000);
            preview.Show();
            preview.Location = new SD.Point(-20_000, -20_000);
            PumpUntil(() => Motion.Holders == 0);
            Assert.Equal(0, Motion.Holders);

            Task fadeOut = preview.FadeOutAsync();
            PumpUntil(() => fadeOut.IsCompleted);
            Assert.True(fadeOut.IsCompleted);
            preview.Hide();
        }

        PumpUntil(() => Motion.Holders == 0);
        Assert.Equal(0, Motion.Holders);
    }

    [Fact]
    public void PreviewCoalescesBurstWhileUiThreadIsBusy()
    {
        using var preview = new ScrollPreviewPanel(new SD.Rectangle(10, 10, 800, 500));
        preview.Show();
        var picture = Assert.IsType<WF.PictureBox>(Assert.Single(preview.Controls.Find("ScrollCapturePreview", true)));
        for (int frame = 0; frame < 240; frame++)
        {
            var image = new SD.Bitmap(24, 24);
            image.SetPixel(0, 0, SD.Color.FromArgb(frame, 10, 20));
            preview.QueueImage(image);
        }
        WF.Application.DoEvents();
        Assert.Equal(239, Assert.IsType<SD.Bitmap>(picture.Image).GetPixel(0, 0).R);
        preview.Close();
        PumpUntil(() => Motion.Holders == 0);
    }

    [Fact]
    public void PreviewRefreshAndClearedHintsKeepTheLatestDirection()
    {
        var region = new SD.Rectangle(100, 100, 600, 400);
        using var bar = new ScrollControlsBar(region);
        using var preview = new ScrollPreviewPanel(region);
        bar.SetHint(ScrollHint.MoveCursorHere);
        preview.SetHint(ScrollHint.MoveCursorHere);
        const string status = "Left  ·  900 × 400 px";
        bar.SetStatus(status);
        preview.SetCaption(status);
        preview.SetHint(ScrollHint.None);
        bar.SetHint(ScrollHint.None);
        preview.SetImage(new SD.Bitmap(80, 40));
        Assert.Equal(status, Assert.Single(bar.Controls.Find("ScrollCaptureStatus", true)).Text);
        Assert.Equal(status, Assert.Single(preview.Controls.Find("ScrollPreviewStatus", true)).Text);
    }

    private static void PumpUntil(Func<bool> condition, int ms = 5000)
    {
        var clock = System.Diagnostics.Stopwatch.StartNew();
        while (!condition() && clock.ElapsedMilliseconds < ms)
        {
            WF.Application.DoEvents();
            Thread.Sleep(1);
        }
    }

    [Theory]
    [InlineData(1.00, 250, 24, 40)]
    [InlineData(1.25, 312, 30, 50)]   // Math.Round is to-even: 312.5 lands on 312
    [InlineData(1.50, 375, 36, 60)]
    [InlineData(2.00, 500, 48, 80)]
    public void ManualDpiScaling_GrowsTheStatusLabelAndTheButtonFloor(
        double scale, int status, int statusHeight, int buttonFloor)
    {
        Assert.Equal(status, WinShot.Recording.RecordingMonitorDpi.Px(250, scale));
        Assert.Equal(statusHeight, WinShot.Recording.RecordingMonitorDpi.Px(24, scale));
        Assert.Equal(buttonFloor, WinShot.Recording.RecordingMonitorDpi.Px(40, scale));
    }
}
