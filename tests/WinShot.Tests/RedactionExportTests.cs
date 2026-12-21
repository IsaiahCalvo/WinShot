using System.Diagnostics;
using System.IO;
using System.Runtime.ExceptionServices;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

public class RedactionExportTests
{
    [Fact]
    public async Task BlackoutMakesExportIndependentOfCoveredText()
    {
        // A WPF Application and its resources belong to a single test process.
        const string marker = "WINSHOT_REDACTION_EXPORT_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(BlackoutMakesExportIndependentOfCoveredText)}" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            Assert.True(child.ExitCode == 0 && report.Contains("Passed:"), report);
            return;
        }

        new VisibleDesktopGuardTests().TestsMustNotRunOnTheVisibleDesktop();
        var temp = Directory.CreateTempSubdirectory("winshot-redacted-export-");
        var oldSettings = SettingsService.DirOverride;
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            try
            {
                SettingsService.DirOverride = temp.FullName;
                var settings = new SettingsService();
                var history = new HistoryService(settings);
                using var first = Flatten("Secret A", settings, history);
                using var second = Flatten("Hidden B", settings, history);
                Assert.Empty(first.PropertyItems);
                Assert.Empty(second.PropertyItems);
                Assert.Equal(new SD.Size(240, 120), first.Size);
                for (int y = 0; y < 120; y++)
                for (int x = 0; x < 240; x++)
                {
                    int expected = x >= 32 && x < 200 && y >= 32 && y < 88
                        ? SD.Color.Black.ToArgb() : SD.Color.White.ToArgb();
                    int a = first.GetPixel(x, y).ToArgb(), b = second.GetPixel(x, y).ToArgb();
                    Assert.True(a == expected && b == expected,
                        $"Pixel ({x}, {y}): expected {expected:X8}, got {a:X8} and {b:X8}.");
                }

                foreach (string extension in new[] { "png", "jpg", "webp" })
                {
                    string a = Path.Combine(temp.FullName, $"a.{extension}");
                    string b = Path.Combine(temp.FullName, $"b.{extension}");
                    ImageSaver.Save(first, a);
                    ImageSaver.Save(second, b);
                    Assert.Equal(File.ReadAllBytes(a), File.ReadAllBytes(b));
                    if (extension == "webp")
                    {
                        using var stream = File.OpenRead(a);
                        var pixels = Assert.IsAssignableFrom<BitmapSource>(LosslessWebp.TryRead(stream));
                        var pixel = new byte[4];
                        pixels.CopyPixels(new Int32Rect(80, 48, 1, 1), pixel, 4, 0);
                        Assert.Equal(new byte[] { 0, 0, 0, 255 }, pixel);
                    }
                    else
                    {
                        using var decoded = new SD.Bitmap(a);
                        Assert.Equal(SD.Color.Black.ToArgb(), decoded.GetPixel(80, 48).ToArgb());
                        Assert.DoesNotContain(decoded.PropertyItems, item =>
                            item.Id is 0x010e or 0x013b or 0x8298 or 0x8769 or 0x8825 or 0x501b);
                    }
                }

                using var clipboardA = CaptureService.CreateNativeImageClipboardPayloadForTest(first);
                using var clipboardB = CaptureService.CreateNativeImageClipboardPayloadForTest(second);
                Assert.Equal(clipboardA.CopyDibBytesForTest(), clipboardB.CopyDibBytesForTest());
                Assert.Equal(clipboardA.CopyPngBytesForTest(), clipboardB.CopyPngBytesForTest());
                ShottrConcealEraseTests.VerifyEditorHistoryAndSanitizedExport(settings, history);
            }
            catch (Exception ex) { failure = ex; }
            finally { app.Shutdown(); }
        });
        try
        {
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
            if (failure is not null) ExceptionDispatchInfo.Capture(failure).Throw();
        }
        finally
        {
            SettingsService.DirOverride = oldSettings;
            temp.Delete(recursive: true);
        }
    }

    private static SD.Bitmap Flatten(string secret, SettingsService settings, HistoryService history)
    {
        using var drawn = new SD.Bitmap(240, 120);
        using (var graphics = SD.Graphics.FromImage(drawn))
        using (var font = new SD.Font("Arial", 14))
        {
            graphics.Clear(SD.Color.White);
            graphics.DrawString(secret, font, SD.Brushes.Black, 41, 39);
        }
        // Round-trip a lossless source with a private image description. This
        // exercises the same import case as a screenshot with attached metadata.
        var metadata = new BitmapMetadata("tiff");
        metadata.SetQuery("/ifd/{ushort=270}", secret);
        var encoder = new TiffBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(CaptureService.ToBitmapSource(drawn), null, metadata, null));
        using var encoded = new MemoryStream();
        encoder.Save(encoded);
        encoded.Position = 0;
        var source = new SD.Bitmap(encoded);
        Assert.Contains(270, source.PropertyIdList);
        var editor = new EditorWindow(source, settings, history);
        try
        {
            var cover = new Rect(32, 32, 168, 56);
            var mark = AnnotationData.ForRedaction(cover, RedactStyle.BlackOut, 1, 0);
            var canvas = (System.Windows.Controls.Canvas)editor.FindName("AnnotationCanvas");
            var element = (FrameworkElement)ProjectSerializer.CreateElement(mark, [], source);
            element.Tag = mark;
            canvas.Children.Add(element);
            editor.Show();
            var timer = Stopwatch.StartNew();
            while (!editor.InitialCaptureReady.IsCompleted && timer.Elapsed < TimeSpan.FromSeconds(5))
                editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            Assert.True(editor.InitialCaptureReady.IsCompletedSuccessfully);
            editor.UpdateLayout();
            return editor.Flatten();
        }
        finally { editor.Close(); }
    }
}
