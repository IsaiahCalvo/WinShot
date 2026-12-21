using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using WinShot.Ocr;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

public sealed class ShottrConcealEraseTests(ITestOutputHelper output)
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RealOcrConcealsOnlyWordsAndErasesTheirBackground(bool gradient)
    {
        var region = new SD.Rectangle(12, 12, 372, 112);
        using var background = Background(400, 140, gradient ? 1 : 0);
        using (var g = SD.Graphics.FromImage(background))
            g.DrawRectangle(SD.Pens.Navy, 17, 17, 360, 100);
        using var source = new SD.Bitmap(background);
        using (var g = SD.Graphics.FromImage(source))
        using (var font = new SD.Font("Segoe UI", 28, SD.FontStyle.Bold, SD.GraphicsUnit.Pixel))
        {
            g.TextRenderingHint = SD.Text.TextRenderingHint.AntiAliasGridFit;
            g.DrawString("PRIVATE NOTES", font, SD.Brushes.Black, 54, 53);
        }
        using var crop = Redaction.Crop(source, region);
        var words = await OcrService.ConcealWordBoxesAsync(crop);
        Assert.Equal(2, words.Length);
        var mark = Mark(region, RedactStyle.BlurSmooth, words);
        mark.BlurRadius = 4;
        using var light = Redaction.Render(source, region, mark)!;
        mark.BlurRadius = 64;
        using var strong = Redaction.Render(source, region, mark)!;
        Redaction.SetMode(mark, RedactStyle.Erase, textOnly: true);
        using var erased = Redaction.Render(source, region, mark)!;
        Redaction.SetMode(mark, RedactStyle.Pixelate, textOnly: true);
        mark.PixelateSize = 16;
        using var mosaic = Redaction.Render(source, region, mark)!;

        int outside = 0, text = 0, blurred = 0, pixelated = 0, maxError = 0;
        long lightEdges = 0, strongEdges = 0;
        for (int y = 0; y < region.Height; y++)
        for (int x = 0; x < region.Width; x++)
        {
            var clean = background.GetPixel(region.X + x, region.Y + y);
            var before = crop.GetPixel(x, y);
            if (!words.Any(r => r.Contains(x, y)))
            {
                Assert.Equal(clean, source.GetPixel(region.X + x, region.Y + y));
                Assert.Equal(0, erased.GetPixel(x, y).A);
                Assert.Equal(0, strong.GetPixel(x, y).A);
                Assert.Equal(0, mosaic.GetPixel(x, y).A);
                outside++;
                continue;
            }
            if (clean.ToArgb() != before.ToArgb()) text++;
            if (strong.GetPixel(x, y).ToArgb() != before.ToArgb()) blurred++;
            if (mosaic.GetPixel(x, y).ToArgb() != before.ToArgb()) pixelated++;
            maxError = Math.Max(maxError, Difference(clean, erased.GetPixel(x, y)));
            if (words.Any(r => r.Contains(x, y) && r.Contains(x - 1, y)))
            {
                lightEdges += Difference(light.GetPixel(x - 1, y), light.GetPixel(x, y));
                strongEdges += Difference(strong.GetPixel(x - 1, y), strong.GetPixel(x, y));
            }
        }
        Assert.True(text > 500 && blurred > text && pixelated > text);
        Assert.True(strongEdges < lightEdges, $"Neighbor differences {lightEdges} -> {strongEdges}");
        Assert.True(maxError <= 1, $"Maximum channel error {maxError}");
        output.WriteLine($"{(gradient ? "Gradient" : "Solid")} | words {words.Length} | unchanged outside {outside} | " +
            $"blur changed {blurred} | pixelate changed {pixelated} | blur edge sum {lightEdges} -> {strongEdges} | erase max error {maxError}");
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    public void RegionEraseRestoresFourBackgrounds(int pattern)
    {
        var region = new SD.Rectangle(28, 26, 40, 40);
        using var background = Background(100, 100, pattern);
        using var source = new SD.Bitmap(background);
        using (var g = SD.Graphics.FromImage(source)) g.FillRectangle(SD.Brushes.Red, region);
        using var tile = Redaction.Render(source, region, Mark(region, RedactStyle.Erase))!;
        int max = 0;
        for (int y = 0; y < region.Height; y++)
        for (int x = 0; x < region.Width; x++)
            max = Math.Max(max, Difference(background.GetPixel(region.X + x, region.Y + y), tile.GetPixel(x, y)));
        Assert.True(max <= 1, $"Pattern {pattern}: maximum channel error {max}");
        output.WriteLine($"Pattern {pattern} | restored {region.Width * region.Height} px | max channel error {max}");
    }

    [Fact]
    public void EditableProjectPreservesSafeFallbackAndWordRects()
    {
        using var source = Background(100, 100, 1);
        var region = new SD.Rectangle(12, 14, 50, 25);
        var mark = Mark(region, RedactStyle.BlurSmooth, [new(1, 2, 12, 6), new(30, 4, 14, 8)]);
        mark.BlurRadius = 48;
        mark.PixelateSize = 25;
        string path = Path.Combine(Path.GetTempPath(), $"winshot-conceal-{Guid.NewGuid():N}.winshot");
        try
        {
            ProjectSerializer.Save(path, source, new() { Annotations = [mark] }, []);
            var (loaded, doc, _) = ProjectSerializer.Load(path);
            using (loaded)
            {
                var restored = Assert.Single(doc.Annotations);
                Assert.Equal("BlackOut", restored.Style);
                Assert.Equal("Blur", restored.Effect);
                Assert.Equal(48, restored.BlurRadius);
                Assert.Equal(25, restored.PixelateSize);
                Assert.Equal(true, restored.TextOnly);
                Assert.Equal(mark.TextRects!, restored.TextRects!);
                Assert.Equal(RedactStyle.BlurSmooth, Redaction.Parse("Blur"));
            }
        }
        finally { File.Delete(path); }
    }

    // Runs on the same isolated STA as RedactionExportTests, with real WPF controls.
    internal static void VerifyEditorHistoryAndSanitizedExport(SettingsService settings, HistoryService history)
    {
        const BindingFlags Private = BindingFlags.Instance | BindingFlags.NonPublic;
        var source = Background(180, 110, 0);
        using (var g = SD.Graphics.FromImage(source))
        {
            g.FillRectangle(SD.Brushes.Black, 35, 40, 20, 12);
            g.DrawRectangle(SD.Pens.Navy, 17, 17, 140, 70);
        }
        var editor = new EditorWindow(source, settings, history);
        object? Invoke(string method, params object[] args) =>
            typeof(EditorWindow).GetMethod(method, Private)!.Invoke(editor, args);
        try
        {
            editor.Show();
            var ready = System.Diagnostics.Stopwatch.StartNew();
            while (!editor.InitialCaptureReady.IsCompleted && ready.Elapsed < TimeSpan.FromSeconds(5))
                editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            Assert.True(editor.InitialCaptureReady.IsCompletedSuccessfully);
            var canvas = (Canvas)editor.FindName("AnnotationCanvas");
            var mark = Mark(new SD.Rectangle(20, 20, 80, 50), RedactStyle.BlurSmooth, [new(12, 16, 27, 20)]);
            mark.BlurRadius = 4;
            var element = (FrameworkElement)ProjectSerializer.CreateElement(mark, [], source);
            element.Tag = mark;
            canvas.Children.Add(element);
            Invoke("PushAddElement", element, true);
            using var weak = editor.Flatten();

            var slider = (Slider)editor.FindName("RedactStrengthSlider");
            Assert.Equal(0, slider.Value);
            slider.Value = 7;
            Assert.Equal(64, ((AnnotationData)element.Tag).BlurRadius);
            Invoke("CommitRedactStrengthGesture");
            using var strong = editor.Flatten();
            Assert.NotEqual(weak.GetPixel(34, 40).ToArgb(), strong.GetPixel(34, 40).ToArgb());
            ((Task)Invoke("UndoAsync")!).GetAwaiter().GetResult();
            Assert.Equal(4, ((AnnotationData)element.Tag).BlurRadius);
            ((Task)Invoke("RedoAsync")!).GetAwaiter().GetResult();
            Assert.Equal(64, ((AnnotationData)element.Tag).BlurRadius);

            var magnifier = AnnotationData.ForMagnifier(new Rect(115, 24, 40, 36), new Point(46, 46), 2,
                System.Windows.Media.Colors.Navy, 1);
            var bubble = (FrameworkElement)ProjectSerializer.CreateElement(magnifier, [], source);
            bubble.Tag = magnifier;
            canvas.Children.Add(bubble);
            using var safe = editor.FlattenForExport(sanitized: true);
            Assert.Equal(SD.Color.Black.ToArgb(), safe.GetPixel(33, 38).ToArgb());
            Assert.Equal(SD.Color.Black.ToArgb(), safe.GetPixel(135, 40).ToArgb());
            Assert.Equal(source.GetPixel(17, 30).ToArgb(), safe.GetPixel(17, 30).ToArgb());
            Assert.Equal(source.GetPixel(70, 40).ToArgb(), safe.GetPixel(70, 40).ToArgb());
        }
        finally { editor.Close(); }
    }

    private static AnnotationData Mark(SD.Rectangle region, RedactStyle style, SD.Rectangle[]? words = null)
    {
        var mark = AnnotationData.ForRedaction(new Rect(region.X, region.Y, region.Width, region.Height), style, 45, 77);
        Redaction.SetMode(mark, style, words is not null);
        mark.TextRects = words?.Select(r => new[] { r.X, r.Y, r.Width, r.Height }).ToArray();
        return mark;
    }

    private static SD.Bitmap Background(int width, int height, int pattern)
    {
        var bitmap = new SD.Bitmap(width, height);
        for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++)
        {
            int v = pattern switch { 1 => 123 + x / 4, 2 => 50 + (y / 4 % 10) * 19, 3 => 50 + (x / 4 % 10) * 19, _ => 210 };
            bitmap.SetPixel(x, y, SD.Color.FromArgb(v, v + 3, v + 7));
        }
        return bitmap;
    }

    private static int Difference(SD.Color a, SD.Color b) =>
        Math.Max(Math.Abs(a.R - b.R), Math.Max(Math.Abs(a.G - b.G), Math.Abs(a.B - b.B)));
}
