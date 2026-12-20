using System.Runtime.ExceptionServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Overlay;
using WinShot.Recording;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;
using W = System.Windows;

namespace WinShot.Tests;

public class MultiMonitorPlacementTests
{
    private static readonly MonitorPlacement Primary = new(new(0, 0, 1920, 1040), 1);
    private static readonly MonitorPlacement Left = new(new(-1920, 40, 1920, 1040), 1.25);
    private static readonly MonitorPlacement Above = new(new(120, -1440, 2560, 1380), 1.5);

    private static void AssertCentered(SD.Rectangle area, SD.Rectangle bounds)
    {
        Assert.True(area.Contains(bounds));
        Assert.InRange((area.Right - bounds.Right) - (bounds.Left - area.Left), 0, 1);
        Assert.InRange((area.Bottom - bounds.Bottom) - (bounds.Top - area.Top), 0, 1);
    }

    [Theory]
    [InlineData(0, 0, 1920, 1040, 100)]
    [InlineData(-1920, 40, 1920, 1040, 125)]
    [InlineData(120, -1440, 2560, 1380, 150)]
    [InlineData(-240, -100, 200, 90, 150)]
    [InlineData(-303, -940, 303, 901, 125)]
    public void ColorResultsCenterInPickedWorkArea(int x, int y, int w, int h, int scale)
    {
        var area = new SD.Rectangle(x, y, w, h);
        var size = new SD.Size(440 * scale / 100, 250 * scale / 100);
        var result = ScreenColorResultsWindow.Place(area, size);
        Assert.Equal(new SD.Size(Math.Min(w, size.Width), Math.Min(h, size.Height)), result.Size);
        AssertCentered(area, result);
    }

    [Fact]
    public void PrewarmedColorWindowMovesWhileParkedAndRebuildsAtNewDpi() => RunSta(() =>
    {
        static ScreenColorResultsWindow Get(ScreenColorResultsWindow? old, MonitorPlacement target) =>
            ScreenColorResultsWindow.Acquire(old, target, () => { }, () => { });

        using var warm = Get(null, Primary);
        warm.Prepare();
        warm.Display(SD.Color.Blue, [SD.Color.Blue]);
        warm.PresentOn(Primary.WorkingArea);
        AssertCentered(Primary.WorkingArea, warm.Bounds);
        warm.HideResults();
        var sameDpi = Left with { Scale = Primary.Scale };
        Assert.Same(warm, Get(warm, sameDpi));
        warm.PresentOn(sameDpi.WorkingArea);
        AssertCentered(sameDpi.WorkingArea, warm.Bounds);
        warm.HideResults();

        using var scaled = Get(warm, Above);
        Assert.True(warm.IsDisposed);
        scaled.Display(SD.Color.Green, [SD.Color.Green]);
        scaled.PresentOn(Above.WorkingArea);
        Assert.Equal(660, scaled.ClientSize.Width);
        AssertCentered(Above.WorkingArea, scaled.Bounds);
        scaled.HideResults();
        using var back = Get(scaled, Left);
        Assert.True(scaled.IsDisposed);
        back.PresentOn(Left.WorkingArea);
        Assert.Equal(550, back.ClientSize.Width);
        AssertCentered(Left.WorkingArea, back.Bounds);
    });

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ExplicitScreenshotAndRecordingTargetsRespectPreference(bool follow) => RunSta(() =>
    {
        var settings = new SettingsService();
        settings.Current.OverlayMoveToActiveScreen = follow;
        var area = Left.WorkingArea;
        var expected = follow ? area : WF.Screen.PrimaryScreen!.WorkingArea;
        using var screenshot = new FastQuickActionsWindow(new SD.Bitmap(100, 70), settings,
            targetWorkingArea: area);
        using var media = FastQuickActionsWindow.CreateForMediaFile("capture.mp4", new SD.Bitmap(100, 70),
            settings, canEdit: true, targetWorkingArea: area);
        using var deferred = FastQuickActionsWindow.CreateWithDeferredImageRelease(new SD.Bitmap(100, 70),
            settings, Task.FromResult<string?>(null), Task.CompletedTask, targetWorkingArea: area);
        foreach (var card in new[] { screenshot, media, deferred })
            Assert.True(expected.Contains(card.Bounds), $"{card.Bounds} outside {expected}");
    });

    [Fact]
    public void PrewarmedScreenshotTakesTheNewCaptureTarget() => RunSta(() =>
    {
        var settings = new SettingsService();
        settings.Current.OverlayMoveToActiveScreen = true;
        var dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        try
        {
            FastQuickActionsWindow.Warm(settings);
            using var card = FastQuickActionsWindow.CreateWithDeferredImageRelease(
                new SD.Bitmap(300, 200), settings, Task.FromResult<string?>(null), Task.CompletedTask,
                targetWorkingArea: Above.WorkingArea);
            card.Show();
            Settle();
            Assert.True(Above.WorkingArea.Contains(card.Bounds));
        }
        finally { dispatcher.InvokeShutdown(); }
    });

    [Fact]
    public void BirthProviderHasPriorityEvenOverExplicitTarget() => RunSta(() =>
    {
        var old = FastQuickActionsWindow.BirthWorkingAreaProvider;
        try
        {
            FastQuickActionsWindow.BirthWorkingAreaProvider = () => Above.WorkingArea;
            using var card = new FastQuickActionsWindow(new SD.Bitmap(120, 90), new SettingsService(),
                targetWorkingArea: Left.WorkingArea);
            Assert.True(Above.WorkingArea.Contains(card.Bounds));
        }
        finally { FastQuickActionsWindow.BirthWorkingAreaProvider = old; }
    });

    [Fact]
    public void ScreenshotAndRecordingStackWhileColorResultsStayCentered() => RunSta(() =>
    {
        var settings = new SettingsService();
        settings.Current.OverlayMoveToActiveScreen = true;
        settings.Current.OverlayPosition = "bottom-right";
        var area = Left.WorkingArea;
        using var shot = new FastQuickActionsWindow(new SD.Bitmap(240, 140), settings, targetWorkingArea: area);
        shot.Show();
        Settle();
        using var media = FastQuickActionsWindow.CreateForMediaFile("capture.gif", new SD.Bitmap(240, 140),
            settings, canEdit: true, targetWorkingArea: area);
        media.Show();
        Settle();
        Assert.True(area.Contains(shot.Bounds));
        Assert.True(area.Contains(media.Bounds));
        Assert.True(media.Bottom < shot.Top);
        Assert.True(FastQuickActionsWindow.StackBounds(Above.WorkingArea).IsEmpty);
        using var color = ScreenColorResultsWindow.Acquire(null, Left, () => { }, () => { });
        color.PresentOn(area);
        AssertCentered(area, color.Bounds);
    });

    [Theory]
    [InlineData(760, 600)] // Video editor
    [InlineData(700, 560)] // GIF editor
    [InlineData(660, 720)] // Settings
    [InlineData(420, 180)] // Unowned message
    [InlineData(900, 720)] // History
    public void WpfWindowsCenterInPhysicalPixelsAndFitSmallScreens(int width, int height)
    {
        foreach (var target in new[] { Primary, Left, Above, new MonitorPlacement(new(-840, -600, 800, 540), 1.5) })
        {
            var area = target.WorkingArea;
            var rect = target.Center(new W.Size(width, height));
            Assert.True(area.Contains(rect));
            Assert.Equal(Math.Min(area.Width, (int)(width * target.Scale)), rect.Width);
            Assert.Equal(Math.Min(area.Height, (int)(height * target.Scale)), rect.Height);
            Assert.InRange((area.Right - rect.Right) - (rect.Left - area.Left), 0, 1);
            Assert.InRange((area.Bottom - rect.Bottom) - (rect.Top - area.Top), 0, 1);
        }
    }

    [Fact]
    public Task NativeWpfPlacementPreservesNegativeOriginAndTargetDpi() =>
        IsolatedWpfTest.RunAsync<MultiMonitorPlacementTests>(() =>
        {
            RunSta(CheckNativeWpfPlacement);
            return Task.CompletedTask;
        });

    private static void CheckNativeWpfPlacement()
    {
        var window = new W.Window { Width = 760, Height = 600, ShowInTaskbar = false };
        Above.CenterOnOpen(window);
        try
        {
            window.Show();
            window.UpdateLayout();
            var hwnd = new System.Windows.Interop.WindowInteropHelper(window).Handle;
            Assert.True(GetWindowRect(hwnd, out var rect));
            Assert.Equal(Above.Center(new W.Size(760, 600)), SD.Rectangle.FromLTRB(
                rect.Left, rect.Top, rect.Right, rect.Bottom));
        }
        finally { window.Close(); }
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    private struct NativeRect { public int Left, Top, Right, Bottom; }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hwnd, out NativeRect bounds);

    [Fact]
    public void RecordingOptionsDisplayPickerAndSelfTimerUseManualPixelCentering() => RunSta(() =>
    {
        using var timer = new FastSelfTimerWindow(5);
        using var options = new FastRecordingOptionsDialog(new Settings());
        using var displays = new FastDisplayPickerDialog(false);
        foreach (var form in new WF.Form[] { timer, options, displays })
        {
            Assert.Equal(WF.FormStartPosition.Manual, form.StartPosition);
            var size = form.AutoSize ? form.PreferredSize : form.Size;
            Assert.Equal(MonitorPlacement.Active().CenterPixels(size), form.Location);
            foreach (var target in new[] { Left, Above })
            {
                var area = target.WorkingArea;
                var point = target.CenterPixels(size);
                Assert.Equal(area.Left + (area.Width - size.Width) / 2, point.X);
                Assert.Equal(area.Top + (area.Height - size.Height) / 2, point.Y);
            }
        }
    });

    private static void Settle()
    {
        var started = System.Diagnostics.Stopwatch.StartNew();
        do
        {
            WF.Application.DoEvents();
            Thread.Sleep(5);
        } while (Motion.Holders > 0 && started.ElapsedMilliseconds < 4000);
    }

    private static void RunSta(Action action)
    {
        ExceptionDispatchInfo? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception ex) { failure = ExceptionDispatchInfo.Capture(ex); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        failure?.Throw();
    }
}
