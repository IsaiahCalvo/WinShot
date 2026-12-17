using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

public class SmartExpandingCanvasTests(ITestOutputHelper output)
{
    [Fact]
    public void LargeDesktopMatchesItsLightEdge()
    {
        using var bitmap = new SD.Bitmap(3840, 2160);
        using (var g = SD.Graphics.FromImage(bitmap)) g.Clear(SD.Color.LightBlue);
        for (int i = 0; i < 10; i++) EditorWindow.DetectCanvasFill(bitmap);
        double[] samples = new double[101];
        for (int i = 0; i < samples.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            Color result = EditorWindow.DetectCanvasFill(bitmap);
            samples[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
            Assert.Equal(Colors.LightBlue, result);
        }
        Array.Sort(samples);
        output.WriteLine($"4K edge scan median {samples[50]:F3} ms, p95 {samples[95]:F3} ms");
    }

    [Fact]
    public void DominantBinUsesExactMeanAndIgnoresMinorityEdges()
    {
        using var bitmap = new SD.Bitmap(100, 4);
        using (var g = SD.Graphics.FromImage(bitmap))
        {
            using var a = new SD.SolidBrush(SD.Color.FromArgb(28, 28, 32));
            using var b = new SD.SolidBrush(SD.Color.FromArgb(30, 30, 36));
            g.Clear(SD.Color.Yellow);
            g.FillRectangle(a, 0, 0, 40, 4);
            g.FillRectangle(b, 40, 0, 40, 4);
        }
        Assert.Equal(Color.FromRgb(29, 29, 34), EditorWindow.DetectCanvasFill(bitmap));
    }

    [Fact]
    public void PremultipliedEdgesRetainTheirFullColor()
    {
        using var bitmap = new SD.Bitmap(16, 16, SD.Imaging.PixelFormat.Format32bppPArgb);
        using (var g = SD.Graphics.FromImage(bitmap)) g.Clear(SD.Color.FromArgb(128, 255, 0, 255));
        Assert.Equal(Colors.Magenta, EditorWindow.DetectCanvasFill(bitmap));
    }

    [Fact]
    public void GradientFallsBackToMeanAndTransparencyThresholdIsStrict()
    {
        using var bitmap = new SD.Bitmap(10, 1);
        for (int i = 0; i < 10; ++i) bitmap.SetPixel(i, 0, SD.Color.FromArgb(20 * i, 100, 180));
        Assert.Equal(Color.FromRgb(90, 100, 180), EditorWindow.DetectCanvasFill(bitmap));
        for (int i = 0; i < 3; ++i) bitmap.SetPixel(i, 0, SD.Color.FromArgb(127, 1, 2, 3));
        Assert.Equal(Color.FromRgb(120, 100, 180), EditorWindow.DetectCanvasFill(bitmap));
        bitmap.SetPixel(3, 0, SD.Color.Transparent);
        Assert.Equal(0, EditorWindow.DetectCanvasFill(bitmap).A);
    }

    [Fact]
    public async Task LiveCanvasPickerAndPngOutputsAgree()
    {
        // WPF allows one Application per process. Inherit the runner's hidden desktop.
        const string marker = "WINSHOT_CANVAS_FILL_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(LiveCanvasPickerAndPngOutputsAgree)}" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            Assert.True(child.ExitCode == 0 && report.Contains("Passed"), report);
            return;
        }

        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(app.Dispatcher));
                ThemeResources.EnsureLoaded();
                Motion.AnimationsEnabled = () => false;
                CheckEditor(SD.Color.FromArgb(30, 31, 34), switchModes: true);
                CheckEditor(SD.Color.White);
                CheckEditor(SD.Color.Transparent);
                app.Shutdown();
                done.SetResult();
            }
            catch (Exception ex) { done.SetException(ex); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await done.Task;
    }

    private static void CheckEditor(SD.Color edge, bool switchModes = false)
    {
        var settings = new SettingsService();
        var source = new SD.Bitmap(160, 100);
        using (var g = SD.Graphics.FromImage(source))
        {
            g.Clear(edge);
            g.FillRectangle(SD.Brushes.Magenta, 5, 5, 150, 90);
        }
        var editor = new EditorWindow(source, settings, new HistoryService(settings)) { ShowInTaskbar = false };
        try
        {
            editor.Show();
            editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            var chip = (Button)editor.FindName("CanvasFillChip");
            var canvas = (Canvas)editor.FindName("AnnotationCanvas");
            var padding = (Border)editor.FindName("CanvasPadding");
            var host = (Grid)editor.FindName("CanvasHost");
            const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
            object? Invoke(string name) => typeof(EditorWindow).GetMethod(name, flags)!.Invoke(editor, null);
            Assert.Equal(Visibility.Collapsed, chip.Visibility);
            var mark = new System.Windows.Shapes.Rectangle { Width = 180, Height = 120, Stroke = Brushes.Red };
            Canvas.SetLeft(mark, -10);
            Canvas.SetTop(mark, -10);
            canvas.Children.Add(mark);
            Invoke("RefreshCanvasBounds");
            editor.UpdateLayout();
            Assert.True(chip.IsVisible);
            var pin = (Button)editor.FindName("BtnPin");
            double Center(FrameworkElement el) => el.TranslatePoint(new Point(0, el.ActualHeight / 2), editor).Y;
            Assert.InRange(Math.Abs(Center(pin) - Center(chip)), 0, 0.5);
            Assert.InRange(Math.Abs(Center(pin) - Center((FrameworkElement)editor.FindName("CanvasFillSwatch"))), 0, 0.5);

            void Verify(SD.Color expected)
            {
                Invoke("RefreshCanvasBounds");
                var region = (Rect)typeof(EditorWindow).GetField("_canvasBounds", flags)!.GetValue(editor)!;
                int x = -(int)region.X, y = -(int)region.Y;
                void Check(SD.Bitmap image)
                {
                    foreach (var (px, py) in new[] { (0, y+50), (x+80, 0), (image.Width-1, y+50),
                        (x+80, image.Height-1), (x-1, y+50), (x+160, y+50), (x+80, y-1), (x+80, y+100) })
                    {
                        var actual = image.GetPixel(px, py);
                        if (expected.A == 0) Assert.Equal(0, actual.A);
                        else Assert.True(expected.ToArgb() == actual.ToArgb(), $"At {px},{py}: expected {expected}, saw {actual}");
                    }
                    Assert.Equal(SD.Color.Magenta.ToArgb(), image.GetPixel(x+80, y+50).ToArgb());
                    Assert.Equal(edge.A, image.GetPixel(x, y+50).A);
                }
                editor.UpdateLayout();
                using var live = BitmapEffects.RenderVisual(host, region);
                if (expected.A == 0)
                {
                    Assert.IsType<DrawingBrush>(padding.Background);
                    Assert.NotEqual(live.GetPixel(1, 1), live.GetPixel(5, 1));
                }
                else Check(live);
                using var flat = (SD.Bitmap)Invoke("Flatten")!;
                Check(flat);
                string path = Path.Combine(AppContext.BaseDirectory, $"fill-{Guid.NewGuid():N}.png");
                try
                {
                    ImageSaver.Save(flat, path);
                    using var saved = new SD.Bitmap(path);
                    Check(saved);
                }
                finally { File.Delete(path); }
                using var payload = CaptureService.CreateNativeImageClipboardPayloadForTest(flat, includePng: true);
                using var stream = new MemoryStream(payload.CopyPngBytesForTest());
                using var copied = new SD.Bitmap(stream);
                Check(copied);
            }
            Verify(edge);
            if (switchModes)
            {
                void Pick(string label, SD.Color color)
                {
                    chip.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    var popup = (Popup)typeof(EditorWindow).GetField("_canvasFillPopup", flags)!.GetValue(editor)!;
                    Assert.True(popup.IsOpen);
                    var rows = (StackPanel)((Border)popup.Child).Child;
                    var custom = rows.Children.OfType<DockPanel>().Single();
                    custom.Children.OfType<TextBox>().Single().Text = "#36789A";
                    var button = rows.Children.OfType<Button>().Concat(custom.Children.OfType<Button>())
                        .Single(b => AutomationProperties.GetName(b) == label);
                    button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    Assert.False(popup.IsOpen);
                    Verify(color);
                }
                Pick("Transparent", SD.Color.Transparent);
                Pick("White", SD.Color.White);
                Pick("Dark", SD.Color.FromArgb(24, 26, 32));
                Pick("Custom", SD.Color.FromArgb(0x36, 0x78, 0x9A));
                Pick("Auto (Match edge)", edge);
                var points = new List<Point> { new(-8, 25), new(30, 25) };
                Color yellow = AnnotationStyle.HighlighterColor;
                var ink = AnnotationFactory.CreateInk(points, yellow, 6, highlighter: true);
                ink.Tag = AnnotationData.ForStroke(AnnotationData.TypeHighlighter, points, yellow, 6);
                canvas.Children.Add(ink);
                Pick("Dark", SD.Color.FromArgb(24, 26, 32));
                Pick("Transparent", SD.Color.Transparent);
                using (var highlighted = (SD.Bitmap)Invoke("Flatten")!)
                    Assert.InRange(highlighted.GetPixel(-(int)Canvas.GetLeft(padding) - 4,
                        -(int)Canvas.GetTop(padding) + 25).A, 1, 254);
                Pick("Auto (Match edge)", edge);
                canvas.Children.Remove(ink);

                using var added = new SD.Bitmap(160, 480);
                using (var g = SD.Graphics.FromImage(added)) g.Clear(SD.Color.Teal);
                var replace = (Task)typeof(EditorWindow).GetMethod("AppendCaptureBelowAsync", flags)!
                    .Invoke(editor, new object[] { added })!;
                while (!replace.IsCompleted) editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                replace.GetAwaiter().GetResult();
                using var after = (SD.Bitmap)Invoke("Flatten")!;
                Assert.Equal(SD.Color.Teal.ToArgb(), after.GetPixel(0, 0).ToArgb());
            }
            canvas.Children.Clear();
            Invoke("RefreshCanvasBounds");
            Assert.Equal(Visibility.Collapsed, chip.Visibility);
        }
        finally { editor.Close(); }
    }
}
