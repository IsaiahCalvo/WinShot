using System.IO;
using WinShot.Capture;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

public class ScreenColorPickerTests
{
    [Theory]
    [InlineData(-1900, -977)]
    [InlineData(-1200, -548)]
    [InlineData(-1, 99)]
    public void LiveTileKeepsThePointerInsideOneMonitor(int x, int y)
    {
        var monitor = new SD.Rectangle(-1900, -977, 1900, 1077);
        var pointer = new SD.Point(x, y);
        var tile = ScreenPixelTile.TileBounds(monitor, pointer);
        Assert.True(monitor.Contains(tile));
        Assert.True(tile.Contains(pointer));
        Assert.Equal(new SD.Size(128, 128), tile.Size);
    }

    [Theory]
    [InlineData(0, 0, 0, "cmyk(0%, 0%, 0%, 100%)")]
    [InlineData(255, 255, 255, "cmyk(0%, 0%, 0%, 0%)")]
    [InlineData(255, 0, 0, "cmyk(0%, 100%, 100%, 0%)")]
    [InlineData(0, 255, 0, "cmyk(100%, 0%, 100%, 0%)")]
    [InlineData(0, 0, 255, "cmyk(100%, 100%, 0%, 0%)")]
    [InlineData(128, 128, 128, "cmyk(0%, 0%, 0%, 50%)")]
    [InlineData(51, 102, 153, "cmyk(67%, 33%, 0%, 40%)")]
    [InlineData(255, 0, 1, "cmyk(0%, 100%, 100%, 0%)")]
    [InlineData(255, 118, 0, "cmyk(0%, 54%, 100%, 0%)")]
    [InlineData(176, 98, 55, "cmyk(0%, 44%, 69%, 31%)")]
    [InlineData(40, 39, 37, "cmyk(0%, 3%, 8%, 84%)")]
    public void CmykMatchesRgb8ReferenceVectors(int r, int g, int b, string expected) =>
        Assert.Equal(expected, ScreenColorFormats.Cmyk(SD.Color.FromArgb(r, g, b)));

    [Theory]
    [InlineData(18, 52, 86, "#123456", "rgb(18, 52, 86)", "hsl(210, 65%, 20%)")]
    [InlineData(255, 0, 1, "#FF0001", "rgb(255, 0, 1)", "hsl(0, 100%, 50%)")]
    [InlineData(0, 0, 0, "#000000", "rgb(0, 0, 0)", "hsl(0, 0%, 0%)")]
    [InlineData(255, 255, 255, "#FFFFFF", "rgb(255, 255, 255)", "hsl(0, 0%, 100%)")]
    public void FormatsUseTheSameScreenPixel(int r, int g, int b, string hex, string rgb, string hsl)
    {
        var color = SD.Color.FromArgb(r, g, b);
        Assert.Equal(hex, ScreenColorFormats.Hex(color));
        Assert.Equal(rgb, ScreenColorFormats.Rgb(color));
        Assert.Equal(hsl, ScreenColorFormats.Hsl(color));
    }

    [Theory]
    [InlineData(0, 0)]
    [InlineData(1919, 0)]
    [InlineData(0, 1079)]
    [InlineData(1919, 1079)]
    public void PreviewStaysInsideTheMonitorAndClearOfThePointerAtTheCorners(int x, int y)
    {
        var monitor = new SD.Rectangle(0, 0, 1920, 1080);
        var pointer = new SD.Point(x, y);
        var preview = ScreenColorPreview.Bounds(monitor.Size, pointer, 1.5);
        Assert.True(monitor.Contains(preview));
        Assert.False(preview.Contains(pointer));
    }

    [Fact]
    public void PreviewKeepsClearOfTheZoomWhenAHiDpiPaneNeedsTheLabelBelow()
    {
        var client = new SD.Size(520, 360);
        var pointer = new SD.Point(200, 150);
        var label = ScreenColorPreview.Bounds(client, pointer, 2);
        var loupe = FastSelectorLoupeRenderer.InkBounds(ScreenColorZoom.Arrange(pointer, 2).Bounds, 2);

        Assert.True(label.Top >= loupe.Bottom);
        Assert.True(new SD.Rectangle(SD.Point.Empty, client).Contains(label));
    }

    [Fact]
    public void PreviewDrawsTheActualSampleInItsSwatch()
    {
        using var bitmap = new SD.Bitmap(300, 200);
        using var graphics = SD.Graphics.FromImage(bitmap);
        var color = SD.Color.FromArgb(18, 52, 86);
        var pointer = new SD.Point(32, 24);
        ScreenColorPreview.Draw(graphics, bitmap.Size, pointer, color, 1);
        var bounds = ScreenColorPreview.Bounds(bitmap.Size, pointer, 1);
        Assert.Equal(color.ToArgb(), bitmap.GetPixel(bounds.Left + 17, bounds.Top + 16).ToArgb());
    }

    [Theory]
    [InlineData(0, 0, 1)]
    [InlineData(39, 39, 1.5)]
    [InlineData(19, 19, 2)]
    public void ZoomCentersTheExactPixelInTheRectangularGridAtAnyScreenPosition(int x, int y, double scale)
    {
        using var snapshot = new SD.Bitmap(40, 40);
        using (var background = SD.Graphics.FromImage(snapshot))
            background.Clear(SD.Color.MediumPurple);
        var sample = SD.Color.FromArgb(18, 52, 86);
        snapshot.SetPixel(x, y, sample);

        using var canvas = new SD.Bitmap(640, 480);
        using var graphics = SD.Graphics.FromImage(canvas);
        graphics.Clear(SD.Color.Orange);
        var pointer = new SD.Point(x switch { 0 => 0, 39 => 639, _ => 320 },
            y switch { 0 => 0, 39 => 479, _ => 240 });
        var layout = ScreenColorZoom.Arrange(pointer, scale);
        Assert.Equal(layout.Bounds.Width, layout.Bounds.Height);
        Assert.Equal(FastSelectorLoupeRenderer.CellSize(scale) * FastSelectorLoupeRenderer.Cells,
            layout.Bounds.Width);
        Assert.False(layout.Bounds.IntersectsWith(ScreenColorPreview.Bounds(canvas.Size, pointer, scale)));

        ScreenColorZoom.Draw(graphics, layout, snapshot, new SD.Point(x, y),
            new SD.Rectangle(SD.Point.Empty, snapshot.Size), scale);

        int centerX = layout.Target.Left + layout.Cell / 2;
        int centerY = layout.Target.Top + layout.Cell / 2;
        Assert.Equal(pointer, new SD.Point(centerX, centerY));
        Assert.Equal(sample.ToArgb(), canvas.GetPixel(centerX, centerY).ToArgb());
        Assert.Equal(SD.Color.MediumPurple.ToArgb(),
            canvas.GetPixel(centerX + (x == 39 ? -layout.Cell : layout.Cell),
                centerY + (y == 39 ? -layout.Cell : layout.Cell)).ToArgb());
        if (x == 19)
            Assert.Equal(SD.Color.MediumPurple.ToArgb(),
                canvas.GetPixel(layout.Bounds.Left + layout.Cell / 2, layout.Bounds.Top + layout.Cell / 2).ToArgb());
    }

    [Fact]
    public void HistoryCanDisplayTheNewColorBeforeSavingIt()
    {
        string path = Path.GetTempFileName();
        try
        {
            var history = new ScreenColorHistory(path);
            Assert.Equal(SD.Color.Blue.ToArgb(), Assert.Single(history.Remember(SD.Color.Blue, save: false)).ToArgb());
            Assert.Empty(File.ReadAllLines(path));
            history.SavePending();
            Assert.Equal("#0000FF", Assert.Single(File.ReadAllLines(path)));
        }
        finally
        {
            File.Delete(path);
            File.Delete(path + ".tmp");
        }
    }

    [Fact]
    public void HistorySurvivesReopenWithEightDistinctColorsInRecencyOrder()
    {
        string path = Path.GetTempFileName();
        try
        {
            File.WriteAllLines(path, ["bad value", "#ABCDEF", "#abcdef"]);
            var history = new ScreenColorHistory(path);
            var first = history.Remember(SD.Color.Black);
            Assert.Equal(new[] { "#000000", "#ABCDEF" }, first.Select(ScreenColorFormats.Hex));
            for (int red = 1; red < 8; red++)
                history.Remember(SD.Color.FromArgb(red, 0, 0));

            var reopened = new ScreenColorHistory(path);
            var recent = reopened.Remember(SD.Color.FromArgb(3, 0, 0));

            Assert.Equal(new[] { 3, 7, 6, 5, 4, 2, 1, 0 }, recent.Select(entry => (int)entry.R));
            Assert.Equal(recent.Select(ScreenColorFormats.Hex), File.ReadAllLines(path));
        }
        finally
        {
            File.Delete(path);
            File.Delete(path + ".tmp");
        }
    }
}
