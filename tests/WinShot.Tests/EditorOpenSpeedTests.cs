using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

[Collection(nameof(ReleasePublishCollection))]
public class EditorOpenSpeedTests(ITestOutputHelper output)
{
    [Fact]
    public async Task WarmEditorHasTheFullImageOnFrameOne()
    {
        // WPF permits one Application per process. Run on the same hidden desktop
        // in a fresh test host, independent of the other window tests.
        const string marker = "WINSHOT_EDITOR_SPEED";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(WarmEditorHasTheFullImageOnFrameOne)}",
                    "--Logger:console;verbosity=detailed" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            output.WriteLine(report);
            Assert.True(child.ExitCode == 0 && report.Contains("1920x1080 ctor"), report);
            return;
        }
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var previous = Motion.AnimationsEnabled;
            string? previousSettings = SettingsService.DirOverride;
            var testSettings = Directory.CreateTempSubdirectory("winshot-editor-speed-");
            try
            {
                SettingsService.DirOverride = testSettings.FullName;
                Motion.AnimationsEnabled = () => true;
                var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                var settings = new SettingsService();
                settings.Current.EditorZoomMode = "Fit";
                var history = new HistoryService(settings);
                var clock = Stopwatch.StartNew();
                EditorWindow.Prewarm(settings, history);
                Assert.Empty(app.Windows);
                VerifyStandby(app);
                output.WriteLine($"Prewarm including idle layout {clock.Elapsed.TotalMilliseconds:F2} ms");
                var targets = PresentationSource.CurrentSources.OfType<HwndSource>().ToArray();
                double MedianFirstFrame(int width, int height)
                {
                    // Each trial still checks the first frame's contents. Use the
                    // median for the timing gate because WPF Show can wait on Windows.
                    var samples = new double[3];
                    for (int i = 0; i < samples.Length; i++)
                    {
                        samples[i] = Measure(width, height, settings, history);
                        VerifyStandby(app);
                    }
                    Array.Sort(samples);
                    return samples[1];
                }

                var small = MedianFirstFrame(647, 278);
                var large = MedianFirstFrame(1920, 1080);
                var ultra = MedianFirstFrame(3840, 2160);
                Assert.True(small < 250 && large < 250 && ultra < 250,
                    $"Median first image took {small:F2} / {large:F2} / {ultra:F2} ms.");
                VerifyStandby(app);
                VerifyScrollingPreview(settings, history);
                Assert.Empty(app.Windows);
                VerifyStandby(app);
                Assert.Equal(targets, PresentationSource.CurrentSources.OfType<HwndSource>().ToArray());
                app.Shutdown();
                if (!app.Dispatcher.HasShutdownStarted) app.Dispatcher.InvokeShutdown();
                Assert.All(targets, target => Assert.True(target.IsDisposed));
            }
            catch (Exception ex) { failure = ex; }
            finally
            {
                Motion.AnimationsEnabled = previous;
                if (Application.Current is { Dispatcher.HasShutdownStarted: false } app) app.Shutdown();
                SettingsService.DirOverride = previousSettings;
                testSettings.Delete(recursive: true);
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    private static void VerifyStandby(Application app)
    {
        app.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
        var prepared = Assert.IsType<EditorWindow>(Assert.Single(app.Windows.Cast<Window>()));
        Assert.Equal(IntPtr.Zero, new WindowInteropHelper(prepared).Handle);
        Assert.Empty(prepared.BaseTiles.Children);
    }

    private static void VerifyScrollingPreview(SettingsService settings, HistoryService history)
    {
        using var source = new SD.Bitmap(320, 4100);
        var finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool postWorkStarted = false;
        var editor = EditorWindow.CreateForDirectCapture(source, settings, history, () =>
        {
            postWorkStarted = true;
            return finish.Task;
        });
        try
        {
            Assert.Empty(editor.BaseTiles.Children);
            editor.Show();
            var timeout = Stopwatch.StartNew();
            while (!postWorkStarted && timeout.Elapsed.TotalSeconds < 10)
                editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            Assert.True(postWorkStarted);
            Assert.True(editor.InitialPreviewReady.IsCompletedSuccessfully);
            Assert.False(editor.InitialCaptureReady.IsCompleted);
            Assert.Equal(4100, editor.BaseTiles.Children.Cast<Image>().Sum(i => ((BitmapSource)i.Source).PixelHeight));
            finish.SetResult();
            while (!editor.InitialCaptureReady.IsCompleted && timeout.Elapsed.TotalSeconds < 10)
                editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            Assert.True(editor.InitialCaptureReady.IsCompletedSuccessfully);
        }
        finally
        {
            finish.TrySetResult();
            editor.Close();
            Assert.Empty(editor.BaseTiles.Children);
            Assert.Throws<ArgumentException>(() => source.Width);
        }
    }

    private double Measure(int width, int height, SettingsService settings, HistoryService history)
    {
        using var source = new SD.Bitmap(width, height);
        using (var graphics = SD.Graphics.FromImage(source)) graphics.Clear(SD.Color.CornflowerBlue);
        var clock = Stopwatch.StartNew();
        var editor = EditorWindow.CreateForCapture(source, settings, history);
        double constructed = clock.Elapsed.TotalMilliseconds;
        var tiles = editor.BaseTiles;
        double frame = -1;
        bool previewReady = false;
        BitmapSource? firstImage = null;
        editor.ContentRendered += (_, _) =>
        {
            if (frame >= 0) return;
            frame = clock.Elapsed.TotalMilliseconds;
            previewReady = editor.InitialPreviewReady.IsCompletedSuccessfully;
            if (tiles.Children.Count == 1 && tiles.Children[0] is Image
                { IsVisible: true, ActualWidth: > 0, ActualHeight: > 0, Source: BitmapSource pixels })
                firstImage = pixels;
        };
        try
        {
            editor.GrowFrom(new SD.Rectangle(30, 30, 192, 120));
            editor.Show();
            double shown = clock.Elapsed.TotalMilliseconds;
            while ((frame < 0 || !editor.InitialPreviewReady.IsCompleted) && clock.Elapsed.TotalSeconds < 10)
                editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            double image = previewReady && firstImage != null ? frame : clock.Elapsed.TotalMilliseconds;
            output.WriteLine($"{width}x{height} ctor {constructed:F2}, Show {shown:F2}, frame {frame:F2}, image {image:F2} ms");
            Assert.True(frame >= 0);
            Assert.True(previewReady);
            Assert.True(editor.InitialCaptureReady.IsCompletedSuccessfully);
            Assert.NotNull(firstImage);
            Assert.Equal(width, firstImage.PixelWidth);
            Assert.Equal(height, firstImage.PixelHeight);
            var pixel = new byte[4];
            firstImage.CopyPixels(new Int32Rect(width / 2, height / 2, 1, 1), pixel, 4, 0);
            Assert.Equal(SD.Color.CornflowerBlue.ToArgb(), BitConverter.ToInt32(pixel));
            Assert.NotEqual(System.Windows.Input.Cursors.Wait, editor.Cursor);

            var viewport = (Grid)editor.FindName("Viewport");
            var band = (Border)editor.FindName("EditorGroupBar");
            ((Button)editor.FindName("DrawGroupBtn")).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            editor.UpdateLayout();
            Assert.True(band.IsVisible);
            double bottom = band.TranslatePoint(new Point(0, band.ActualHeight), viewport).Y;
            Assert.True(tiles.TranslatePoint(new Point(), viewport).Y > bottom);
            return image;
        }
        finally
        {
            editor.Close();
            Assert.Empty(tiles.Children);
            Assert.Throws<ArgumentException>(() => source.Width);
        }
    }
}
