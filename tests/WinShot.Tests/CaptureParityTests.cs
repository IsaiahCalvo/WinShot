using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WinShot.Ocr;
using Xunit;
using Xunit.Abstractions;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("Runtime speed")]
public class CaptureParityTests(ITestOutputHelper output)
{
    [Fact]
    public async Task OcrPrewarmAndCachedLookup()
    {
        var watch = Stopwatch.StartNew();
        var warm = OcrService.WarmAsync();
        double dispatch = watch.Elapsed.TotalMilliseconds;
        await warm.WaitAsync(TimeSpan.FromSeconds(20));
        double elapsed = watch.Elapsed.TotalMilliseconds;
        watch.Restart();
        bool available = OcrService.HasLanguagePack();
        output.WriteLine($"Dispatch {dispatch:F2} ms, warm {elapsed:F2} ms, lookup {watch.Elapsed.TotalMilliseconds:F3} ms, available {available}");
        Assert.Equal(OcrService.AvailableLanguages().Count > 0, available);
    }

    [Fact]
    public void CardActionsDismissalPlacementAndAlpha()
    {
        Exception? error = null;
        var thread = new Thread(() =>
        {
            try
            {
                SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(Dispatcher.CurrentDispatcher));
                static void Pump() => Dispatcher.CurrentDispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                string? clipboard = null;
                Task Copy(string value) { clipboard = value; return Task.CompletedTask; }
                const string text = "Capture text in any window.\r\nKeep the original lines or copy one line.";
                var point = WF.Screen.PrimaryScreen!.WorkingArea.Location;
                var card = new OcrResultCard(text, true, 3, Copy);
                card.ShowAt(point);
                Pump();
                Assert.Equal("Text copied", card.Heading.Text);
                var work = WF.Screen.FromPoint(point).WorkingArea;
                var corner = card.PointToScreen(new Point(card.ActualWidth, card.ActualHeight));
                Assert.InRange(work.Right - corner.X, 1, 12);
                Assert.InRange(work.Bottom - corner.Y, 1, 12);
                var root = (FrameworkElement)card.Content;
                var image = new RenderTargetBitmap((int)card.ActualWidth, (int)card.ActualHeight, 96, 96, PixelFormats.Pbgra32);
                image.Render(root);
                byte[] pixels = new byte[image.PixelWidth * image.PixelHeight * 4];
                image.CopyPixels(pixels, image.PixelWidth * 4, 0);
                foreach (int x in new[] { 0, image.PixelWidth - 1 })
                foreach (int y in new[] { 0, image.PixelHeight - 1 })
                    Assert.Equal(0, pixels[(y * image.PixelWidth + x) * 4 + 3]);
                Assert.True(pixels[(40 * image.PixelWidth + 40) * 4 + 3] > 230);
                if (Environment.GetEnvironmentVariable("WINSHOT_PARITY_DIR") is { } dir)
                {
                    using var file = File.Create(Path.Combine(dir, "ocr.png"));
                    var encoder = new PngBitmapEncoder();
                    encoder.Frames.Add(BitmapFrame.Create(image));
                    encoder.Save(file);
                }
                Click(card.Copy);
                Assert.Equal(text, clipboard);
                Assert.Equal("Copied", card.Copy.Content);
                Click(card.OneLine);
                Assert.Equal(text.Replace("\r\n", " "), clipboard);
                card.Hover(true);
                Assert.False(card.CountingDown);
                card.Hover(false);
                Assert.True(card.CountingDown);
                var wait = Stopwatch.StartNew();
                while (card.IsVisible && wait.ElapsedMilliseconds < 5000) { Pump(); Thread.Sleep(25); }
                Assert.False(card.IsVisible);
                var manual = new OcrResultCard(text, false, 0, Copy);
                manual.ShowAt(point);
                Pump();
                Assert.Equal("Text captured", manual.Heading.Text);
                Assert.False(manual.CountingDown);
                manual.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, HwndSource.FromHwnd(
                    new WindowInteropHelper(manual).Handle)!, 0, Key.Escape) { RoutedEvent = Keyboard.PreviewKeyDownEvent });
                Assert.False(manual.IsVisible);
                var empty = new OcrResultCard("", false, 5, Copy);
                empty.ShowAt(point);
                Pump();
                Assert.Equal("No text found", empty.Heading.Text);
                Assert.False(empty.Copy.IsVisible);
                Click(empty.Dismiss);
                Assert.False(empty.IsVisible);
            }
            catch (Exception ex) { error = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(error);
    }
}
