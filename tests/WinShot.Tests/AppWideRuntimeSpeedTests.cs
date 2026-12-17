using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Editor.Background;
using WinShot.History;
using WinShot.SettingsUi;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;
using PF = System.Drawing.Imaging.PixelFormat;

namespace WinShot.Tests;

[Collection("Runtime speed")]
public class AppWideRuntimeSpeedTests(ITestOutputHelper output)
{
    private static SD.Bitmap Page(int width, int height, PF format = PF.Format32bppArgb)
    {
        var image = new SD.Bitmap(width, height, format);
        using var g = SD.Graphics.FromImage(image);
        g.Clear(SD.Color.WhiteSmoke);
        using var font = new SD.Font("Segoe UI", 13);
        for (int y = 0; y < height; y += 40)
        {
            g.FillRectangle(SD.Brushes.Navy, 0, y, width, 2);
            for (int x = 0; x < width; x += 475)
                g.DrawString($"Window {x}   History   Capture   {y}", font, SD.Brushes.DarkSlateGray, x, y + 5);
        }
        return image;
    }

    private double Measure(string name, Action action)
    {
        action();
        double[] times = new double[5];
        for (int i = 0; i < times.Length; i++)
        {
            long start = Stopwatch.GetTimestamp();
            action();
            times[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        }
        Array.Sort(times);
        output.WriteLine($"{name} median {times[2]:F3} ms");
        return times[2];
    }

    // Run alone with WINSHOT_APPWIDE_BENCH=1 via the hidden desktop runner.
    // WPF allows one Application per process. Compare both builds with the same
    // fixture, and time legacy paths that remain callable in the same process.
    [Fact]
    public void Benchmark()
    {
        if (Environment.GetEnvironmentVariable("WINSHOT_APPWIDE_BENCH") != "1") return;
        RunSta(() =>
        {
            _ = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            ThemeResources.EnsureLoaded();
            var settings = new SettingsService();
            void Open()
            {
                var timer = Stopwatch.StartNew();
                var win = new SettingsWindow(settings);
                double create = timer.Elapsed.TotalMilliseconds;
                timer.Restart();
                win.Show();
                output.WriteLine($"create {create:F2} show {timer.Elapsed.TotalMilliseconds:F2}");
                win.Close();
            }
            Open();
            Measure("settings cycle including close", Open);
            CheckDeferredSettings(settings);
            foreach (int width in new[] { 1920, 3840 })
            {
                int height = width * 9 / 16;
                using var page = Page(width, height);
                using var rgb = Page(width, height, PF.Format24bppRgb);
                string file = Path.Combine(AppContext.BaseDirectory, $"{Guid.NewGuid()}.png");
                page.Save(file, SD.Imaging.ImageFormat.Png);
                try
                {
                    double before = Measure($"GDI history {width}", () => LegacyLoad(file).Dispose());
                    double after = Measure($"history {width}", () => HistoryImageLoader.LoadDetachedBitmap(file).Dispose());
                    output.WriteLine($"history {width} speedup {before / after:F2}x");
                    Measure($"thumbnail {width}", () => Assert.NotNull(HistoryImageLoader.TryLoadThumbnail(file, 260, 164)));
                }
                finally { File.Delete(file); }
                var legacy = typeof(CaptureService).GetMethod("ToBitmapSourceViaHBitmap", BindingFlags.NonPublic | BindingFlags.Static)!
                    .CreateDelegate<Func<SD.Bitmap, BitmapSource>>();
                double hbitmap = Measure($"HBITMAP {width}", () => legacy(rgb));
                double direct = Measure($"capture RGB {width}", () => CaptureService.ToBitmapSource(rgb));
                output.WriteLine($"capture {width} speedup {hbitmap / direct:F2}x");
                Assert.True(direct < hbitmap, "Direct RGB copy lost its advantage over HBITMAP.");
                Measure($"tiles {width}", () => CaptureService.ToBitmapSourceTilesBorrowedAsync(page, 512).GetAwaiter().GetResult());
                Measure($"clone {width}", () => CaptureService.CloneBitmap(page).Dispose());
                Measure($"crop {width}", () => CaptureService.Crop(page, new SD.Rectangle(19, 17, width - 36, height - 36)).Dispose());
                Measure($"highlight {width}", () => HighlighterBlend.PreviewBrush(page, Color.FromArgb(127, 255, 210, 15)));
                var composer = new BackgroundComposerWindow(page, settings, new HistoryService(settings));
                void Call(string name) => composer.GetType().GetMethod(name, BindingFlags.Instance | BindingFlags.NonPublic)!.Invoke(composer, null);
                Measure($"frost {width}", () => Call("BuildBlurredBackdrops"));
                var slider = (Slider)composer.FindName("RadiusSlider");
                var root = (Grid)composer.FindName("ComposeRoot");
                var surface = (Border)composer.FindName("ShotSurface");
                surface.Background = new ImageBrush(CaptureService.ToBitmapSource(page));
                root.Background = new LinearGradientBrush(Colors.AliceBlue, Colors.DarkBlue, 30);
                composer.GetType().GetField("_allowPreviewShadow", BindingFlags.Instance | BindingFlags.NonPublic)!.SetValue(composer, true);
                Call("EnsureCompositionInitialized");
                root.Measure(new Size(root.Width, root.Height));
                root.Arrange(new Rect(0, 0, root.Width, root.Height));
                var flatten = composer.GetType().GetMethod("Flatten", BindingFlags.Instance | BindingFlags.NonPublic)!;
                Measure($"export {width}", () => ((SD.Bitmap)flatten.Invoke(composer, null)!).Dispose());
                Measure($"100 slider changes {width}", () =>
                {
                    for (int i = 0; i < 100; i++) slider.Value = i % 20;
                });
            }
        });
    }

    private static void CheckDeferredSettings(SettingsService settings)
    {
        settings.Current.RecordingMicrophoneDevice = "unplugged-test-mic";
        settings.Current.RecordingWebcamDevice = "unplugged-test-camera";
        settings.Current.OcrLanguage = "missing-test-language";
        var win = new SettingsWindow(settings);
        var mic = (ComboBox)win.FindName("MicrophoneDeviceCombo");
        var camera = (ComboBox)win.FindName("WebcamDeviceCombo");
        var languages = (ComboBox)win.FindName("OcrLanguageCombo");
        Assert.Empty(mic.Items);
        Assert.Empty(camera.Items);
        Assert.Empty(languages.Items);
        var saved = settings.Current;
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        typeof(SettingsWindow).GetMethod("WriteToggleSettings", flags)!.Invoke(win, new object[] { saved });
        Assert.Equal("unplugged-test-mic", saved.RecordingMicrophoneDevice);
        Assert.Equal("unplugged-test-camera", saved.RecordingWebcamDevice);
        Assert.Equal("missing-test-language", saved.OcrLanguage);
        ((ListBox)win.FindName("SectionList")).SelectedIndex = 3;
        Assert.Equal(saved.RecordingMicrophoneDevice, ((ComboBoxItem)mic.SelectedItem).Tag);
        Assert.Equal(saved.RecordingWebcamDevice, ((ComboBoxItem)camera.SelectedItem).Tag);
        win.SelectAdvancedTab();
        Assert.Equal(saved.OcrLanguage, ((ComboBoxItem)languages.SelectedItem).Tag);
        win.ShowColorPickerShortcut();
        Assert.NotEmpty(((StackPanel)win.FindName("ShortcutsHost")).Children);
        // Avoid the unrelated release-notes network call.
        typeof(SettingsWindow).GetField("_releaseNotesRequested", flags)!.SetValue(win, true);
        win.SelectAboutTab();
        Assert.False(string.IsNullOrWhiteSpace(((TextBlock)win.FindName("AboutNoticesText")).Text));
        win.Close();
    }

    private static byte[] Pixels(BitmapSource image)
    {
        var converted = new FormatConvertedBitmap(image, PixelFormats.Bgra32, null, 0);
        byte[] result = new byte[image.PixelWidth * image.PixelHeight * 4];
        converted.CopyPixels(result, image.PixelWidth * 4, 0);
        return result;
    }

    [Theory]
    [InlineData(PF.Format24bppRgb)]
    [InlineData(PF.Format32bppArgb)]
    public void DetachedPngMatchesGdiAndReleasesFile(PF format)
    {
        string file = Path.Combine(AppContext.BaseDirectory, $"{Guid.NewGuid()}.png");
        try
        {
            using var page = Page(259, 101, format);
            if (format == PF.Format32bppArgb)
                for (int x = 0; x < 256; x++) page.SetPixel(x, 50, SD.Color.FromArgb(x, 153, 21, 254));
            page.Save(file, SD.Imaging.ImageFormat.Png);
            using var legacy = LegacyLoad(file);
            using var detached = HistoryImageLoader.LoadDetachedBitmap(file);
            var thumb = HistoryImageLoader.TryLoadThumbnail(file, 80, 30);
            File.Delete(file);
            Assert.NotNull(thumb);
            Assert.True(thumb.IsFrozen);
            Assert.Equal((77, 30), (thumb.PixelWidth, thumb.PixelHeight));
            Assert.NotEmpty(Pixels(thumb));
            Assert.Equal(Pixels(CaptureService.ToBitmapSource(legacy)), Pixels(CaptureService.ToBitmapSource(detached)));
        }
        finally { File.Delete(file); }
    }

    private static SD.Bitmap LegacyLoad(string file)
    {
        using var stream = File.OpenRead(file);
        using var image = new SD.Bitmap(stream);
        return new SD.Bitmap(image);
    }

    [Theory]
    [InlineData(PF.Format24bppRgb)]
    [InlineData(PF.Format32bppArgb)]
    [InlineData(PF.Format32bppRgb)]
    [InlineData(PF.Format32bppPArgb)]
    public async Task CaptureRowsRemainExactAfterDisposal(PF format)
    {
        using var bitmap = Page(37, 23, format);
        bitmap.SetPixel(36, 22, SD.Color.Chocolate);
        var expected = new List<byte>();
        for (int y = 0; y < bitmap.Height; y++)
            for (int x = 0; x < bitmap.Width; x++)
                expected.AddRange(BitConverter.GetBytes(bitmap.GetPixel(x, y).ToArgb()));
        var image = CaptureService.ToBitmapSource(bitmap);
        var tiles = await CaptureService.ToBitmapSourceTilesBorrowedAsync(bitmap, 7);
        bitmap.Dispose();
        Assert.True(image.IsFrozen);
        Assert.Equal(expected, Pixels(image));
        Assert.Equal(expected, tiles.SelectMany(Pixels));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AllAlphaValuesMatchScalarIncludingVectorTail(bool multiply)
    {
        using var dest = new SD.Bitmap(259, 19);
        using var overlay = new SD.Bitmap(259, 19);
        var random = new Random(506);
        var expected = new List<int>();
        for (int y = 0; y < dest.Height; y++)
            for (int x = 0; x < dest.Width; x++)
            {
                var b = SD.Color.FromArgb(random.Next());
                var s = SD.Color.FromArgb(x % 256, SD.Color.FromArgb(random.Next()));
                dest.SetPixel(x, y, b);
                overlay.SetPixel(x, y, s);
                double a = s.A / 255.0;
                int Channel(byte d, byte o) => multiply ? HighlighterBlend.MultiplyChannel(d, o, s.A)
                    : (int)Math.Round(o * a + d * (1 - a));
                expected.Add(s.A == 0 ? b.ToArgb() :
                    SD.Color.FromArgb(Channel(b.R, s.R), Channel(b.G, s.G), Channel(b.B, s.B)).ToArgb());
            }
        if (multiply) HighlighterBlend.MultiplyOnto(dest, overlay);
        else HighlighterBlend.SrcOver(dest, overlay);
        for (int y = 0; y < dest.Height; y++)
            for (int x = 0; x < dest.Width; x++)
                Assert.Equal(expected[y * dest.Width + x], dest.GetPixel(x, y).ToArgb());
    }

    [Fact]
    public void CompositeDoesNotAllocateFullFrameScratchArrays()
    {
        using var dest = new SD.Bitmap(1920, 1080);
        using var overlay = new SD.Bitmap(1920, 1080);
        HighlighterBlend.MultiplyOnto(dest, overlay);
        long start = GC.GetAllocatedBytesForCurrentThread();
        HighlighterBlend.MultiplyOnto(dest, overlay);
        Assert.InRange(GC.GetAllocatedBytesForCurrentThread() - start, 0L, 65536L);
    }

    [Fact]
    public void SolidPreviewMatchesClearedOverlay()
    {
        using var page = Page(267, 59);
        foreach (byte a in new byte[] { 0, 1, 77, 127, 255 })
        {
            using var expected = (SD.Bitmap)page.Clone();
            using var overlay = new SD.Bitmap(page.Width, page.Height);
            using (var g = SD.Graphics.FromImage(overlay)) g.Clear(SD.Color.FromArgb(a, 202, 137, 19));
            HighlighterBlend.MultiplyOnto(expected, overlay);
            var brush = Assert.IsType<ImageBrush>(HighlighterBlend.PreviewBrush(page, Color.FromArgb(a, 202, 137, 19)));
            Assert.Equal(Pixels(CaptureService.ToBitmapSource(expected)), Pixels((BitmapSource)brush.ImageSource));
        }
    }

    [Fact]
    public void BackgroundExportMatchesOriginalPngPipeline()
    {
        RunSta(() =>
        {
            var root = new Grid { Width = 163, Height = 87 };
            root.Children.Add(new Border
            {
                Margin = new Thickness(13), Background = Brushes.OrangeRed, CornerRadius = new CornerRadius(11),
                Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 8 }
            });
            root.Measure(new Size(163, 87));
            root.Arrange(new Rect(0, 0, 163, 87));
            foreach (Brush? brush in new Brush?[] { Brushes.White, new LinearGradientBrush(Colors.Gray, Colors.Blue, 15), null })
            {
                root.Background = brush;
                root.InvalidateVisual();
                root.Measure(new Size(163, 87));
                root.Arrange(new Rect(0, 0, 163, 87));
                using var expected = BitmapEffects.RenderVisual(root, 163, 87);
                using var actual = BackgroundComposerWindow.RenderComposition(root, 163, 87);
                Assert.Equal(Pixels(CaptureService.ToBitmapSource(expected)), Pixels(CaptureService.ToBitmapSource(actual)));
            }
        });
    }

    private static void RunSta(Action action)
    {
        Exception? error = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception ex) { error = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (error != null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(error).Throw();
    }
}
